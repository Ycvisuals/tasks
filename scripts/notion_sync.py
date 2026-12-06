#!/usr/bin/env python3
"""Validate Notion connector reads, plan task updates, and publish the asset cache."""

import argparse
import contextlib
import fcntl
import html
import json
import os
import pathlib
import re
import sys
import uuid
from urllib.parse import urlsplit

import page_sync
import publish


TASK_DATABASE = os.environ.get('DOT_PROGRESS_NOTION_TASK_DATABASE', 'https://app.notion.com/p/00000000000000000000000000000001')
TASK_SOURCE = os.environ.get('DOT_PROGRESS_NOTION_TASK_SOURCE', 'collection://00000000-0000-0000-0000-000000000002')
TASK_VIEW = os.environ.get('DOT_PROGRESS_NOTION_TASK_VIEW', 'view://00000000-0000-0000-0000-000000000003')
ASSET_DATABASE = os.environ.get('DOT_PROGRESS_NOTION_ASSET_DATABASE', 'https://app.notion.com/p/00000000000000000000000000000004')
ASSET_SOURCE = os.environ.get('DOT_PROGRESS_NOTION_ASSET_SOURCE', 'collection://00000000-0000-0000-0000-000000000005')
ASSET_VIEW = os.environ.get('DOT_PROGRESS_NOTION_ASSET_VIEW', 'view://00000000-0000-0000-0000-000000000006')

ROW_ID = 'מזהה dot'
TITLE = 'משימה'
LIST = 'רשימה'
STATE = 'מצב'
PARENTS = 'משימות אב'
ORDER = 'סדר'
PARENT_ID = 'מזהה הורה'
LINK = 'קישור'
TASK_FIELDS = [ROW_ID, TITLE, LIST, STATE, PARENTS, ORDER, PARENT_ID, LINK]
ASSET_TRANSACTION = 'סוג עסקה'
ASSET_OWNER = 'בעלים'
ASSET_FIELDS = {'נכס': 'name', 'סטטוס': 'status', 'מחיר': 'price',
                ASSET_TRANSACTION: 'transaction', 'הפעולה הבאה': 'nextStep'}
ASSET_TYPES = ('למכירה', 'להשכרה', 'למכירה ולהשכרה')
ASSET_NOTES = 'הערות'
ASSET_STATUS = 'סטטוס'
ASSET_ARCHIVED = 'ארכיון'
ASSET_EDIT_PROPERTIES = {'title': 'נכס', 'status': ASSET_STATUS, 'price': 'מחיר',
                         'transaction': ASSET_TRANSACTION, 'owner': ASSET_OWNER,
                         'nextStep': 'הפעולה הבאה', 'notes': ASSET_NOTES}
ASSET_EDIT_FILE = 'notion-asset-edits.json'
OPEN, DONE, HEADING, REMOVED = 'פתוחה', 'הושלמה', 'כותרת', 'הוסרה'
ASSET_CACHE = 'notion-assets.json'
TASK_RECEIPT = 'notion-tasks-receipt.json'


def connector_rows(envelope, expected_view):
    if not isinstance(envelope, dict) or envelope.get('view') != expected_view:
        raise ValueError('wrong Notion view')
    pages = envelope.get('pages')
    if not isinstance(pages, list) or not pages:
        raise ValueError('missing Notion query results')
    cursor, seen, rows = None, set(), []
    for index, page in enumerate(pages):
        if not isinstance(page, dict) or 'start_cursor' not in page or page['start_cursor'] != cursor:
            raise ValueError('missing or out-of-order Notion query page')
        result = page.get('result')
        if not isinstance(result, dict) or not isinstance(result.get('results'), list):
            raise ValueError('invalid Notion query result')
        more = index < len(pages) - 1
        if result.get('has_more') is not more:
            raise ValueError('incomplete Notion query')
        cursor = result.get('next_cursor')
        if (more and (not isinstance(cursor, str) or not cursor or cursor in seen)) or (not more and cursor):
            raise ValueError('invalid Notion cursor')
        seen.add(cursor)
        rows.extend(result['results'])
    if not all(isinstance(row, dict) for row in rows):
        raise ValueError('invalid Notion row')
    return rows


def notion_page_id(link):
    parts = urlsplit(publish.safe_url(link))
    match = re.fullmatch(r'/p/([0-9a-fA-F-]{32,36})', parts.path)
    if parts.netloc != 'app.notion.com' or parts.scheme != 'https' or not match:
        raise ValueError('unexpected Notion page URL')
    return str(uuid.UUID(match.group(1)))


def verified_tasks(root, page_read):
    source = page_sync.source_read(page_read)
    snapshot = publish.validate(page_sync.load(root / 'status.json'))
    fields = ('pageID', 'blockID', 'hash')
    if any(snapshot.get('taskPage', {}).get(field) != source[field] for field in fields):
        raise ValueError('live Tasks Page differs from the published snapshot; complete Page sync first')
    manifest = page_sync.load(root / page_sync.STATE)
    if any(manifest.get(field) != source[field] for field in fields):
        raise ValueError('local task identities are not finalized for this Page hash')
    lists = snapshot['taskLists']
    verified = page_sync.parse_table(source['markdown'], manifest['model'], trust_positions=True)
    if page_sync.public_lists(verified) != lists:
        raise ValueError('local task snapshot does not match the verified Page')
    desired = {}
    for task_list in lists:
        paths = {}
        for item in task_list['items']:
            parent = item.get('parentID')
            path = paths[parent] if parent else []
            row_id = item['id']
            paths[row_id] = path + [item['text']]
            desired[row_id] = {ROW_ID: row_id, TITLE: item['text'], LIST: task_list['title'],
                               STATE: task_state(item), PARENTS: ' › '.join(path)[-2000:] or None,
                               ORDER: len(desired) + 1, PARENT_ID: parent, LINK: item.get('url')}
    return snapshot, desired


def task_state(item):
    if not item.get('checkable', True):
        return HEADING
    return DONE if item['completed'] else OPEN


def task_plan(desired, rows):
    existing, page_ids = {}, set()
    for row in rows:
        page_id = notion_page_id(row.get('url'))
        if page_id in page_ids:
            raise ValueError('duplicate Notion page in query')
        page_ids.add(page_id)
        row_id = row.get(ROW_ID)
        if not row_id:
            continue
        if not isinstance(row_id, str) or row_id in existing:
            raise ValueError('invalid or duplicate dot task ID in Notion')
        existing[row_id] = (row, page_id)

    create, update = [], []
    for row_id, properties in desired.items():
        if row_id not in existing:
            create.append({'properties': {key: value for key, value in properties.items() if value is not None}})
            continue
        row, page_id = existing[row_id]
        changed = {key: value for key, value in properties.items() if (row.get(key) or None) != value}
        if changed:
            update.append({'page_id': page_id, 'properties': changed})
    for row_id, (row, page_id) in existing.items():
        if row_id not in desired and row.get(STATE) not in (DONE, REMOVED):
            update.append({'page_id': page_id, 'properties': {STATE: REMOVED}})
    return {'create': create, 'update': update}


def asset_text(value):
    lines = re.sub(r'\\?</?(?:br|p|div)\s*/?>', '\n', html.unescape(value), flags=re.I)
    plain = re.sub(r'\\?</?(?:b|strong|i|em|u|s|span|small|mark|code)(?:\s+[^<>]*)?\s*/?>', '', lines, flags=re.I)
    return plain.replace(r'\|', '|').strip()


def asset_source(row, prop):
    value = row.get(prop)
    if value is not None and not isinstance(value, str):
        raise ValueError('unexpected Notion asset property type')
    return value or ''


@contextlib.contextmanager
def asset_edit_lock(root):
    with (root / '.notion-asset-edits.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def validate_asset_edits(state):
    if state.get('schemaVersion') != 1 or not isinstance(state.get('edits'), list):
        raise ValueError('invalid asset edit queue')
    seen = set()
    operations = ASSET_EDIT_PROPERTIES.keys() | {'archive'}
    for edit in state['edits']:
        if (str(uuid.UUID(edit['id'])) in seen or str(uuid.UUID(edit['assetID'])) != edit['assetID'].lower()
                or edit['operation'] not in operations or not isinstance(edit['base'], str)
                or not isinstance(edit['value'], str)):
            raise ValueError('invalid asset edit')
        if edit['operation'] == 'archive' and edit['value'] != ASSET_ARCHIVED:
            raise ValueError('invalid archive edit')
        if edit['operation'] == 'transaction' and edit['value'] not in ('', *ASSET_TYPES):
            raise ValueError('unknown Notion asset transaction type')
        if len(edit['value'].encode('utf-16-le')) > 4000:
            raise ValueError('asset field exceeds the Notion text limit')
        seen.add(str(uuid.UUID(edit['id'])))


def asset_duplicates(state):
    duplicates = state.get('duplicates', [])
    if not isinstance(duplicates, list):
        raise ValueError('invalid asset duplication queue')
    requests, sources, destinations = set(), set(), set()
    for request in duplicates:
        request_id = str(uuid.UUID(request['id']))
        source_id = str(uuid.UUID(request['assetID']))
        if request_id in requests or source_id in sources:
            raise ValueError('repeated asset duplication request')
        requests.add(request_id)
        sources.add(source_id)
        if request.get('startedAt') is not None:
            publish.timestamp(request['startedAt'])
        if request.get('destinationID') is not None:
            destination = str(uuid.UUID(request['destinationID']))
            if not request.get('startedAt') or destination == source_id or destination in destinations:
                raise ValueError('invalid Notion duplicate receipt')
            destinations.add(destination)
    return duplicates


def plan_asset_duplicates(requests, rows, pending):
    ready, remaining = [], []
    waiting = {edit['assetID'].lower() for edit in pending}
    for original in requests:
        request = dict(original)
        request.pop('issue', None)
        source_id = str(uuid.UUID(request['assetID']))
        source = rows.get(source_id)
        if request.get('destinationID'):
            if str(uuid.UUID(request['destinationID'])) in rows:
                continue
        elif request.get('startedAt'):
            request['issue'] = 'unverified'
        elif source is None:
            request['issue'] = 'missing'
        elif asset_text(asset_source(source, ASSET_STATUS)) == ASSET_ARCHIVED:
            request['issue'] = 'archived'
        elif source_id not in waiting:
            ready.append({'request_id': request['id'], 'page_id': source_id, 'url': source['url']})
        remaining.append(request)
    return remaining, ready


def asset_duplicate_receipt(root, request_id, destination_id=None):
    request_id = str(uuid.UUID(request_id))
    with asset_edit_lock(root):
        path = root / ASSET_EDIT_FILE
        state = page_sync.load(path)
        validate_asset_edits(state)
        duplicates = asset_duplicates(state)
        request = next((entry for entry in duplicates if str(uuid.UUID(entry['id'])) == request_id), None)
        if request is None:
            raise ValueError('missing queued asset duplication')
        source_id = str(uuid.UUID(request['assetID']))
        if destination_id is None:
            if request.get('startedAt'):
                raise ValueError('duplication already started; verify its result before taking further action')
            if any(edit['assetID'].lower() == source_id for edit in state['edits']):
                raise ValueError('sync the source asset edits before duplicating it')
            cache = page_sync.load(root / ASSET_CACHE)
            if all(item['id'] != source_id for item in cache['items']):
                raise ValueError('source asset missing or archived in the latest Notion read')
            request['startedAt'] = publish.stamp()
            result = {'status': 'started', 'request_id': request_id, 'page_id': source_id}
        else:
            destination_id = str(uuid.UUID(destination_id))
            if not request.get('startedAt') or destination_id == source_id:
                raise ValueError('invalid result for this duplication request')
            if request.get('destinationID') and request['destinationID'] != destination_id:
                raise ValueError('a different result is already recorded for this request')
            request['destinationID'] = destination_id
            asset_duplicates(state)
            result = {'status': 'recorded', 'request_id': request_id, 'destination_id': destination_id}
        request.pop('issue', None)
        publish.atomic_json(path, state)
        return result


def reconcile_asset_edits(edits, rows):
    grouped = {}
    for edit in edits:
        field = 'status' if edit['operation'] == 'archive' else edit['operation']
        prop = ASSET_EDIT_PROPERTIES[field]
        grouped.setdefault((edit['assetID'].lower(), prop), []).append(dict(edit))
    pending, updates, blocked = [], {}, set()
    for (page_id, prop), group in sorted(grouped.items(), key=lambda pair: pair[0][1] == ASSET_STATUS):
        row = rows.get(page_id)
        archiving = prop == ASSET_STATUS and asset_text(group[-1]['value']) == ASSET_ARCHIVED
        issue = None
        if row is None:
            issue = 'missing'
        elif prop not in row and prop not in (ASSET_STATUS, ASSET_NOTES):
            issue = 'unavailable'
        else:
            actual = asset_source(row, prop)
            reflected = next((i for i in range(len(group) - 1, -1, -1)
                              if asset_text(actual) == asset_text(group[i]['value'])), None)
            if reflected is not None:
                group = group[reflected + 1:]
                if not group:
                    continue
                group[0]['base'] = actual
            if not archiving and asset_text(asset_source(row, ASSET_STATUS)) == ASSET_ARCHIVED:
                issue = 'archived'
            elif actual != group[0]['base']:
                issue = 'changed'
            elif archiving and page_id in blocked:
                issue = 'fields'
            else:
                update = updates.setdefault(page_id, {'page_id': page_id, 'url': row['url'],
                                                      'expected': {ASSET_STATUS: asset_source(row, ASSET_STATUS)},
                                                      'properties': {}, 'editIDs': []})
                update['expected'][prop] = actual
                update['properties'][prop] = group[-1]['value'] or None
                update['editIDs'].extend(edit['id'] for edit in group)
        if issue and prop != ASSET_STATUS:
            blocked.add(page_id)
        for edit in group:
            if issue:
                edit['issue'] = issue
            else:
                edit.pop('issue', None)
            pending.append(edit)
    surviving = {e['id']: e for e in pending}
    return [surviving[e['id']] for e in edits if e['id'] in surviving], list(updates.values())


def import_assets(root, envelope, plan=False):
    observed = envelope.get('observedAt')
    observed_date = publish.timestamp(observed)
    rows = connector_rows(envelope, ASSET_VIEW)
    if len(rows) > 5000:
        raise ValueError('asset list exceeds the widget limit')
    properties = envelope.get('properties', [])
    notes_included = ASSET_NOTES in properties
    if plan and not notes_included:
        raise ValueError('include the Notion notes property in the asset read')
    if notes_included and any(ASSET_NOTES not in row for row in rows):
        raise ValueError('Notion asset read omitted the notes property')
    items, records = [], {}
    for source in rows:
        # A requested empty select or text field can be absent from view results.
        row = {prop: None for prop in (ASSET_TRANSACTION, ASSET_OWNER) if prop in properties} | source
        link = row.get('url')
        page_id = notion_page_id(link)
        if page_id in records:
            raise ValueError('duplicate Notion asset')
        records[page_id] = row
        status = asset_source(row, ASSET_STATUS)
        if asset_text(status) == ASSET_ARCHIVED:
            continue
        item = {'id': page_id, 'url': link}
        for prop, key in ASSET_FIELDS.items():
            item[key] = asset_text(asset_source(row, prop))
        item['statusSource'] = status
        if notes_included:
            item['notesSource'] = asset_source(row, ASSET_NOTES)
            item['notes'] = asset_text(item['notesSource'])
        item['rawFields'] = {field: asset_source(row, prop) for field, prop in ASSET_EDIT_PROPERTIES.items()
                             if prop in row and (prop != ASSET_NOTES or notes_included)}
        items.append(item)
    data = {'schemaVersion': 1, 'sourceURL': ASSET_DATABASE, 'observedAt': observed, 'items': items}
    info = {'assets': len(items), 'archived': len(records) - len(items), 'observedAt': observed}
    with asset_edit_lock(root):
        dest = root / ASSET_CACHE
        previous = page_sync.load(dest) if dest.exists() else None
        if previous and observed_date < publish.timestamp(previous.get('observedAt')):
            raise ValueError('older Notion asset read rejected')
        if previous and not notes_included:
            old_items = {item['id']: item for item in previous['items']}
            for item in items:
                prior = old_items.get(item['id'], {})
                if 'notesSource' in prior:
                    item.update(notesSource=prior['notesSource'], notes=prior['notes'])
                    item['rawFields']['notes'] = prior['notesSource']
        edit_path = root / ASSET_EDIT_FILE
        state = page_sync.load(edit_path) if notes_included and edit_path.is_file() else None
        remaining, updates, duplicates, ready = [], [], [], []
        if state is not None:
            validate_asset_edits(state)
            remaining, updates = reconcile_asset_edits(state['edits'], records)
            duplicates, ready = plan_asset_duplicates(asset_duplicates(state), records, remaining)
        publish.atomic_json(dest, data)
        if state is not None and (remaining != state['edits'] or duplicates != state.get('duplicates', [])):
            state['edits'] = remaining
            if 'duplicates' in state or duplicates:
                state['duplicates'] = duplicates
            publish.atomic_json(edit_path, state)
        if notes_included:
            info.update(pending=len(remaining) + len(duplicates), conflicts=sum(bool(edit.get('issue')) for edit in remaining + duplicates))
        if plan:
            info['update'] = updates
            info['duplicate'] = ready
    return info


def sync_tasks(root, payload, verify):
    rows = connector_rows(payload['notion'], TASK_VIEW)
    with publish.publication_lock(root):
        snapshot, desired = verified_tasks(root, payload['page'])
        plan = task_plan(desired, rows)
        info = {'pageHash': snapshot['taskPage']['hash'], 'revision': snapshot['revision'],
                'tasks': len(desired), 'lists': len(snapshot['taskLists'])}
        if verify:
            if plan['create'] or plan['update']:
                raise ValueError(f"Notion readback differs: {len(plan['create'])} missing, {len(plan['update'])} different")
            info.update(database=TASK_DATABASE, verifiedAt=publish.stamp())
            publish.atomic_json(root / TASK_RECEIPT, info)
        else:
            info.update(plan)
    return info


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=pathlib.Path, default=publish.ROOT)
    parser.add_argument('command', choices=('config', 'assets', 'assets-plan', 'asset-duplicate-start', 'asset-duplicate-record', 'tasks-plan', 'tasks-verify'))
    parser.add_argument('input', nargs='?', type=argparse.FileType('r'), default=sys.stdin)
    parser.add_argument('--request-id')
    parser.add_argument('--destination-id')
    args = parser.parse_args()
    try:
        if args.command == 'config':
            result = {'tasks': {'database': TASK_DATABASE, 'dataSource': TASK_SOURCE,
                                'view': TASK_VIEW, 'properties': TASK_FIELDS},
                      'assets': {'database': ASSET_DATABASE, 'dataSource': ASSET_SOURCE,
                                'view': ASSET_VIEW, 'properties': [*ASSET_FIELDS, ASSET_NOTES, ASSET_OWNER]}}
        elif args.command in ('assets', 'assets-plan'):
            result = import_assets(args.root, json.load(args.input), plan=args.command == 'assets-plan')
        elif args.command in ('asset-duplicate-start', 'asset-duplicate-record'):
            if not args.request_id or (args.command == 'asset-duplicate-record') != bool(args.destination_id):
                parser.error('provide --request-id and --destination-id only when recording a result')
            result = asset_duplicate_receipt(args.root, args.request_id, args.destination_id)
        else:
            result = sync_tasks(args.root, json.load(args.input), args.command == 'tasks-verify')
        print(json.dumps(result, ensure_ascii=False))
    except (KeyError, TypeError, ValueError, OSError) as exc:
        parser.exit(1, f'{exc}\n')


if __name__ == '__main__':
    main()
