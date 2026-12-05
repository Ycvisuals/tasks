import copy, json, pathlib, sys, tempfile, unittest, uuid
from unittest.mock import patch
ROOT=pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'scripts'))
import edits, publish

class EditTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory(); self.root=pathlib.Path(self.tmp.name)
        self.payload=json.loads((ROOT/'initial-snapshot.json').read_text())
        self.payload['columns']=self.payload['columns'][:1]
        self.column=self.payload['columns'][0]; self.column['id']='tasks'
        self.column['current']=['original']; self.column['next']=[]
        self.column['items']=[{'id':'row','section':'current','text':'original','url':'https://example.org/task'}]
        publish.publish(self.payload,0,self.root)
        self.outbox={'schemaVersion':1,'revision':0,'edits':[]}
    def tearDown(self): self.tmp.cleanup()
    def edit(self,text='new',base='original',row='row',operation='replace'):
        e={'id':str(uuid.uuid4()),'sequence':len(self.outbox['edits'])+1,'columnID':'tasks','rowID':row,'operation':operation,'section':'current','baseText':base,'text':text,'createdAt':publish.stamp(),'baseSnapshotRevision':1}
        self.outbox['edits'].append(e); self.outbox['revision']+=1; self.save_outbox(); return e
    def save_outbox(self): (self.root/'local-edit-outbox.json').write_text(json.dumps(self.outbox))
    def snapshot(self): return json.loads((self.root/'status.json').read_text())
    def apply(self,*es,revision=1): return edits.apply([e['id'] for e in es],revision,self.root)
    def test_apply_keeps_outbox_urls_and_arrays(self):
        e=self.edit(); before=(self.root/'local-edit-outbox.json').read_bytes()
        result=self.apply(e); self.assertEqual(result['snapshotRevision'],2)
        self.assertEqual(result['acknowledgements'][0]['status'],'applied')
        c=self.snapshot()['columns'][0]; self.assertEqual(c['current'],['new']); self.assertEqual(c['items'][0]['url'],'https://example.org/task')
        self.assertEqual((self.root/'local-edit-outbox.json').read_bytes(),before)
    def test_revision_guard(self):
        e=self.edit()
        with self.assertRaisesRegex(ValueError,'revision conflict'): self.apply(e,revision=0)
        self.assertFalse((self.root/'edit-acknowledgements.json').exists())
    def test_conflict_preserves_row(self):
        e=self.edit(base='stale'); result=self.apply(e)
        self.assertEqual(result['acknowledgements'][0]['status'],'conflict')
        self.assertEqual(self.snapshot()['columns'][0]['current'],['original'])
        self.assertEqual(len(edits.list_pending(self.root)['conflicts']),1)
    def test_chain_sequence_and_predecessors(self):
        first=self.edit(); second=self.edit('latest','new')
        with self.assertRaisesRegex(ValueError,'predecessors'): self.apply(second)
        result=self.apply(second,first)
        self.assertEqual([a['status'] for a in result['acknowledgements']],['applied','applied'])
        self.assertEqual(self.snapshot()['columns'][0]['current'],['latest'])
    def test_conflict_does_not_apply_dependent_edit(self):
        a=self.edit(base='stale'); b=self.edit('latest','new')
        self.assertEqual([r['status'] for r in self.apply(a,b)['acknowledgements']],['conflict','conflict'])
    def test_add_unique_task_and_idempotent(self):
        e=self.edit('added',None,'added-row','add'); self.apply(e)
        result=self.apply(e,revision=2)
        self.assertEqual(result['snapshotRevision'],2)
        self.assertEqual(self.snapshot()['columns'][0]['current'],['original','added'])
    def test_add_duplicate_conflicts(self):
        e=self.edit('added',None,'row','add')
        self.assertEqual(self.apply(e)['acknowledgements'][0]['status'],'conflict')
    def test_publish_failure_never_acknowledges(self):
        e=self.edit()
        with patch.object(publish,'publish_locked',side_effect=OSError('disk failure')):
            with self.assertRaises(OSError): self.apply(e)
        self.assertFalse((self.root/'edit-acknowledgements.json').exists())
        self.assertEqual(self.snapshot()['revision'],1)
    def test_atomic_status_failure_preserves_snapshot(self):
        e=self.edit()
        with patch.object(publish.os,'replace',side_effect=OSError('disk failure')):
            with self.assertRaises(OSError): self.apply(e)
        self.assertEqual(self.snapshot()['revision'],1)
        self.assertFalse((self.root/'edit-acknowledgements.json').exists())
    def test_ack_crash_chain_recovers_without_reverting(self):
        a=self.edit(); b=self.edit('latest','new'); atomic=publish.atomic_json
        def failing(dest,data):
            if dest.name=='edit-acknowledgements.json': raise OSError('crash after snapshot')
            atomic(dest,data)
        with patch.object(publish,'atomic_json',side_effect=failing):
            with self.assertRaises(OSError): self.apply(a,b)
        self.assertEqual(self.snapshot()['revision'],2)
        result=self.apply(a,b,revision=2)
        self.assertEqual(result['snapshotRevision'],2)
        self.assertEqual([r['status'] for r in result['acknowledgements']],['applied','applied'])
        self.assertEqual(self.snapshot()['columns'][0]['current'],['latest'])
    def test_concurrent_later_edit_survives_ack(self):
        first=self.edit(); original=publish.publish_locked; later=[]
        def concurrent(payload,expected,root):
            later.append(self.edit('later','new'))
            return original(payload,expected,root)
        with patch.object(publish,'publish_locked',side_effect=concurrent): self.apply(first)
        self.assertEqual([e['id'] for e in edits.list_pending(self.root)['edits']],[later[0]['id']])
        self.apply(later[0],revision=2)
        self.assertEqual(self.snapshot()['columns'][0]['current'],['later'])
    def test_all_ids_are_explicit(self):
        self.edit()
        with self.assertRaisesRegex(ValueError,'unknown'): edits.apply(['not-in-outbox'],1,self.root)
        self.assertEqual(self.snapshot()['revision'],1)
    def test_legacy_migration(self):
        del self.payload['columns'][0]['items']; publish.publish(self.payload,1,self.root)
        e=self.edit(row='tasks-current-0'); self.apply(e,revision=2)
        self.assertEqual(self.snapshot()['columns'][0]['items'][0]['id'],'tasks-current-0')

    def test_ack_is_written_after_published_revision(self):
        e=self.edit(); atomic=publish.atomic_json
        def check(dest,data):
            if dest.name=='edit-acknowledgements.json':
                self.assertEqual(self.snapshot()['revision'],data['acknowledgements'][0]['snapshotRevision'])
                self.assertEqual(self.snapshot()['columns'][0]['current'],['new'])
            atomic(dest,data)
        with patch.object(publish,'atomic_json',side_effect=check): self.apply(e)
    def test_add_crash_recovery_does_not_duplicate(self):
        e=self.edit('added',None,'added-row','add'); atomic=publish.atomic_json
        def fail(dest,data):
            if dest.name=='edit-acknowledgements.json': raise OSError('crash')
            atomic(dest,data)
        with patch.object(publish,'atomic_json',side_effect=fail):
            with self.assertRaises(OSError): self.apply(e)
        self.apply(e,revision=2)
        self.assertEqual(self.snapshot()['columns'][0]['current'],['original','added'])
    def test_non_task_add_conflicts(self):
        self.payload['columns'][0]['id']='crm'; publish.publish(self.payload,1,self.root)
        e=self.edit('added',None,'new-row','add'); e['columnID']='crm'; self.save_outbox()
        self.assertEqual(self.apply(e,revision=2)['acknowledgements'][0]['status'],'conflict')
    def test_future_edit_conflicts(self):
        e=self.edit(); e['baseSnapshotRevision']=9; self.save_outbox()
        self.assertEqual(self.apply(e)['acknowledgements'][0]['status'],'conflict')
    def test_empty_outbox_no_changes(self):
        self.assertEqual(edits.list_pending(self.root)['edits'],[])
        self.assertEqual(self.snapshot()['revision'],1)

    def test_conflict_resolution_hides_only_superseded_conflict(self):
        first=self.edit(base='stale'); self.apply(first)
        history=json.loads((self.root/'edit-acknowledgements.json').read_text())['acknowledgements'][0]
        replacement=self.edit('resolved',base='original')
        self.assertEqual(len(edits.list_pending(self.root)['conflicts']),1)
        self.apply(replacement)
        self.assertEqual(edits.list_pending(self.root)['conflicts'],[])
        self.assertEqual(self.snapshot()['columns'][0]['current'],['resolved'])
        self.assertEqual(json.loads((self.root/'edit-acknowledgements.json').read_text())['acknowledgements'][0],history)
        self.assertEqual(len(json.loads((self.root/'local-edit-outbox.json').read_text())['edits']),2)
    def test_other_row_apply_does_not_hide_conflict(self):
        first=self.edit(base='stale'); self.apply(first)
        other=self.edit('other',None,'other-row','add'); self.apply(other)
        self.assertEqual(len(edits.list_pending(self.root)['conflicts']),1)
    def test_future_ack_does_not_hide_conflict(self):
        first=self.edit(base='stale'); self.apply(first)
        replacement=self.edit('resolved',base='original'); self.apply(replacement)
        path=self.root/'edit-acknowledgements.json'; data=json.loads(path.read_text())
        data['acknowledgements'][1]['snapshotRevision']=999
        path.write_text(json.dumps(data))
        self.assertEqual(len(edits.list_pending(self.root)['conflicts']),1)
    def test_older_apply_does_not_hide_newer_conflict(self):
        first=self.edit(); self.apply(first)
        later=self.edit('proposal',base='stale'); self.apply(later,revision=2)
        self.assertEqual(len(edits.list_pending(self.root)['conflicts']),1)

if __name__=='__main__': unittest.main()
