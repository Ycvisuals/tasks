#!/usr/bin/env python3
"""Validate Notion connector reads, plan task updates, and publish the asset cache."""

import argparse
import contextlib
import datetime
import fcntl
import html
import json
import math
import pathlib
import re
import sys
import uuid
from urllib.parse import urlsplit

import page_sync
import publish
import sync_sources


TASK_DATABASE = 'https://app.notion.com/p/00000000-0000-4000-8000-000000000003'
TASK_SOURCE = 'collection://00000000-0000-4000-8000-000000000004'
TASK_VIEW = 'view://00000000-0000-4000-8000-000000000005'
ASSET_DATABASE = 'https://app.notion.com/p/00000000-0000-4000-8000-000000000006'
ASSET_SOURCE = 'collection://00000000-0000-4000-8000-000000000007'
ASSET_VIEW = 'view://00000000-0000-4000-8000-000000000008'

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
                         'nextStep': 'הפעולה הבאה', 'notes': ASSET_NOTES,
                         'publicationCount': 'פרסומים', 'date': 'תאריך',
                         'approvedCopy': 'עדכון מלל מאושר', 'approvedPhotos': 'עדכון תמונות מאושר',
                         'publicationLog': 'יומן פרסומים', 'publicationPlan': 'תוכנית פרסום',
                         'photos': 'תמונות נכס'}
ASSET_DATE_KEYS = ('date:תאריך:start', 'date:תאריך:end', 'date:תאריך:is_datetime')
ASSET_LINKS = {'approvedCopy', 'approvedPhotos'}
ASSET_REFERENCES = {'publicationLog', 'publicationPlan', 'photos'}
ASSET_LEGACY_PROPERTIES = [*ASSET_FIELDS, ASSET_NOTES, ASSET_OWNER]
ASSET_READ_PROPERTIES = [*ASSET_EDIT_PROPERTIES.values(), 'נוסף בתאריך']
ASSET_LEGACY_FIELDS = {field for field, prop in ASSET_EDIT_PROPERTIES.items() if prop in ASSET_LEGACY_PROPERTIES}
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


def asset_field(row, field):
    prop = ASSET_EDIT_PROPERTIES[field]
    if field == 'date':
        return '\n'.join(row[k] for k in ASSET_DATE_KEYS[:2] if row.get(k))
    if field == 'publicationCount':
        value = row.get(prop)
        if value is None:
            return ''
        if type(value) not in (int, float) or not math.isfinite(value):
            raise ValueError('invalid publication count')
        return str(int(value)) if int(value) == value else str(value)
    if field in ASSET_REFERENCES:
        values = json.loads(asset_source(row, prop) or '[]')
        if not isinstance(values, list) or not all(isinstance(item, str) for item in values):
            raise ValueError('invalid asset reference list')
        return '\n'.join(values)
    return asset_source(row, prop)


def asset_compare(field, value):
    if field == 'publicationCount':
        return float(value) if value else None
    if field in ASSET_REFERENCES:
        return tuple(line.strip() for line in value.splitlines() if line.strip())
    return asset_text(value) if field not in ASSET_LINKS | {'date'} else value


def asset_properties(field, value, base=''):
    prop = ASSET_EDIT_PROPERTIES[field]
    if field == 'date':
        parts = value.splitlines()
        if len(parts) > 2:
            raise ValueError('enter a start date and optional end date')
        for part in parts:
            if 'T' in part:
                datetime.datetime.fromisoformat(part.replace('Z', '+00:00'))
            else:
                datetime.date.fromisoformat(part)
        if len(parts) == 2 and ('T' in parts[0]) != ('T' in parts[1]):
            raise ValueError('date range must use matching date formats')
        start, end = (parts + [None, None])[:2]
        return dict(zip(ASSET_DATE_KEYS, (start, end, int('T' in start) if start else None)))
    if field == 'publicationCount':
        count = float(value) if value else None
        if count is not None and not 0 <= count <= 2**53 - 1:
            raise ValueError('invalid publication count')
        return {prop: count}
    if field in ASSET_REFERENCES:
        values = [line.strip() for line in value.splitlines() if line.strip()]
        if len(values) > 1000 or len(values) != len(set(values)):
            raise ValueError('use up to 1,000 distinct reference links')
        for link in values:
            if field == 'photos':
                if link in base.splitlines():
                    continue
                if urlsplit(publish.safe_url(link)).scheme != 'https':
                    raise ValueError('use an HTTPS photo link')
            else:
                notion_page_id(link)
        return {prop: values}
    if field in ASSET_LINKS and value:
        publish.safe_url(value)
    if field == 'title' and not asset_text(value):
        raise ValueError('asset title is required')
    if field == 'transaction' and value not in ('', *ASSET_TYPES):
        raise ValueError('unknown Notion asset transaction type')
    if len(value.encode('utf-16-le')) > 4000:
        raise ValueError('asset field exceeds the Notion text limit')
    return {prop: value or None}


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
        asset_properties('status' if edit['operation'] == 'archive' else edit['operation'], edit['value'], edit['base'])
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


def asset_creation_properties(fields):
    if (not isinstance(fields, dict) or not fields.get('title')
            or not set(fields) <= ASSET_EDIT_PROPERTIES.keys()
            or not all(isinstance(value, str) for value in fields.values())):
        raise ValueError('invalid asset creation fields')
    if asset_text(fields.get('status', '')) == ASSET_ARCHIVED:
        raise ValueError('new asset must be active')
    properties = {}
    for field, value in fields.items():
        if value:
            properties.update(asset_properties(field, value))
    return properties


def asset_creations(state):
    values = state.get('creations', [])
    if not isinstance(values, list):
        raise ValueError('invalid asset creation queue')
    ids, destinations = set(), set()
    for entry in values:
        identifier = str(uuid.UUID(entry['id']))
        if identifier in ids:
            raise ValueError('repeated asset creation request')
        ids.add(identifier)
        asset_creation_properties(entry['fields'])
        if entry.get('startedAt'):
            publish.timestamp(entry['startedAt'])
        if entry.get('destinationID'):
            dest = str(uuid.UUID(entry['destinationID']))
            if not entry.get('startedAt') or dest in destinations:
                raise ValueError('invalid asset creation receipt')
            destinations.add(dest)
    return values


def plan_asset_creations(requests, rows):
    remaining, ready = [], []
    for entry in requests:
        request = dict(entry)
        if request.get('destinationID'):
            if str(uuid.UUID(request['destinationID'])) in rows:
                continue
        elif request.get('startedAt'):
            request['issue'] = 'unverified'
        else:
            ready.append({'request_id': str(uuid.UUID(request['id']))})
        remaining.append(request)
    return remaining, ready


def asset_creation_receipt(root, request_id, destination_id=None):
    request_id = str(uuid.UUID(request_id))
    with asset_edit_lock(root):
        path = root / ASSET_EDIT_FILE
        state = page_sync.load(path)
        validate_asset_edits(state)
        request = next((e for e in asset_creations(state) if str(uuid.UUID(e['id'])) == request_id), None)
        if request is None:
            raise ValueError('missing queued asset creation')
        if destination_id:
            destination = str(uuid.UUID(destination_id))
            existing = request.get('destinationID')
            if not request.get('startedAt') or (existing and str(uuid.UUID(existing)) != destination):
                raise ValueError('invalid result for this asset creation')
            request['destinationID'] = destination
            result = {'status': 'recorded', 'request_id': request_id, 'destination_id': destination}
        else:
            if request.get('startedAt'):
                raise ValueError('creation already started; verify its result before taking further action')
            request['startedAt'] = publish.stamp()
            result = {'status': 'started', 'request_id': request_id, 'data_source_id': ASSET_SOURCE,
                      'properties': asset_creation_properties(request['fields'])}
        request.pop('issue', None)
        asset_creations(state)
        publish.atomic_json(path, state)
        return result


def reconcile_asset_edits(edits, rows, write_fields=None):
    grouped = {}
    for edit in edits:
        field = 'status' if edit['operation'] == 'archive' else edit['operation']
        grouped.setdefault((edit['assetID'].lower(), field), []).append(dict(edit))
    pending, updates, blocked = [], {}, set()
    for (page_id, field), group in sorted(grouped.items(), key=lambda pair: pair[0][1] == 'status'):
        prop = ASSET_EDIT_PROPERTIES[field]
        if write_fields is not None and field not in write_fields:
            pending.extend(group)
            if field != 'status':
                blocked.add(page_id)
            continue
        row = rows.get(page_id)
        archiving = prop == ASSET_STATUS and asset_text(group[-1]['value']) == ASSET_ARCHIVED
        issue = None
        if row is None:
            issue = 'missing'
        elif prop not in row and prop not in (ASSET_STATUS, ASSET_NOTES):
            issue = 'unavailable'
        else:
            actual = asset_field(row, field)
            reflected = next((i for i in range(len(group) - 1, -1, -1)
                              if asset_compare(field, actual) == asset_compare(field, group[i]['value'])), None)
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
                properties = asset_properties(field, group[-1]['value'], actual)
                update['expected'].update({key: row.get(key) for key in properties})
                if field not in ASSET_REFERENCES | {'publicationCount', 'date'}:
                    update['expected'][prop] = actual
                update['properties'].update(properties)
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


def import_assets(root, envelope, plan=False, writer='all'):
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
    if writer == 'extended' and not set(ASSET_READ_PROPERTIES).issubset(properties):
        raise ValueError('extended asset sync requires the configured complete property read')
    items, records = [], {}
    for source in rows:
        # A requested empty select or text field can be absent from view results.
        row = dict.fromkeys(properties) | source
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
        item['rawFields'] = {field: asset_field(row, field) for field, prop in ASSET_EDIT_PROPERTIES.items()
                             if prop in row and (prop != ASSET_NOTES or notes_included)}
        if 'נוסף בתאריך' in properties:
            item['createdDisplay'] = 'מחושב ב־Notion'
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
        if previous:
            old_items = {item['id']: item for item in previous['items']}
            for item in items:
                old = old_items.get(item['id'], {})
                for field, value in old.get('rawFields', {}).items():
                    if ASSET_EDIT_PROPERTIES.get(field) not in properties:
                        item['rawFields'].setdefault(field, value)
                if 'נוסף בתאריך' not in properties and 'createdDisplay' in old:
                    item['createdDisplay'] = old['createdDisplay']
        edit_path = root / ASSET_EDIT_FILE
        state = page_sync.load(edit_path) if notes_included and edit_path.is_file() else None
        remaining, updates, duplicates, ready, creations, create = [], [], [], [], [], []
        if state is not None:
            validate_asset_edits(state)
            write_fields = None
            if writer == 'legacy':
                write_fields = ASSET_LEGACY_FIELDS
            elif writer == 'extended':
                write_fields = ASSET_EDIT_PROPERTIES.keys() - ASSET_LEGACY_FIELDS
            remaining, updates = reconcile_asset_edits(state['edits'], records, write_fields)
            duplicates, ready = plan_asset_duplicates(asset_duplicates(state), records, remaining)
            creations, create = plan_asset_creations(asset_creations(state), records)
        publish.atomic_json(dest, data)
        if state is not None and (remaining != state['edits'] or duplicates != state.get('duplicates', [])
                                  or creations != state.get('creations', [])):
            state['edits'] = remaining
            if 'duplicates' in state or duplicates:
                state['duplicates'] = duplicates
            if 'creations' in state or creations:
                state['creations'] = creations
            publish.atomic_json(edit_path, state)
        if notes_included:
            pending = remaining + duplicates + creations
            info.update(pending=len(pending), conflicts=sum(bool(edit.get('issue')) for edit in pending))
        if plan:
            info['update'] = updates
            info['duplicate'] = ready
            info['create'] = [] if writer == 'legacy' else create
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


def configure(root, command):
    global TASK_DATABASE, TASK_SOURCE, TASK_VIEW
    global ASSET_DATABASE, ASSET_SOURCE, ASSET_VIEW
    settings = sync_sources.load(root)
    task_command = command.startswith('tasks-')
    if command == 'config' or task_command:
        TASK_DATABASE, TASK_SOURCE, TASK_VIEW = sync_sources.notion(settings, 'tasks')
    if not task_command:
        ASSET_DATABASE, ASSET_SOURCE, ASSET_VIEW = sync_sources.notion(settings, 'assets')
    if task_command:
        page_sync.PAGE_ID, page_sync.BLOCK_ID = sync_sources.page(settings)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=pathlib.Path, default=publish.ROOT)
    parser.add_argument('--asset-writer', choices=('legacy', 'extended'), default='legacy')
    parser.add_argument('command', choices=('config', 'assets', 'assets-plan', 'asset-duplicate-start',
                                            'asset-duplicate-record', 'asset-create-start', 'asset-create-record',
                                            'tasks-plan', 'tasks-verify'))
    parser.add_argument('input', nargs='?', type=argparse.FileType('r'), default=sys.stdin)
    parser.add_argument('--request-id')
    parser.add_argument('--destination-id')
    args = parser.parse_args()
    try:
        configure(args.root, args.command)
        if args.command == 'config':
            result = {'tasks': {'database': TASK_DATABASE, 'dataSource': TASK_SOURCE,
                                'view': TASK_VIEW, 'properties': TASK_FIELDS},
                      'assets': {'database': ASSET_DATABASE, 'dataSource': ASSET_SOURCE,
                                'view': ASSET_VIEW, 'properties': ASSET_LEGACY_PROPERTIES,
                                'extendedProperties': ASSET_READ_PROPERTIES, 'pageSize': 4}}
        elif args.command in ('assets', 'assets-plan'):
            result = import_assets(args.root, json.load(args.input), plan=args.command == 'assets-plan',
                                   writer=args.asset_writer)
        elif args.command in ('asset-duplicate-start', 'asset-duplicate-record'):
            if not args.request_id or (args.command == 'asset-duplicate-record') != bool(args.destination_id):
                parser.error('provide --request-id and --destination-id only when recording a result')
            result = asset_duplicate_receipt(args.root, args.request_id, args.destination_id)
        elif args.command in ('asset-create-start', 'asset-create-record'):
            if not args.request_id or (args.command == 'asset-create-record') != bool(args.destination_id):
                parser.error('provide --request-id and --destination-id only when recording a result')
            result = asset_creation_receipt(args.root, args.request_id, args.destination_id)
        else:
            result = sync_tasks(args.root, json.load(args.input), args.command == 'tasks-verify')
        print(json.dumps(result, ensure_ascii=False))
    except (KeyError, TypeError, ValueError, OSError) as exc:
        parser.exit(1, f'{exc}\n')


if __name__ == '__main__':
    main()
