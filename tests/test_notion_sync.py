import copy
import datetime
import json
import pathlib
import sys
import tempfile
import unittest
import uuid

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / 'scripts'))
import notion_sync as sync
import page_sync
import publish


def read_page(markdown):
    return {'content': {'page_id': page_sync.PAGE_ID, 'blocks': [
        {'id': page_sync.BLOCK_ID, 'kind': 'markdown', 'hash': page_sync.digest(markdown), 'markdown': markdown}
    ]}}


def notion_rows(view, rows, more=False):
    return {'view': view, 'observedAt': publish.stamp(), 'pages': [
        {'start_cursor': None, 'result': {'results': rows, 'has_more': more,
                                          **({'next_cursor': 'next'} if more else {})}}
    ]}


def page_url():
    return 'https://app.notion.com/p/' + uuid.uuid4().hex


class NotionSyncTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = pathlib.Path(folder.name)
        data = {'schemaVersion': 1, 'syncMode': 'manual', 'syncNote': 'fixture', 'columns': [
            {'id': 'tasks', 'title': 'Tasks', 'symbol': 'checklist', 'summary': 'fixture',
             'sourceLabel': 'Fixture', 'verifiedAt': publish.stamp(), 'status': 'active', 'current': [], 'next': []}
        ]}
        publish.publish(data, 0, self.root)

    def finalize_page(self, page):
        revision = json.loads((self.root / 'status.json').read_text())['revision']
        page_sync.prepare(page, [], revision, self.root)
        self.assertEqual(page_sync.verify_commit(page, self.root)['status'], 'verified')
        page_sync.finalize(revision, self.root)

    def test_page_changes_reuse_ids_and_verify_after_partial_writes(self):
        source = ('| A | B | C | D |\n| - | - | - | - |\n'
                  '| <ul><li><p>Parent</p><ul><li data-checked="false"><p>Child</p></li></ul></li>'
                  '<li data-checked="false"><p>Old</p></li></ul> | <p></p> | <p></p> | <p></p> |')
        before = read_page(source)
        self.finalize_page(before)
        payload = {'page': before, 'notion': notion_rows(sync.TASK_VIEW, [])}
        plan = sync.sync_tasks(self.root, payload, verify=False)
        self.assertEqual(len(plan['create']), 3)
        rows = [dict(item['properties'], url=page_url()) for item in plan['create']]
        parent, child, old = rows
        self.assertEqual(child[sync.PARENT_ID], parent[sync.ROW_ID])
        self.assertEqual(child[sync.PARENTS], 'Parent')
        payload['notion'] = notion_rows(sync.TASK_VIEW, [parent])
        self.assertEqual(len(sync.sync_tasks(self.root, payload, verify=False)['create']), 2)
        payload['notion'] = notion_rows(sync.TASK_VIEW, rows)
        self.assertEqual(sync.sync_tasks(self.root, payload, verify=True)['tasks'], 3)

        after = read_page(source.replace('false"><p>Child', 'true"><p>Child')
                          .replace('<li data-checked="false"><p>Old</p></li>', ''))
        payload['page'] = after
        with self.assertRaisesRegex(ValueError, 'differs from the published snapshot'):
            sync.sync_tasks(self.root, payload, verify=False)
        self.finalize_page(after)
        plan = sync.sync_tasks(self.root, payload, verify=False)
        self.assertEqual(plan['create'], [])
        self.assertEqual(plan['update'], [
            {'page_id': sync.notion_page_id(child['url']), 'properties': {sync.STATE: sync.DONE}},
            {'page_id': sync.notion_page_id(old['url']), 'properties': {sync.STATE: sync.REMOVED}}
        ])
        child[sync.STATE], old[sync.STATE] = sync.DONE, sync.REMOVED
        self.assertEqual(sync.sync_tasks(self.root, payload, verify=True)['tasks'], 2)

    def test_refuses_duplicates_and_ignores_unmanaged_pages(self):
        row = {sync.ROW_ID: 'managed', sync.STATE: sync.OPEN, 'url': page_url()}
        unrelated = {sync.TITLE: 'A personal note', 'url': page_url()}
        self.assertEqual(len(sync.task_plan({}, [row, unrelated])['update']), 1)
        with self.assertRaisesRegex(ValueError, 'duplicate dot task ID'):
            sync.task_plan({}, [row, dict(row, url=page_url())])

    def test_asset_pagination_update_and_incomplete_read_keep_last_cache(self):
        first = {'נכס': 'Asset one', 'סטטוס': 'Open', 'url': page_url()}
        second = {'נכס': 'Asset two', 'מחיר': '₪10', 'url': page_url()}
        payload = notion_rows(sync.ASSET_VIEW, [first], more=True)
        payload['pages'].append({'start_cursor': 'next', 'result': {'results': [second], 'has_more': False}})
        self.assertEqual(sync.import_assets(self.root, payload)['assets'], 2)
        cache = self.root / sync.ASSET_CACHE
        original = cache.read_bytes()
        with self.assertRaisesRegex(ValueError, 'incomplete Notion query'):
            sync.import_assets(self.root, notion_rows(sync.ASSET_VIEW, [first], more=True))
        self.assertEqual(cache.read_bytes(), original)
        stale = copy.deepcopy(payload)
        stale['observedAt'] = (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(minutes=1)).isoformat()
        with self.assertRaisesRegex(ValueError, 'older Notion asset read'):
            sync.import_assets(self.root, stale)
        self.assertEqual(cache.read_bytes(), original)
        self.assertEqual(sync.import_assets(self.root, notion_rows(sync.ASSET_VIEW, [dict(first, סטטוס='Done')]))['assets'], 1)
        self.assertEqual(json.loads(cache.read_text())['items'][0]['status'], 'Done')

    def test_archive_and_formatting_filter_only_the_widget_cache(self):
        visible = {'נכס': r'<b>Demo</b>\<b />', 'מחיר': '₪1<br />₪2', 'הערות': 'From Notion', 'url': page_url()}
        hidden = {'נכס': 'Old', 'סטטוס': '<b>ארכיון</b>', 'הערות': '', 'url': page_url()}
        envelope = notion_rows(sync.ASSET_VIEW, [visible, hidden])
        envelope['properties'] = [sync.ASSET_NOTES]
        self.assertEqual(sync.import_assets(self.root, envelope)['archived'], 1)
        item, = json.loads((self.root / sync.ASSET_CACHE).read_text())['items']
        self.assertEqual((item['name'], item['price'], item['notes']), ('Demo', '₪1\n₪2', 'From Notion'))

    def test_asset_edits_reconcile_partial_write_newer_local_note_and_archive(self):
        record = {'נכס': 'Demo', 'סטטוס': 'בטיפול', 'הערות': '', 'url': page_url()}
        asset_id = sync.notion_page_id(record['url'])
        first = {'id': str(uuid.uuid4()), 'assetID': asset_id, 'operation': 'notes', 'base': '', 'value': 'First'}
        second = dict(first, id=str(uuid.uuid4()), value='Second\nline')
        archive = dict(first, id=str(uuid.uuid4()), operation='archive', base='בטיפול', value='ארכיון')
        dest = self.root / sync.ASSET_EDIT_FILE
        publish.atomic_json(dest, {'schemaVersion': 1, 'edits': [first, second, archive], 'drafts': []})

        def fetch(plan=False):
            envelope = notion_rows(sync.ASSET_VIEW, [record])
            envelope['properties'] = [sync.ASSET_NOTES]
            return sync.import_assets(self.root, envelope, plan)

        operation, = fetch(plan=True)['update']
        self.assertEqual(operation['properties'], {'הערות': 'Second\nline', 'סטטוס': 'ארכיון'})
        self.assertEqual(operation['expected'], {'הערות': '', 'סטטוס': 'בטיפול'})
        record['הערות'] = 'First'
        self.assertEqual(fetch()['pending'], 2)
        remaining = json.loads(dest.read_text())['edits']
        self.assertEqual((remaining[0]['id'], remaining[0]['base']), (second['id'], 'First'))
        self.assertEqual(fetch(plan=True)['update'][0]['expected']['הערות'], 'First')
        record.update(הערות='Second<br />line', סטטוס='ארכיון')
        result = fetch()
        self.assertEqual((result['pending'], result['assets'], result['archived']), (0, 0, 1))

    def test_notion_note_conflict_preserves_note_and_defers_archive(self):
        page_id = str(uuid.uuid4())
        notes = {'id': str(uuid.uuid4()), 'assetID': page_id, 'operation': 'notes', 'base': 'Before', 'value': 'Local'}
        archive = dict(notes, id=str(uuid.uuid4()), operation='archive', base='Live', value='ארכיון')
        row = {'הערות': 'Edited in Notion', 'סטטוס': 'Live', 'url': 'https://app.notion.com/p/' + page_id}
        remaining, operations = sync.reconcile_asset_edits([notes, archive], {page_id: row})
        self.assertEqual(operations, [])
        self.assertEqual([(e['value'], e['issue']) for e in remaining], [('Local', 'changed'), ('ארכיון', 'fields')])

    def test_extended_asset_fields_use_typed_patch_and_readback(self):
        link, relation = page_url(), page_url()
        identifier = sync.notion_page_id(link)
        title = 'Sample, חיפה'
        old_photo = 'file://existing-attachment'
        new_photo = 'https://example.org/photo.jpg'
        record = {'url': link, 'נכס': title, 'הערות': '', 'סטטוס': 'פעיל', 'פרסומים': 2,
                  'date:תאריך:start': '2026-12-04', 'date:תאריך:is_datetime': 0,
                  'תמונות נכס': json.dumps([old_photo])}
        changes = [('publicationCount', '2', '3'), ('date', '2026-12-04', '2026-12-06\n2026-12-07'),
                   ('approvedCopy', '', 'https://example.org/approval'), ('publicationPlan', '', relation),
                   ('photos', old_photo, old_photo+'\n'+new_photo)]
        path = self.root / sync.ASSET_EDIT_FILE
        publish.atomic_json(path, {'schemaVersion': 1, 'edits': [
            {'id': str(uuid.uuid4()), 'assetID': identifier, 'operation': field, 'base': base, 'value': value}
            for field, base, value in changes]})

        def fetch(plan=False):
            envelope = notion_rows(sync.ASSET_VIEW, [record])
            envelope['properties'] = sync.ASSET_READ_PROPERTIES
            return sync.import_assets(self.root, envelope, plan)

        action, = fetch(plan=True)['update']
        self.assertEqual(action['page_id'], identifier)
        self.assertEqual(action['expected']['פרסומים'], 2)
        self.assertEqual(action['expected']['date:תאריך:start'], '2026-12-04')
        self.assertEqual(action['properties'], {'פרסומים': 3, 'date:תאריך:start': '2026-12-06',
            'date:תאריך:end': '2026-12-07', 'date:תאריך:is_datetime': 0,
            'עדכון מלל מאושר': 'https://example.org/approval', 'תוכנית פרסום': [relation],
            'תמונות נכס': [old_photo, new_photo]})
        record.update({k: json.dumps(v) if isinstance(v, list) else v for k, v in action['properties'].items()})
        self.assertEqual(fetch()['pending'], 0)
        item, = json.loads((self.root / sync.ASSET_CACHE).read_text())['items']
        self.assertEqual(item['rawFields']['date'], '2026-12-06\n2026-12-07')
        self.assertEqual(item['rawFields']['photos'], old_photo+'\n'+new_photo)

    def test_create_is_claimed_once_and_requires_exact_new_notion_identity(self):
        request_id = str(uuid.uuid4())
        data = {'title': 'Sample, חיפה', 'price': '1.430 מ׳', 'transaction': 'למכירה'}
        path = self.root / sync.ASSET_EDIT_FILE
        publish.atomic_json(path, {'schemaVersion': 1, 'edits': [], 'creations': [{'id': request_id, 'fields': data}]})
        records = []

        def fetch(plan=False):
            envelope = notion_rows(sync.ASSET_VIEW, records)
            envelope['properties'] = sync.ASSET_READ_PROPERTIES
            return sync.import_assets(self.root, envelope, plan)

        self.assertEqual(fetch(plan=True)['create'], [{'request_id': request_id}])
        claim = sync.asset_creation_receipt(self.root, request_id)
        self.assertEqual(claim['data_source_id'], sync.ASSET_SOURCE)
        self.assertEqual(claim['properties'], {'נכס': 'Sample, חיפה', 'מחיר': '1.430 מ׳', 'סוג עסקה': 'למכירה'})
        with self.assertRaisesRegex(ValueError, 'already started'):
            sync.asset_creation_receipt(self.root, request_id)
        self.assertEqual(fetch(plan=True)['create'], [])
        target = page_url()
        sync.asset_creation_receipt(self.root, request_id, sync.notion_page_id(target))
        records.append(dict(claim['properties'], url=page_url(), הערות=''))
        self.assertEqual(fetch()['pending'], 1)
        records.append(dict(claim['properties'], url=target, הערות=''))
        self.assertEqual(fetch()['pending'], 0)
        self.assertEqual(fetch()['assets'], 2)

    def test_legacy_and_extended_workers_plan_disjoint_asset_writes(self):
        link = page_url()
        asset_id = sync.notion_page_id(link)
        record = {'url': link, 'נכס': 'Sample', 'סטטוס': 'פעיל', 'הערות': '', 'מחיר': '100'}
        request_id = str(uuid.uuid4())
        def edit(field, base, value):
            return {'id': str(uuid.uuid4()), 'assetID': asset_id, 'operation': field, 'base': base, 'value': value}
        publish.atomic_json(self.root / sync.ASSET_EDIT_FILE, {
            'schemaVersion': 1, 'edits': [edit('price', '100', '200'), edit('publicationCount', '', '3')],
            'creations': [{'id': request_id, 'fields': {'title': 'Another asset'}}],
        })
        envelope = notion_rows(sync.ASSET_VIEW, [record])
        envelope['properties'] = sync.ASSET_LEGACY_PROPERTIES
        legacy = sync.import_assets(self.root, envelope, plan=True, writer='legacy')
        self.assertEqual([e['properties'] for e in legacy['update']], [{'מחיר': '200'}])
        self.assertEqual(legacy['create'], [])
        self.assertEqual(legacy['conflicts'], 0)
        envelope['properties'] = sync.ASSET_READ_PROPERTIES
        extended = sync.import_assets(self.root, envelope, plan=True, writer='extended')
        self.assertEqual([e['properties'] for e in extended['update']], [{'פרסומים': 3}])
        self.assertEqual(extended['create'], [{'request_id': request_id}])
        self.assertEqual(extended['conflicts'], 0)

    def test_title_price_action_and_status_use_independent_property_guards(self):
        page_id = str(uuid.uuid4())
        row = {'נכס': '<b>Original</b>', 'מחיר': '123', 'הפעולה הבאה': 'Changed remotely',
               'סטטוס': 'Open', 'הערות': '', 'url': 'https://app.notion.com/p/' + page_id}

        def edit(field, base, value):
            return {'id': str(uuid.uuid4()), 'assetID': page_id, 'operation': field, 'base': base, 'value': value}

        edits = [edit('title', '<b>Original</b>', 'New | Title'), edit('price', '123', '456'),
                 edit('nextStep', 'Original step', 'Local step'), edit('status', 'Open', 'New status')]
        remaining, operations = sync.reconcile_asset_edits(edits, {page_id: row})
        self.assertEqual(operations[0]['properties'], {'נכס': 'New | Title', 'מחיר': '456', 'סטטוס': 'New status'})
        self.assertEqual(operations[0]['expected'], {'נכס': '<b>Original</b>', 'מחיר': '123', 'סטטוס': 'Open'})
        self.assertEqual(remaining[2]['issue'], 'changed')
        row.update(נכס=r'New \| Title', מחיר='456', סטטוס='New status')
        remaining, operations = sync.reconcile_asset_edits(remaining, {page_id: row})
        self.assertEqual(operations, [])
        self.assertEqual([e['operation'] for e in remaining], ['nextStep'])

    def test_archive_supersedes_pending_status_for_the_same_property(self):
        page_id = str(uuid.uuid4())
        edit = {'id': str(uuid.uuid4()), 'assetID': page_id, 'operation': 'status', 'base': 'Old', 'value': 'In progress'}
        archive = dict(edit, id=str(uuid.uuid4()), operation='archive', value='ארכיון')
        row = {'סטטוס': 'In progress', 'url': 'https://app.notion.com/p/' + page_id}
        remaining, operations = sync.reconcile_asset_edits([edit, archive], {page_id: row})
        self.assertEqual([e['operation'] for e in remaining], ['archive'])
        self.assertEqual(operations[0]['expected'], {'סטטוס': 'In progress'})
        self.assertEqual(operations[0]['properties'], {'סטטוס': 'ארכיון'})

    def test_drag_queues_only_transaction_with_its_original_value(self):
        row = {'נכס': 'Fixture', 'סטטוס': 'Active', 'סוג עסקה': 'למכירה',
               'בעלים': 'Owner', 'הערות': '', 'url': page_url()}
        asset_id = sync.notion_page_id(row['url'])
        edit = {'id': str(uuid.uuid4()), 'assetID': asset_id, 'operation': 'transaction',
                'base': 'למכירה', 'value': 'להשכרה'}
        queue = self.root / sync.ASSET_EDIT_FILE
        publish.atomic_json(queue, {'schemaVersion': 1, 'edits': [edit]})
        envelope = notion_rows(sync.ASSET_VIEW, [row])
        envelope['properties'] = [sync.ASSET_NOTES, sync.ASSET_TRANSACTION, sync.ASSET_OWNER]
        result = sync.import_assets(self.root, envelope, plan=True)
        operation, = result['update']
        self.assertEqual(operation['properties'], {'סוג עסקה': 'להשכרה'})
        self.assertEqual(operation['expected'], {'סטטוס': 'Active', 'סוג עסקה': 'למכירה'})
        row['סוג עסקה'] = 'למכירה ולהשכרה'
        self.assertEqual(sync.import_assets(self.root, envelope, plan=True)['update'], [])
        self.assertEqual(json.loads(queue.read_text())['edits'][0]['issue'], 'changed')
        row['סוג עסקה'] = 'להשכרה'
        self.assertEqual(sync.import_assets(self.root, envelope)['pending'], 0)
        item, = json.loads((self.root / sync.ASSET_CACHE).read_text())['items']
        self.assertEqual((item['transaction'], item['rawFields']['owner']), ('להשכרה', 'Owner'))

    def test_empty_transaction_omitted_by_view_can_be_set(self):
        row = {'נכס': 'Fixture', 'סטטוס': 'Active', 'הערות': '', 'url': page_url()}
        edit = {'id': str(uuid.uuid4()), 'assetID': sync.notion_page_id(row['url']),
                'operation': 'transaction', 'base': '', 'value': 'למכירה'}
        publish.atomic_json(self.root / sync.ASSET_EDIT_FILE, {'schemaVersion': 1, 'edits': [edit]})
        envelope = notion_rows(sync.ASSET_VIEW, [row])
        envelope['properties'] = [sync.ASSET_NOTES, sync.ASSET_TRANSACTION]
        update, = sync.import_assets(self.root, envelope, plan=True)['update']
        self.assertEqual(update['expected'][sync.ASSET_TRANSACTION], '')
        self.assertEqual(update['properties'], {sync.ASSET_TRANSACTION: 'למכירה'})

    def test_duplicate_is_claimed_once_and_clears_only_after_exact_copy_readback(self):
        row = {'נכס': 'Fixture', 'סטטוס': 'Active', 'הערות': '', 'url': page_url()}
        request = {'id': str(uuid.uuid4()), 'assetID': sync.notion_page_id(row['url'])}
        queue = self.root / sync.ASSET_EDIT_FILE
        publish.atomic_json(queue, {'schemaVersion': 1, 'edits': [], 'duplicates': [request]})
        rows = [row]
        envelope = notion_rows(sync.ASSET_VIEW, rows)
        envelope['properties'] = [sync.ASSET_NOTES]
        ready, = sync.import_assets(self.root, envelope, plan=True)['duplicate']
        self.assertEqual(ready['page_id'], request['assetID'])
        started = sync.asset_duplicate_receipt(self.root, ready['request_id'])
        self.assertEqual(started['status'], 'started')
        self.assertEqual(sync.import_assets(self.root, envelope, plan=True)['duplicate'], [])
        with self.assertRaisesRegex(ValueError, 'already started'):
            sync.asset_duplicate_receipt(self.root, ready['request_id'])
        unrelated = dict(row, url=page_url())
        copied = dict(row, url=page_url())
        copy_id = sync.notion_page_id(copied['url'])
        self.assertEqual(sync.asset_duplicate_receipt(self.root, ready['request_id'], copy_id)['status'], 'recorded')
        rows.append(unrelated)
        self.assertEqual(sync.import_assets(self.root, envelope)['pending'], 1)
        rows.append(copied)
        self.assertEqual(sync.import_assets(self.root, envelope)['pending'], 0)
        self.assertEqual(json.loads(queue.read_text())['duplicates'], [])

    def test_duplicate_waits_for_edits_to_its_source(self):
        row = {'נכס': 'Fixture', 'סטטוס': 'Active', 'הערות': '', 'url': page_url()}
        source_id = sync.notion_page_id(row['url'])
        request = {'id': str(uuid.uuid4()), 'assetID': source_id}
        edit = {'id': str(uuid.uuid4()), 'assetID': source_id, 'operation': 'notes', 'base': '', 'value': 'New notes'}
        publish.atomic_json(self.root / sync.ASSET_EDIT_FILE, {'schemaVersion': 1, 'edits': [edit], 'duplicates': [request]})
        envelope = notion_rows(sync.ASSET_VIEW, [row])
        envelope['properties'] = [sync.ASSET_NOTES]
        self.assertEqual(sync.import_assets(self.root, envelope, plan=True)['duplicate'], [])
        with self.assertRaisesRegex(ValueError, 'sync the source'):
            sync.asset_duplicate_receipt(self.root, request['id'])
        row['הערות'] = 'New notes'
        self.assertEqual(len(sync.import_assets(self.root, envelope, plan=True)['duplicate']), 1)
