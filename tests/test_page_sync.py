import copy, json, pathlib, sys, tempfile, unittest, uuid
from unittest.mock import patch
ROOT=pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'scripts'))
import page_sync as s
import edits, notion_sync, publish
# Synthetic four-list table; no production Page data.
def task(text):
    return '<li data-checked="false"><p>'+text+'</p></li>'

def items(*labels):
    return '<ul>'+''.join(map(task,labels))+'</ul>'

MARKDOWN = (
    '| <p>משרד</p> | אישי | סידורים | אוטומציות |\n'
    '| - | - | - | - |\n'
    '| '+items('Office task A','Office task B','Office task C','Office task D',
               'Office task E','Office task F','Office task G','Office task H')
    +' | <ul><li><p>Demo project</p>'+items('Demo child A','Demo child B')+'</li></ul>'
    +items('Personal A','Personal B','Personal C','Personal D','Personal E','Personal F')
    +'<p>**ממתין:**</p>'+items('Check sample')
    +' | '+items('Errand A','Errand B','Errand C','Errand D')
    +' | '+items(*('Automation '+str(i) for i in range(10)))
    +'<p>Landing page</p>'+items('Demo rehearsal')+' |'
)
FIXTURE={'content':{'page_id':s.PAGE_ID,'blocks':[{'id':s.BLOCK_ID,'kind':'markdown',
          'hash':s.digest(MARKDOWN),'markdown':MARKDOWN}]}}

class PageSyncTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory(); self.root=pathlib.Path(self.tmp.name)
        payload=json.loads((ROOT/'initial-snapshot.json').read_text())
        publish.publish(payload,0,self.root)
        self.source=s.source_read(FIXTURE)
        self.outbox={'schemaVersion':2,'revision':0,'edits':[]}
        self.run_import()
    def tearDown(self): self.tmp.cleanup()
    def revision(self): return json.loads((self.root/'status.json').read_text())['revision']
    def snapshot(self): return json.loads((self.root/'status.json').read_text())
    def run_import(self,read=None):
        read=read or FIXTURE
        s.prepare(read,[],self.revision(),self.root)
        self.assertEqual(s.verify_commit(read,self.root)['status'],'verified')
        return s.finalize(self.revision(),self.root)
    def readback(self,markdown):
        return {'content':{'page_id':s.PAGE_ID,'blocks':[{'id':s.BLOCK_ID,'kind':'markdown','hash':s.digest(markdown),'markdown':markdown}]}}
    def edit(self,operation='replace',list_index=0,row_index=0,**values):
        lists=self.snapshot()['taskLists']; column=lists[list_index]
        row=column['items'][row_index]
        e={'id':str(uuid.uuid4()),'sequence':len(self.outbox['edits'])+1,'target':'pageTask','listID':column['id'],'rowID':row['id'],'operation':operation,'baseText':row['text'],'text':'Edited task','createdAt':publish.stamp(),'baseSnapshotRevision':self.revision(),'basePageHash':self.source['hash']}
        if operation=='rename':
            e.update(target='pageList',baseText=column['title'],text='Renamed list'); e.pop('rowID')
        if operation=='setCompleted': e.update(baseCompleted=False,completed=True)
        if operation=='add': e.update(rowID=str(uuid.uuid4()),baseText=None,text='New task')
        e.update(values);self.outbox['edits'].append(e);self.outbox['revision']+=1
        publish.atomic_json(self.root/'local-edit-outbox.json',self.outbox)
        return e
    def prepare(self,*es,read=None): return s.prepare(read or FIXTURE,[e['id'] for e in es],self.revision(),self.root)
    def commit(self,result):
        raw=result['operation']['markdown'] if result['operation'] else self.source['markdown']
        self.assertEqual(s.verify_commit(self.readback(raw),self.root)['status'],'verified')
        return s.finalize(self.revision(),self.root)
    def test_four_list_page_import_preserves_project_columns(self):
        snap=self.snapshot()
        self.assertEqual([c['title'] for c in snap['taskLists']],['משרד','אישי','סידורים','אוטומציות'])
        self.assertEqual([len(c['items']) for c in snap['taskLists']],[8,10,4,11])
        self.assertEqual(snap['columns'],json.loads((ROOT/'initial-snapshot.json').read_text())['columns'])
        parent=snap['taskLists'][1]['items'][0]
        self.assertFalse(parent['checkable'])
        self.assertEqual(snap['taskLists'][1]['items'][1]['parentID'],parent['id'])
    def test_lossless_replace(self):
        e=self.edit(text='New <task> | & title'); before=self.source['markdown']
        plan=self.prepare(e); after=plan['operation']['markdown']
        self.assertEqual(plan['operation']['expected_hash'],self.source['hash'])
        self.assertEqual(after,before.replace(e['baseText'],'New &lt;task&gt; &#124; &amp; title',1))
        self.commit(plan)
        self.assertEqual(self.snapshot()['taskLists'][0]['items'][0]['text'],e['text'])
        self.assertEqual(self.snapshot()['taskLists'][0]['items'][0]['id'],e['rowID'])
    def test_add_list_and_task_preserves_existing_cells_and_ids(self):
        before=self.snapshot()['taskLists']
        list_id=str(uuid.uuid4())
        category=self.edit('add',target='pageList',listID=list_id,text='Tech & AI | demos')
        row=self.edit('add',listID=list_id,text='New list task')
        with self.assertRaisesRegex(ValueError,'predecessors'):
            self.prepare(row)
        result=self.prepare(category,row)
        self.assertEqual([r['status'] for r in result['results']],['applied','applied'])
        self.assertEqual(result['taskLists'][:4],before)
        raw=result['operation']['markdown']
        self.assertTrue(all(new.startswith(previous) for new,previous in zip(raw.splitlines(),MARKDOWN.splitlines())))
        self.commit(result)
        self.assertEqual(self.snapshot()['taskLists'][-1],{
            'id':list_id,'title':'Tech & AI | demos',
            'items':[{'id':row['rowID'],'text':'New list task','checkable':True,'completed':False}]
        })
        _,desired=notion_sync.verified_tasks(self.root,self.readback(raw))
        self.assertEqual(desired[row['rowID']][notion_sync.LIST],'Tech & AI | demos')

    def test_delete_empty_list_preserves_other_cells_even_if_list_is_first(self):
        title,separator,body=MARKDOWN.splitlines()
        with_empty='| New list '+title+'\n| - '+separator+'\n| <p></p> '+body
        read=self.readback(with_empty)
        self.run_import(read)
        original=self.snapshot()['taskLists']
        e=self.edit('delete',list_index=1,target='pageList',listID=original[0]['id'],baseText='New list',text='New list',
                    basePageHash=s.digest(with_empty))
        result=self.prepare(e,read=read)
        self.assertEqual(result['operation']['markdown'],MARKDOWN)
        self.assertEqual(result['taskLists'],original[1:])
        self.commit(result)
        self.assertEqual(self.snapshot()['taskLists'],original[1:])

    def test_delete_list_keeps_tasks_and_non_task_content(self):
        e=self.edit('delete',target='pageList',baseText='משרד',text='משרד')
        result=s.plan(self.source,s.parse_table(MARKDOWN),[e])
        self.assertEqual(result['intendedMarkdown'],MARKDOWN)
        self.assertEqual(result['results'][0]['status'],'conflict')
        raw='| Plain note | Empty |\n| - | - |\n| <p>Keep this note</p> | |'
        model=s.parse_table(raw)
        e.update(listID=model['lists'][0]['id'],baseText='Plain note',text='Plain note',basePageHash=s.digest(raw))
        source=dict(self.source,markdown=raw,hash=s.digest(raw))
        result=s.plan(source,model,[e])
        self.assertEqual(result['intendedMarkdown'],raw)
        self.assertEqual(result['results'][0]['status'],'conflict')
    def test_nested_add_keeps_parent_siblings_and_existing_branch_ids(self):
        before=self.snapshot()['taskLists']
        parent=before[1]['items'][0]
        child=self.edit('add',list_index=1,parentID=parent['id'],text='New subtask')
        grand=self.edit('add',list_index=1,parentID=child['rowID'],text='New grandchild')
        with self.assertRaisesRegex(ValueError,'predecessors'):
            self.prepare(grand)
        planned=self.prepare(child,grand)
        self.assertEqual([x['status'] for x in planned['results']],['applied','applied'])
        self.commit(planned)
        after=self.snapshot()['taskLists']
        remaining=[r for r in after[1]['items'] if r['id'] not in {child['rowID'],grand['rowID']}]
        self.assertEqual(remaining,before[1]['items'])
        rows={r['id']:r for r in after[1]['items']}
        self.assertEqual(rows[child['rowID']]['parentID'],parent['id'])
        self.assertEqual(rows[grand['rowID']]['parentID'],child['rowID'])

    def test_nested_add_to_leaf_and_new_toplevel_in_same_batch(self):
        parent=self.edit('add',text='Parent')
        child=self.edit('add',parentID=parent['rowID'],text='Child')
        result=self.prepare(parent,child)
        self.commit(result)
        added=self.snapshot()['taskLists'][0]['items'][-2:]
        self.assertEqual([r['id'] for r in added],[parent['rowID'],child['rowID']])
        self.assertEqual(added[1]['parentID'],added[0]['id'])

    def test_nested_add_refuses_missing_parent(self):
        task=self.edit('add',parentID=str(uuid.uuid4()),text='Do not make this a root task')
        result=self.prepare(task)
        self.assertIsNone(result['operation'])
        self.assertEqual(result['results'][0]['status'],'conflict')

    def test_add_before_preserves_first_position_at_both_depths(self):
        before=self.snapshot()['taskLists']
        root=self.edit('add',beforeID=before[0]['items'][0]['id'],text='First visible task')
        parent, child=before[1]['items'][:2]
        nested=self.edit('add',list_index=1,parentID=parent['id'],beforeID=child['id'],text='First visible child')
        result=self.prepare(root,nested)
        self.assertEqual([r['status'] for r in result['results']],['applied','applied'])
        self.commit(result)
        after=self.snapshot()['taskLists']
        self.assertEqual([r['id'] for r in after[0]['items'][:2]],[root['rowID'],before[0]['items'][0]['id']])
        self.assertEqual([r['id'] for r in after[1]['items'][:3]],[parent['id'],nested['rowID'],child['id']])
        self.assertEqual(after[1]['items'][1]['parentID'],parent['id'])

    def test_insert_root_and_nested_siblings_after_complete_branches(self):
        before=self.snapshot()['taskLists'][1]['items']
        parent, first_child=before[:2]
        first_following_root=next(i for i,row in enumerate(before[1:],1) if 'parentID' not in row)
        grandchild=self.edit('add',list_index=1,parentID=first_child['id'],text='Grandchild')
        child=self.edit('add',list_index=1,parentID=parent['id'],afterID=first_child['id'],text='Child sibling')
        root=self.edit('add',list_index=1,afterID=parent['id'],text='Root sibling')
        next_root=self.edit('add',list_index=1,afterID=root['rowID'],text='Next root sibling')
        with self.assertRaisesRegex(ValueError,'predecessors'):
            self.prepare(next_root)
        self.commit(self.prepare(grandchild,child,root,next_root))
        rows=self.snapshot()['taskLists'][1]['items']
        self.assertEqual([r['id'] for r in rows],
                         [r['id'] for r in before[:2]]+[grandchild['rowID'],child['rowID']]+
                         [r['id'] for r in before[2:first_following_root]]+[root['rowID'],next_root['rowID']]+
                         [r['id'] for r in before[first_following_root:]])
        self.assertEqual(rows[3]['parentID'],parent['id'])
        self.assertNotIn('parentID', rows[first_following_root+2])

    def test_sibling_add_refuses_anchor_at_wrong_depth(self):
        child=self.snapshot()['taskLists'][1]['items'][1]
        task=self.edit('add',list_index=1,afterID=child['id'])
        result=self.prepare(task)
        self.assertIsNone(result['operation'])
        self.assertEqual(result['results'][0]['status'],'conflict')

    def test_multiline_task_round_trip_preserves_link_escapes_and_identity(self):
        before=self.snapshot()['taskLists'][0]['items'][0]
        link='<a href="https://example.org/task">First<br />line</a>'
        source=self.readback(self.source['markdown'].replace(before['text'],link,1))
        self.run_import(source)
        text='שורה ראשונה\n\nKeep | & <br>'
        edited=self.edit(text=text)
        added=self.edit('add',afterID=edited['rowID'],text='Another\nמשימה')
        result=self.prepare(edited,added,read=source)
        self.assertEqual(len(result['operation']['markdown'].split('\n')),3)
        self.assertIn('<a href="https://example.org/task">שורה ראשונה<br><br>Keep &#124; &amp; &lt;br&gt;</a>',
                      result['operation']['markdown'])
        self.commit(result)
        rows=self.snapshot()['taskLists'][0]['items']
        self.assertEqual([r['id'] for r in rows[:2]],[edited['rowID'],added['rowID']])
        self.assertEqual([r['text'] for r in rows[:2]],[text,added['text']])
        self.assertEqual(rows[0]['url'],'https://example.org/task')

    def test_delete_one_checkbox_preserves_other_ids_and_readback(self):
        before=self.snapshot()['taskLists']
        task=before[0]['items'][1]
        result=self.prepare(self.edit('delete',row_index=1,text=task['text'],baseCompleted=False))
        self.assertEqual(result['results'][0]['status'],'applied')
        self.commit(result)
        after=self.snapshot()['taskLists']
        self.assertEqual(after[0]['items'],before[0]['items'][:1]+before[0]['items'][2:])
        self.assertEqual(before[1:],after[1:])

    def move_fixture(self):
        markdown=(
            '| Office | Personal | Errands | Automation |\n'
            '| - | - | - | - |\n'
            '| <p>Office note</p><ul data-spread="true"><li><p>Parent heading</p>'
            '<ul data-spread="true"><li data-checked="false"><p><a href="https://example.org/task">Moved task</a></p>'
            '<ul><li data-checked="true"><p>Completed child</p></li></ul></li>'
            '<li data-checked="false"><p>Following sibling</p></li></ul></li></ul>'
            ' | <ul><li data-checked="false"><p>Destination task</p></li></ul> | <p>Empty note</p> | <p></p> |'
        )
        read=self.readback(markdown)
        self.run_import(read)
        self.source=s.source_read(read)
        return read,self.snapshot()['taskLists']

    def transfer(self,lists,from_index,to_index,task,branch,**placement):
        position={'destinationListID':lists[to_index]['id'],'branchIDs':branch,**placement}
        if task.get('parentID'):
            position['sourceParentID']=task['parentID']
        return self.edit('move',list_index=from_index,rowID=task['id'],
                         baseText=task['text'],text=task['text'],move=position)

    def test_move_linked_branch_between_lists_keeps_all_ids_and_markup(self):
        read,before=self.move_fixture()
        _,original=notion_sync.verified_tasks(self.root,read)
        notion_rows=[dict(item,url='https://app.notion.com/p/'+uuid.uuid4().hex) for item in original.values()]
        heading,task,child,sibling=before[0]['items']
        destination=before[1]['items'][0]
        transfer=self.transfer(before,0,1,task,[task['id'],child['id']],beforeID=destination['id'])
        plan=self.prepare(transfer,read=read)
        self.assertEqual(plan['results'][0]['status'],'applied')
        raw=plan['operation']['markdown']
        self.assertEqual(raw.count('https://example.org/task'),1)
        self.assertIn('<p>Office note</p>',raw)
        self.commit(plan)
        after=self.snapshot()['taskLists']
        self.assertEqual(after[0]['items'],[heading,sibling])
        self.assertEqual(after[1]['items'],[{k:v for k,v in task.items() if k!='parentID'},child,destination])
        self.assertEqual(after[2:],before[2:])
        mirror={'view':notion_sync.TASK_VIEW,'observedAt':publish.stamp(),'pages':[
            {'start_cursor':None,'result':{'results':notion_rows,'has_more':False}}]}
        plan=notion_sync.sync_tasks(self.root,{'page':self.readback(raw),'notion':mirror},verify=False)
        self.assertFalse(plan['create'])
        self.assertTrue(any(item['properties'].get(notion_sync.LIST)==before[1]['title'] for item in plan['update']))

    def test_undo_move_restores_nested_position_from_an_empty_destination(self):
        read,before=self.move_fixture()
        heading,task,child,sibling=before[0]['items']
        branch=[task['id'],child['id']]
        transfer=self.transfer(before,0,2,task,branch)
        plan=self.prepare(transfer,read=read)
        moved=self.readback(plan['operation']['markdown'])
        self.commit(plan)
        after=self.snapshot()['taskLists']
        moved_task,moved_child=after[2]['items']
        self.assertNotIn('parentID',moved_task)
        self.assertEqual(moved_child,child)
        reverse=self.transfer(after,2,0,moved_task,branch,parentID=heading['id'],beforeID=sibling['id'])
        plan=self.prepare(reverse,read=moved)
        self.assertEqual(plan['operation']['markdown'],self.source['markdown'])
        self.commit(plan)
        self.assertEqual(self.snapshot()['taskLists'],before)

    def test_move_refuses_concurrent_change_to_the_branch(self):
        read,before=self.move_fixture()
        _,task,child,_=before[0]['items']
        transfer=self.transfer(before,0,1,task,[task['id'],child['id']])
        changed=self.readback(self.source['markdown'].replace('Completed child</p></li>',
            'Completed child</p></li><li data-checked="false"><p>Concurrent child</p></li>',1))
        plan=self.prepare(transfer,read=changed)
        self.assertIsNone(plan['operation'])
        self.assertEqual(plan['results'][0]['status'],'conflict')

    def test_indent_within_one_list_keeps_the_branch_and_undo_restores_its_position(self):
        read,before=self.move_fixture()
        heading,task,child,parent=before[0]['items']
        branch=[task['id'],child['id']]
        indent=self.transfer(before,0,0,task,branch,parentID=parent['id'])
        plan=self.prepare(indent,read=read)
        self.assertEqual(plan['results'][0]['status'],'applied')
        indented=self.readback(plan['operation']['markdown'])
        self.commit(plan)
        after=self.snapshot()['taskLists']
        self.assertEqual(after[0]['items'],[heading,parent,dict(task,parentID=parent['id']),child])
        self.assertEqual(after[1:],before[1:])
        reverse=self.transfer(after,0,0,after[0]['items'][2],branch,parentID=heading['id'],beforeID=parent['id'])
        plan=self.prepare(reverse,read=indented)
        self.assertEqual(plan['operation']['markdown'],self.source['markdown'])
        self.commit(plan)
        self.assertEqual(self.snapshot()['taskLists'],before)

    def test_indent_under_the_preceding_task_then_edit_text(self):
        read,before=self.move_fixture()
        _,parent,_,task=before[0]['items']
        indent=self.transfer(before,0,0,task,[task['id']],parentID=parent['id'])
        rename=self.edit('replace',row_index=3,text='Edited during indentation')
        with self.assertRaisesRegex(ValueError,'predecessors'):
            self.prepare(rename,read=read)
        plan=self.prepare(indent,rename,read=read)
        self.assertEqual([item['status'] for item in plan['results']],['applied','applied'])
        self.commit(plan)
        after=self.snapshot()['taskLists'][0]['items']
        self.assertEqual(after[-1]['id'],task['id'])
        self.assertEqual(after[-1]['parentID'],parent['id'])
        self.assertEqual(after[-1]['text'],'Edited during indentation')

    def test_move_and_later_edit_wait_for_pending_branch_predecessors(self):
        read,before=self.move_fixture()
        _,task,child,_=before[0]['items']
        new_child=self.edit('add',parentID=task['id'],text='New child')
        transfer=self.transfer(before,0,1,task,[task['id'],child['id'],new_child['rowID']])
        rename=self.edit('replace',list_index=1,rowID=task['id'],baseText=task['text'],text='Moved and renamed')
        with self.assertRaisesRegex(ValueError,'predecessors'):
            self.prepare(transfer,read=read)
        with self.assertRaisesRegex(ValueError,'predecessors'):
            self.prepare(rename,read=read)
        plan=self.prepare(new_child,transfer,rename,read=read)
        self.assertEqual([result['status'] for result in plan['results']],['applied']*3)
        self.commit(plan)
        rows={row['id']:row for row in self.snapshot()['taskLists'][1]['items']}
        self.assertEqual(rows[task['id']]['text'],'Moved and renamed')
        self.assertEqual(rows[new_child['rowID']]['parentID'],task['id'])

    def undo_delete(self, deletion):
        keys=('listID','rowID','baseText','text','baseCompleted','basePageHash')
        return self.edit('undoDelete', undoDeleteID=deletion['id'], **{key:deletion[key] for key in keys})

    def test_undo_cancels_delete_even_if_worker_selected_only_the_original(self):
        before=self.snapshot()['taskLists']
        deletion=self.edit('delete',text=before[0]['items'][0]['text'],baseCompleted=False)
        undo=self.undo_delete(deletion)
        result=self.prepare(deletion)
        self.assertIsNone(result['operation'])
        self.assertEqual({r['editID']:r['status'] for r in result['results']},{deletion['id']:'applied',undo['id']:'applied'})
        self.commit(result)
        self.assertEqual(self.snapshot()['taskLists'],before)

    def test_undo_after_commit_recovers_original_nested_link_and_order(self):
        raw=self.source['markdown'].replace('<p>Demo child B</p>',
            '<p><a href="https://example.org/flight">Linked nested task</a></p>',1)
        self.run_import(self.readback(raw))
        before=self.snapshot()['taskLists']
        index=next(i for i,row in enumerate(before[1]['items']) if row['text']=='Linked nested task')
        task=before[1]['items'][index]
        deletion=self.edit('delete',list_index=1,row_index=index,text=task['text'],baseCompleted=False,basePageHash=s.digest(raw))
        removed=self.prepare(deletion,read=self.readback(raw))
        removed_markdown=removed['operation']['markdown']
        self.commit(removed)
        undo=self.undo_delete(deletion)
        restored=self.prepare(undo,read=self.readback(removed_markdown))
        self.assertEqual(restored['operation']['expected_hash'],s.digest(removed_markdown))
        self.assertEqual(restored['operation']['markdown'],raw)
        self.commit(restored)
        self.assertEqual(self.snapshot()['taskLists'],before)

    def test_undo_preserves_remote_edits_in_the_deleted_tasks_list(self):
        task=self.snapshot()['taskLists'][0]['items'][0]
        deletion=self.edit('delete',text=task['text'],baseCompleted=False)
        removed=self.prepare(deletion)
        raw=removed['operation']['markdown'].replace('Office task C','Updated independently',1)
        self.commit(removed)
        undo=self.undo_delete(deletion)
        result=self.prepare(undo,read=self.readback(raw))
        self.assertIsNone(result['operation'])
        self.assertEqual(result['results'][0]['status'],'conflict')

    def test_delete_refuses_concurrent_page_change(self):
        task=self.snapshot()['taskLists'][0]['items'][0]
        e=self.edit('delete',text=task['text'],baseCompleted=False)
        remote=self.source['markdown'].replace('Office task C','Updated concurrently',1)
        result=self.prepare(e,read=self.readback(remote))
        self.assertIsNone(result['operation'])
        self.assertEqual(result['results'][0]['status'],'conflict')

    def test_delete_refuses_parent_with_children(self):
        raw=self.source['markdown'].replace('<li><p>Demo project','<li data-checked="false"><p>Demo project',1)
        self.run_import(self.readback(raw))
        task=self.snapshot()['taskLists'][1]['items'][0]
        e=self.edit('delete',list_index=1,text=task['text'],baseCompleted=False,basePageHash=s.digest(raw))
        result=self.prepare(e,read=self.readback(raw))
        self.assertIsNone(result['operation'])
        self.assertIn('subtasks',result['results'][0]['note'])

    def test_clear_parent_title_promotes_children_and_undo_restores_branch(self):
        raw=self.source['markdown'].replace('<li><p>Demo project','<li data-checked="false"><p>Demo project',1)
        raw=raw.replace('<p>Demo child A</p></li>',
                        '<p>Demo child A</p>'+items('Grandchild kept in its branch')+'</li>',1)
        read=self.readback(raw)
        self.run_import(read)
        original=self.snapshot()['taskLists']
        parent=original[1]['items'][0]
        children=[r['id'] for r in original[1]['items'] if r.get('parentID')==parent['id']]
        deletion=self.edit('delete',list_index=1,text=parent['text'],baseCompleted=False,basePageHash=s.digest(raw),
                           promotedChildIDs=children)
        result=self.prepare(deletion,read=read)
        self.assertEqual(result['results'][0]['status'],'applied')
        self.commit(result)
        remaining=self.snapshot()['taskLists'][1]['items']
        self.assertEqual([r['id'] for r in remaining],[r['id'] for r in original[1]['items'][1:]])
        self.assertEqual([r['id'] for r in remaining if r['id'] in children and 'parentID' not in r],children)
        self.assertEqual(remaining[1]['parentID'],children[0])
        undo=self.undo_delete(deletion)
        undo['promotedChildIDs']=children
        publish.atomic_json(self.root/'local-edit-outbox.json',self.outbox)
        restored=self.prepare(undo,read=self.readback(result['operation']['markdown']))
        self.assertEqual(restored['operation']['markdown'],raw)
        self.commit(restored)
        self.assertEqual(self.snapshot()['taskLists'],original)

    def test_rename_and_checkbox(self):
        a=self.edit('rename'); b=self.edit('setCompleted')
        plan=self.prepare(a,b); self.commit(plan)
        self.assertEqual(self.snapshot()['taskLists'][0]['title'],'Renamed list')
        self.assertTrue(self.snapshot()['taskLists'][0]['items'][0]['completed'])
    def test_append_keeps_context_and_id(self):
        e=self.edit('add'); plan=self.prepare(e); self.commit(plan)
        self.assertEqual(self.snapshot()['taskLists'][0]['items'][-1]['id'],e['rowID'])
        self.assertIn('<p>**ממתין:**</p>',plan['operation']['markdown'])
        self.assertIn('<p>Landing page</p>',plan['operation']['markdown'])
    def test_three_way_preserves_unrelated_remote_change(self):
        e=self.edit()
        remote=self.source['markdown'].replace('Office task C','Office task C updated')
        plan=self.prepare(e,read=self.readback(remote))
        self.assertIn('Office task C updated',plan['operation']['markdown'])
        self.assertEqual(plan['operation']['expected_hash'],s.digest(remote))
        self.commit(plan)
    def test_changed_target_conflicts_without_overwrite(self):
        e=self.edit(); remote=self.source['markdown'].replace(e['baseText'],'Remote replacement')
        plan=self.prepare(e,read=self.readback(remote))
        self.assertIsNone(plan['operation']); self.assertEqual(plan['results'][0]['status'],'conflict')
        self.assertEqual(s.verify_commit(self.readback(remote),self.root)['status'],'verified')
        s.finalize(self.revision(),self.root)
        self.assertEqual(len(edits.list_pending(self.root)['conflicts']),1)
    def test_unverified_commit_cannot_ack(self):
        e=self.edit(); self.prepare(e)
        with self.assertRaisesRegex(ValueError,'readback'): s.finalize(self.revision(),self.root)
        self.assertFalse((self.root/'edit-acknowledgements.json').exists())
    def test_unknown_write_not_retried_or_acked(self):
        e=self.edit(); self.prepare(e)
        remote=self.source['markdown'].replace('Office task C','Other remote edit')
        self.assertEqual(s.verify_commit(self.readback(remote),self.root)['status'],'uncertain')
        with self.assertRaises(ValueError): s.finalize(self.revision(),self.root)
        with self.assertRaisesRegex(ValueError,'unfinished'): self.prepare(e)
    def test_uncommitted_readback(self):
        e=self.edit(); self.prepare(e)
        self.assertEqual(s.verify_commit(FIXTURE,self.root)['status'],'base_unchanged')
        self.assertFalse((self.root/'edit-acknowledgements.json').exists())
    def test_publish_failure_after_page_commit_recovers(self):
        e=self.edit(); plan=self.prepare(e)
        s.verify_commit(self.readback(plan['operation']['markdown']),self.root)
        with patch.object(publish,'publish_locked',side_effect=OSError('disk failure')):
            with self.assertRaises(OSError): s.finalize(self.revision(),self.root)
        self.assertFalse((self.root/'edit-acknowledgements.json').exists())
        s.finalize(self.revision(),self.root)
        self.assertEqual(self.snapshot()['taskLists'][0]['items'][0]['text'],e['text'])
    def test_ack_failure_recovery_does_not_republish_or_duplicate(self):
        e=self.edit('add'); plan=self.prepare(e)
        s.verify_commit(self.readback(plan['operation']['markdown']),self.root)
        atomic=publish.atomic_json
        def fail(path,data):
            if path.name=='edit-acknowledgements.json': raise OSError('ack failure')
            atomic(path,data)
        with patch.object(publish,'atomic_json',side_effect=fail):
            with self.assertRaises(OSError): s.finalize(self.revision(),self.root)
        revision=self.revision(); s.finalize(revision,self.root)
        self.assertEqual(self.revision(),revision)
        self.assertEqual(sum(i['id']==e['rowID'] for c in self.snapshot()['taskLists'] for i in c['items']),1)
    def test_concurrent_outbox_append_preserved(self):
        a=self.edit(); plan=self.prepare(a); b=self.edit(text='Later',baseText=a['text'])
        self.commit(plan)
        self.assertEqual([e['id'] for e in edits.list_pending(self.root)['edits']],[b['id']])
    def test_revision_guard_keeps_project_updates(self):
        e=self.edit(); plan=self.prepare(e); expected=self.revision()
        snapshot=self.snapshot(); snapshot['columns'][0]['summary']='Independent update'
        publish.publish(snapshot,expected,self.root)
        s.verify_commit(self.readback(plan['operation']['markdown']),self.root)
        with self.assertRaisesRegex(ValueError,'revision'): s.finalize(expected,self.root)
        s.finalize(self.revision(),self.root)
        self.assertEqual(self.snapshot()['columns'][0]['summary'],'Independent update')
    def test_v2_page_edits_rejected_by_legacy_apply(self):
        e=self.edit()
        with self.assertRaisesRegex(ValueError,'page_sync'): edits.apply([e['id']],self.revision(),self.root)
    def test_v2_column_title(self):
        e=self.edit('rename');e.update(target='columnTitle',columnID=self.snapshot()['columns'][0]['id'],baseText=self.snapshot()['columns'][0]['title'],text='Custom heading')
        publish.atomic_json(self.root/'local-edit-outbox.json',self.outbox)
        edits.apply([e['id']],self.revision(),self.root)
        self.assertEqual(self.snapshot()['columns'][0]['title'],'Custom heading')
    def test_context_not_checkable(self):
        e=self.edit('setCompleted',list_index=1)
        self.assertEqual(self.prepare(e)['results'][0]['status'],'conflict')
    def test_wrong_page_hash_rejected(self):
        read=copy.deepcopy(FIXTURE);read['content']['blocks'][0]['hash']='0'*64
        with self.assertRaises(ValueError): s.source_read(read)
    def test_unsupported_structure_fail_closed(self):
        with self.assertRaises(ValueError): s.parse_table(self.source['markdown']+'\n| extra | body | row | no |')
    def test_stable_ids_on_unrelated_remote_changes(self):
        first=self.snapshot()['taskLists'][0]['items'][0]['id']
        self.run_import(self.readback(self.source['markdown'].replace('Office task C','Office task C updated')))
        self.assertEqual(self.snapshot()['taskLists'][0]['items'][0]['id'],first)
    def test_nested_label_change_preserves_parent_and_children(self):
        e=self.edit(list_index=1,row_index=1); plan=self.prepare(e); self.commit(plan)
        items=self.snapshot()['taskLists'][1]['items']
        self.assertEqual(items[1]['parentID'],items[0]['id'])
        self.assertEqual(items[2]['text'],'Demo child B')

    def test_rejected_guard_can_rebase_without_ack(self):
        e=self.edit(); plan=self.prepare(e)
        read=self.readback(self.source['markdown'].replace('Office task C','Office task C changed'))
        receipt={'error':{'commit_status':'not_committed','details':{'operation_results':[{'status':'rejected'}]}}}
        self.assertEqual(s.abandon(read,receipt,plan['transactionID'],self.root)['status'],'abandoned')
        rebased=self.prepare(e,read=read)
        self.assertEqual(rebased['operation']['expected_hash'],s.source_read(read)['hash'])
        self.assertFalse((self.root/'edit-acknowledgements.json').exists())
    def test_unknown_receipt_cannot_abandon_even_if_base_unchanged(self):
        e=self.edit(); plan=self.prepare(e)
        with self.assertRaisesRegex(ValueError,'not_committed'):
            s.abandon(FIXTURE,{'error':{'commit_status':'unknown'}},plan['transactionID'],self.root)
    def test_wrong_transaction_cannot_abandon(self):
        e=self.edit();self.prepare(e)
        with self.assertRaisesRegex(ValueError,'identity'):
            s.abandon(FIXTURE,{'error':{'commit_status':'not_committed'}},'wrong-id',self.root)
    def test_link_wrapper_preserved_on_text_edit(self):
        raw=self.source['markdown'].replace('Office task A','<a href="https://example.org/item">Original linked task</a>')
        source=self.readback(raw);self.run_import(source)
        e=self.edit(text='Linked update'); result=self.prepare(e,read=source)
        self.assertIn('<a href="https://example.org/item">Linked update</a>',result['operation']['markdown'])
        self.commit(result)
        self.assertEqual(self.snapshot()['taskLists'][0]['items'][0]['url'],'https://example.org/item')
    def test_remote_checkbox_and_local_text_merge(self):
        e=self.edit(); raw=self.source['markdown'].replace('data-checked="false"','data-checked="true"',1)
        result=self.prepare(e,read=self.readback(raw));self.commit(result)
        self.assertTrue(self.snapshot()['taskLists'][0]['items'][0]['completed'])
    def test_remote_list_rename_preserves_identity(self):
        old=self.snapshot()['taskLists'][0]['id']
        self.run_import(self.readback(self.source['markdown'].replace('<p>משרד</p>','<p>משרד חדש</p>')))
        self.assertEqual(self.snapshot()['taskLists'][0]['id'],old)
    def test_duplicate_remote_task_does_not_guess_identity(self):
        e=self.edit();raw=self.source['markdown'].replace('Office task B',e['baseText'])
        result=self.prepare(e,read=self.readback(raw))
        self.assertEqual(result['results'][0]['status'],'conflict')
        self.assertIsNone(result['operation'])
    def test_same_target_edit_chain(self):
        a=self.edit(text='First');b=self.edit(text='Second',baseText='First')
        with self.assertRaisesRegex(ValueError,'predecessors'): self.prepare(b)
        result=self.prepare(a,b);self.commit(result)
        self.assertEqual(self.snapshot()['taskLists'][0]['items'][0]['text'],'Second')
    def test_checkbox_applied_does_not_hide_text_conflict(self):
        a=self.edit(baseText='stale'); result=self.prepare(a)
        self.commit(result)
        b=self.edit('setCompleted');result=self.prepare(b);self.commit(result)
        self.assertEqual(len(edits.list_pending(self.root)['conflicts']),1)
    def test_snapshot_validation_rejects_bad_task_parent(self):
        snapshot=self.snapshot();snapshot['taskLists'][0]['items'][0]['parentID']='missing'
        with self.assertRaises(ValueError): publish.validate(snapshot)

    def test_repeated_import_is_noop(self):
        before=(self.root/'status.json').read_bytes(); page=copy.deepcopy(self.snapshot()['taskPage'])
        self.run_import()
        self.assertEqual((self.root/'status.json').read_bytes(),before)
        self.assertEqual(self.snapshot()['taskPage'],page)
    def test_long_title_and_task_rejected_before_prepare(self):
        e=self.edit('rename',text='x'*121)
        with self.assertRaises(ValueError): self.prepare(e)
        self.outbox['edits']=[]
        e=self.edit(text='x'*2001)
        with self.assertRaises(ValueError): self.prepare(e)

    def test_column_title_chain_ack_crash_recovers(self):
        column=self.snapshot()['columns'][0]
        a=self.edit('rename');a.update(target='columnTitle',columnID=column['id'],baseText=column['title'],text='First title')
        b=self.edit('rename');b.update(target='columnTitle',columnID=column['id'],baseText='First title',text='Second title')
        publish.atomic_json(self.root/'local-edit-outbox.json',self.outbox)
        atomic=publish.atomic_json
        def fail(path,data):
            if path.name=='edit-acknowledgements.json': raise OSError('crash')
            atomic(path,data)
        with patch.object(publish,'atomic_json',side_effect=fail):
            with self.assertRaises(OSError): edits.apply([a['id'],b['id']],self.revision(),self.root)
        revision=self.revision()
        result=edits.apply([a['id'],b['id']],revision,self.root)
        self.assertEqual([r['status'] for r in result['acknowledgements']],['applied','applied'])
        self.assertEqual(self.revision(),revision)
        self.assertEqual(self.snapshot()['columns'][0]['title'],'Second title')

if __name__=='__main__': unittest.main()

