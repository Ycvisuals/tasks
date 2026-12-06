import importlib.util
import json
import pathlib
import sys
import tempfile
import unittest
import uuid

SCRIPTS=pathlib.Path(__file__).resolve().parents[1]/'scripts'
sys.path.insert(0,str(SCRIPTS))
spec=importlib.util.spec_from_file_location('task_handoffs',SCRIPTS/'task-handoffs.py')
handoff=importlib.util.module_from_spec(spec)
spec.loader.exec_module(handoff)
class HandoffTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root=pathlib.Path(self.tmp.name)
        self.queue=self.root/'dot-handoffs'
        self.queue.mkdir(mode=0o700)
        self.id,self.row,self.section=map(str,[uuid.uuid4(),uuid.uuid4(),uuid.uuid4()])
        self.subject='Prepare a sample task'
        self.record=dict(schemaVersion=1,id=self.id,taskID=self.row,listID=self.section,text=self.subject,revision=1,createdAt=handoff.publish.stamp())
        self.write(self.queue/(self.id+'.json'),self.record)
        self.write(self.root/'status.json',dict(revision=1,taskLists=[dict(id=self.section,items=[dict(id=self.row,text=self.subject,completed=False)])]))
    def write(self,path,data):
        path.write_text(json.dumps(data))
        path.chmod(0o600)
    def test_confirmed_read_only_request_lifecycle(self):
        self.assertEqual(handoff.work(self.root,'next')['text'],self.subject)
        self.assertEqual(handoff.work(self.root,'claim',self.id)['status'],'claimed')
        self.assertEqual(handoff.work(self.root,'claim',self.id)['status'],'already_claimed')
        with self.assertRaises(ValueError): handoff.work(self.root,'finish',self.id,'no-receipt')
        self.assertEqual(handoff.work(self.root,'finish',self.id,'Sentinel_generic_test_case')['status'],'completed')
        self.assertIsNone(handoff.work(self.root,'next'))
    def test_changed_request_not_claimed(self):
        self.write(self.root/'status.json',dict(revision=2,taskLists=[dict(id=self.section,items=[dict(id=self.row,text='Some other title',completed=False)])]))
        self.assertEqual(handoff.work(self.root,'claim',self.id)['status'],'not_current')
    def test_queue_refuses_symlink_entry(self):
        target=self.queue/(self.id+'.json')
        other=self.root/'other.json'
        target.rename(other)
        target.symlink_to(other)
        self.assertIsNone(handoff.work(self.root,'next'))
