import copy, importlib.util, json, pathlib, tempfile, unittest
ROOT=pathlib.Path(__file__).resolve().parents[1]
spec=importlib.util.spec_from_file_location('publish',ROOT/'scripts/publish.py'); p=importlib.util.module_from_spec(spec); spec.loader.exec_module(p)
class PublishTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory(); self.root=pathlib.Path(self.tmp.name)
        self.payload=json.loads((ROOT/'initial-snapshot.json').read_text())
    def tearDown(self):self.tmp.cleanup()
    def test_publish_round_trip(self):
        result=p.publish(self.payload,0,self.root);self.assertEqual(result['revision'],1);self.assertEqual(json.loads((self.root/'status.json').read_text())['columns'],self.payload['columns'])
    def test_revision_conflict_preserves_previous(self):
        p.publish(self.payload,0,self.root)
        with self.assertRaisesRegex(ValueError,'conflict'):p.publish(self.payload,0,self.root)
        self.assertEqual(json.loads((self.root/'status.json').read_text())['revision'],1)
    def test_invalid_payload_preserves_previous(self):
        p.publish(self.payload,0,self.root);self.payload['columns'][0]['status']='imaginary'
        with self.assertRaises(ValueError):p.publish(self.payload,1,self.root)
        self.assertEqual(json.loads((self.root/'status.json').read_text())['revision'],1)
    def test_duplicate_column_rejected(self):
        self.payload['columns'].append(copy.deepcopy(self.payload['columns'][0]))
        with self.assertRaises(ValueError):p.publish(self.payload,0,self.root)
    def test_unsafe_link_rejected(self):
        self.payload['columns'][0]['sourceURL']='javascript:alert(1)'
        with self.assertRaises(ValueError):p.publish(self.payload,0,self.root)
    def test_older_evidence_rejected(self):
        p.publish(self.payload,0,self.root);self.payload['columns'][0]['verifiedAt']='2025-01-01T00:00:00Z'
        with self.assertRaisesRegex(ValueError,'older evidence'):p.publish(self.payload,1,self.root)
    def test_missing_timezone_rejected(self):
        self.payload['columns'][0]['verifiedAt']='2026-01-01T10:00:00'
        with self.assertRaises(ValueError):p.publish(self.payload,0,self.root)
    def test_future_timestamp_rejected(self):
        self.payload['columns'][0]['verifiedAt']='2030-01-01T10:00:00Z'
        with self.assertRaises(ValueError):p.publish(self.payload,0,self.root)

class ExtendedValidationTests(unittest.TestCase):
    setUp=PublishTests.setUp
    tearDown=PublishTests.tearDown
    def test_parsed_unsafe_urls(self):
        for value in ('https://','https:///missing','https://user:pass@example.org','https://example.org:invalid','https://example.org\\evil','https://example.org/white space','https://example.org\n','file:///tmp/a'):
            with self.subTest(value=value):
                self.payload['columns'][0]['sourceURL']=value
                with self.assertRaises(ValueError): p.publish(self.payload,0,self.root)
    def test_items_stages_and_hundred_rows(self):
        c=self.payload['columns'][0]; c['current']=[f'row {n}' for n in range(100)]; c['next']=[]
        c['items']=[{'id':str(n),'section':'current','text':text,'url':'https://example.org/task?q=1'} for n,text in enumerate(c['current'])]
        c['stages']=[{'id':'one','title':'First step','complete':True}]
        p.publish(self.payload,0,self.root)
        c['next']=['too many']
        with self.assertRaises(ValueError): p.publish(self.payload,1,self.root)
    def test_items_must_agree_with_arrays(self):
        self.payload['columns'][0]['items']=[]
        with self.assertRaisesRegex(ValueError,'agree'): p.publish(self.payload,0,self.root)
    def test_stage_boolean_required(self):
        self.payload['columns'][0]['stages']=[{'id':'s','title':'Step','complete':1}]
        with self.assertRaises(ValueError): p.publish(self.payload,0,self.root)
    def test_item_url_and_duplicate_ids(self):
        c=self.payload['columns'][0]; c['current']=['one','two']; c['next']=[]
        c['items']=[{'id':'same','section':'current','text':s} for s in c['current']]
        with self.assertRaises(ValueError): p.publish(self.payload,0,self.root)
        c['items'][1]['id']='different'; c['items'][0]['url']='javascript:alert(1)'
        with self.assertRaises(ValueError): p.publish(self.payload,0,self.root)

if __name__=='__main__': unittest.main()
