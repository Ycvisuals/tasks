#!/usr/bin/env python3
"""Local-only immutable outbox bridge. Review list-pending, then apply explicit IDs.

python3 scripts/edits.py list-pending
python3 scripts/edits.py apply --expected-revision 7 --edit-id UUID [--edit-id UUID]

A stale revision requires rereading and reviewing the snapshot. Conflict receipts
are terminal: resolve by a new UI edit, never erase/rewrite the user's outbox.
"""
import argparse, copy, json, pathlib, uuid
import publish
ROOT=publish.ROOT

def read_json(path, default):
    return json.loads(path.read_text()) if path.exists() else default

def read_outbox(root):
    data=read_json(root/'local-edit-outbox.json',{'schemaVersion':1,'revision':0,'edits':[]})
    if data.get('schemaVersion') not in (1,2) or type(data.get('revision')) is not int or data['revision']<0 or not isinstance(data.get('edits'),list): raise ValueError('invalid outbox')
    ids=set(); sequences=set()
    for e in data['edits']:
        if not isinstance(e,dict): raise ValueError('invalid edit')
        try: uuid.UUID(e['id'])
        except (ValueError,TypeError,KeyError,AttributeError): raise ValueError('invalid edit UUID')
        if e['id'] in ids: raise ValueError('duplicate edit id')
        ids.add(e['id'])
        if type(e.get('sequence')) is not int or e['sequence']<0 or e['sequence'] in sequences: raise ValueError('invalid/duplicate sequence')
        sequences.add(e['sequence'])
        if e.get('target') is not None:
            if data['schemaVersion']!=2: raise ValueError('v2 edit requires v2 outbox')
            if type(e.get('baseSnapshotRevision')) is not int or e['baseSnapshotRevision']<1: raise ValueError('invalid base revision')
            publish.timestamp(e.get('createdAt'))
            target=e['target']; op=e.get('operation')
            if target not in ('pageTask','pageList','columnTitle'): raise ValueError('invalid target')
            required=('columnID',) if target=='columnTitle' else ('listID',)
            if target=='pageTask': required+=('rowID',)
            for name in required:
                if not isinstance(e.get(name),str) or not e[name].strip(): raise ValueError('missing '+name)
            if target=='columnTitle' and op!='rename': raise ValueError('column title edit requires rename')
            if target=='pageList' and op not in ('rename','add','delete'): raise ValueError('invalid task list operation')
            if target=='pageTask' and op not in ('replace','add','setCompleted','makeCheckable','delete','undoDelete','move'): raise ValueError('invalid task operation')
            if target=='pageTask' and op in ('delete','undoDelete') and type(e.get('baseCompleted')) is not bool: raise ValueError('delete/undo requires original completion')
            if op=='setCompleted':
                if type(e.get('completed')) is not bool or type(e.get('baseCompleted')) is not bool: raise ValueError('checkbox values must be booleans')
            else:
                if not isinstance(e.get('text'),str) or not e['text'].strip() or len(e['text'])>(120 if target in ('pageList','columnTitle') else 2000): raise ValueError('text exceeds limit or missing')
                if op!='add' and not isinstance(e.get('baseText'),str): raise ValueError('baseText required')
                if op=='add':
                    if e.get('baseText') is not None: raise ValueError('add requires null baseText')
                    try: uuid.UUID(e['listID'] if target=='pageList' else e['rowID'])
                    except (ValueError,TypeError,AttributeError): raise ValueError('addition requires UUID')
            if e.get('afterID') is not None and e.get('beforeID') is not None:
                raise ValueError('choose one task insertion anchor')
            for reference in ('parentID','afterID','beforeID'):
                if e.get(reference) is None: continue
                if target!='pageTask' or op!='add' or e[reference]==e['rowID']: raise ValueError('invalid placement for new task')
                try: uuid.UUID(e[reference])
                except (ValueError,TypeError,AttributeError): raise ValueError('invalid '+reference)
            if op=='move':
                placement=e.get('move')
                if not isinstance(placement,dict) or not set(placement)<={'destinationListID','sourceParentID','parentID','beforeID','branchIDs'}:
                    raise ValueError('invalid task move')
                rows=placement.get('branchIDs')
                if not isinstance(rows,list) or not 1<=len(rows)<=100 or not all(isinstance(r,str) for r in rows):
                    raise ValueError('invalid task move branch')
                destination=placement.get('destinationListID')
                anchors=[placement[name] for name in ('sourceParentID','parentID','beforeID') if placement.get(name) is not None]
                try:
                    for value in [e['listID'],destination,*rows,*anchors]:
                        uuid.UUID(value)
                except (ValueError,TypeError,AttributeError):
                    raise ValueError('invalid task move identity')
                same_parent=placement.get('parentID')==placement.get('sourceParentID')
                if ((destination==e['listID'] and same_parent) or e['rowID'] not in rows
                        or len(set(rows))!=len(rows) or set(rows).intersection(anchors)):
                    raise ValueError('invalid task move placement')
            elif e.get('move') is not None:
                raise ValueError('unexpected task move placement')
            if e.get('promotedChildIDs') is not None:
                children=e['promotedChildIDs']
                if (target!='pageTask' or op not in ('delete','undoDelete') or not isinstance(children,list)
                        or not 1<=len(children)<=99 or not all(isinstance(value,str) for value in children)
                        or len(set(children))!=len(children) or e['rowID'] in children):
                    raise ValueError('invalid tasks to preserve when deleting a parent')
                try:
                    for value in children: uuid.UUID(value)
                except ValueError: raise ValueError('invalid child task identity')
            if target.startswith('page'):
                value=e.get('basePageHash')
                if not isinstance(value,str) or len(value)!=64 or any(c not in '0123456789abcdef' for c in value): raise ValueError('basePageHash required')
            continue
        for key in ('columnID','rowID','text'):
            if not isinstance(e.get(key),str) or not e[key].strip(): raise ValueError(f'invalid {key}')
        if e.get('operation') not in ('replace','add') or e.get('section') not in ('current','next'): raise ValueError('invalid edit operation/section')
        if e['operation']=='replace' and not isinstance(e.get('baseText'),str): raise ValueError('replace requires baseText')
        if e['operation']=='add' and e.get('baseText') is not None: raise ValueError('add requires null baseText')
        if type(e.get('baseSnapshotRevision')) is not int or e['baseSnapshotRevision']<1: raise ValueError('invalid base revision')
        publish.timestamp(e.get('createdAt'))
    ordered=sorted(data['edits'],key=lambda e:e['sequence'])
    by_id={e['id']:e for e in ordered}
    reversed_deletes=set()
    for e in ordered:
        if e.get('operation')!='undoDelete': continue
        delete_id=e.get('undoDeleteID')
        original=by_id.get(delete_id) if isinstance(delete_id,str) else None
        fields=('target','listID','rowID','baseText','baseCompleted','basePageHash','promotedChildIDs')
        if (not original or original['operation']!='delete' or original['sequence']>=e['sequence']
            or delete_id in reversed_deletes or any(original.get(k)!=e.get(k) for k in fields)):
            raise ValueError('undo must reference a unique earlier deletion of the same task')
        reversed_deletes.add(delete_id)
    return ordered

def read_acks(root):
    data=read_json(root/'edit-acknowledgements.json',{'schemaVersion':1,'acknowledgements':[]})
    if data.get('schemaVersion')!=1 or not isinstance(data.get('acknowledgements'),list): raise ValueError('invalid acknowledgements')
    ids=set()
    for a in data['acknowledgements']:
        if not isinstance(a,dict) or a.get('status') not in ('applied','conflict') or not isinstance(a.get('editID'),str) or a['editID'] in ids or type(a.get('snapshotRevision')) is not int or a['snapshotRevision']<1: raise ValueError('invalid acknowledgement')
        ids.add(a['editID'])
        publish.timestamp(a.get('acknowledgedAt'))
    return data

def edit_key(e):
    target=e.get('target','legacy')
    field={'setCompleted':'completed','move':'placement'}.get(e.get('operation'),'text')
    if target=='pageList': return (target,e.get('listID'),'title')
    if target=='pageTask': return (target,e.get('listID'),e.get('rowID'),field)
    if target=='columnTitle': return (target,e.get('columnID'),'title')
    return (target,e.get('columnID'),e.get('rowID'),field)

def list_pending(root=ROOT):
    root=pathlib.Path(root)
    with publish.publication_lock(root):
        edits=read_outbox(root); acks=read_acks(root)['acknowledgements']; done={a['editID'] for a in acks}
        snapshot=read_json(root/'status.json',None)
        revision=snapshot['revision'] if snapshot else 0
        by_id={e['id']:e for e in edits}
        applied={}
        for ack in acks:
            edit=by_id.get(ack['editID'])
            if edit and ack['status']=='applied' and ack['snapshotRevision']<=revision:
                key=edit_key(edit)
                applied.setdefault(key,[]).append((edit['sequence'],ack['snapshotRevision']))
        dismissals=read_json(root/'dismissed-notices.json',{'schemaVersion':1,'editIDs':[]})
        dismissed=set(dismissals['editIDs']) if dismissals.get('schemaVersion')==1 and isinstance(dismissals.get('editIDs'),list) else set()
        conflicts=[]
        for ack in acks:
            if ack['status']!='conflict' or ack['editID'] in dismissed: continue
            edit=by_id.get(ack['editID'])
            # Hide only a proven, later same-row resolution already published.
            # The immutable edit and acknowledgement history stays intact.
            resolved=edit and any(sequence>edit['sequence'] and ack_revision>=ack['snapshotRevision']
                                  for sequence,ack_revision in applied.get(edit_key(edit),[]))
            if not resolved: conflicts.append(ack)
        return {'snapshotRevision':revision,'edits':[e for e in edits if e['id'] not in done], 'conflicts':conflicts}

def items_for(column):
    if 'items' not in column:
        column['items']=[{'id':f"{column['id']}-{section}-{index}",'section':section,'text':text} for section in ('current','next') for index,text in enumerate(column[section])]
    return column['items']

def apply(edit_ids,expected,root=ROOT):
    root=pathlib.Path(root)
    if not edit_ids or len(set(edit_ids))!=len(edit_ids): raise ValueError('explicit unique edit IDs required')
    with publish.publication_lock(root):
        snapshot=read_json(root/'status.json',None)
        if snapshot is None: raise ValueError('snapshot missing')
        if snapshot['revision']!=expected: raise ValueError(f"revision conflict: expected {expected}, found {snapshot['revision']}")
        publish.validate(snapshot)
        edits=read_outbox(root); ack_data=read_acks(root); prior={a['editID']:a for a in ack_data['acknowledgements']}
        chosen=set(edit_ids); by_id={e['id']:e for e in edits}
        if chosen-set(by_id): raise ValueError('unknown edit ID')
        selected=[e for e in edits if e['id'] in chosen and e['id'] not in prior]
        if any(e.get('target') in ('pageTask','pageList') for e in selected): raise ValueError('Page edits require page_sync.py verified canonical commit')
        if any(e.get('target')=='columnTitle' for e in selected):
            if not all(e.get('target')=='columnTitle' for e in selected): raise ValueError('apply column titles separately from legacy row edits')
            candidate=copy.deepcopy(snapshot); results=[]; failed=set(); recovered=set()
            for column_id in {e['columnID'] for e in selected}:
                column=next((c for c in candidate['columns'] if c['id']==column_id),None)
                if not column: continue
                chain=[]
                for e in [x for x in selected if x['columnID']==column_id]:
                    if e['baseSnapshotRevision']>expected or (chain and e['baseText']!=chain[-1]['text']): break
                    chain.append(e)
                matches=[i for i,e in enumerate(chain) if e['text']==column['title']]
                if matches: recovered.update(e['id'] for e in chain[:max(matches)+1])
            for e in selected:
                if any(p['sequence']<e['sequence'] and edit_key(p)==edit_key(e) and p['id'] not in prior and p['id'] not in chosen for p in edits): raise ValueError('include all pending predecessors')
                column=next((c for c in candidate['columns'] if c['id']==e['columnID']),None)
                status='conflict'; note='Column title changed or target missing.'
                if e['id'] in recovered:
                    status='applied'; note='Recovered already-published title acknowledgement.'
                elif e['columnID'] not in failed and e['baseSnapshotRevision']<=expected and column and column['title'] in (e['baseText'],e['text']):
                    column['title']=e['text']; status='applied'; note='Applied column title.'
                else: failed.add(e['columnID'])
                results.append({'editID':e['id'],'status':status,'note':note})
            if candidate!=snapshot: snapshot=publish.publish_locked(candidate,expected,root)
            for r in results: r.update(snapshotRevision=snapshot['revision'],acknowledgedAt=publish.stamp())
            ack_data['acknowledgements'].extend(results)
            if results: publish.atomic_json(root/'edit-acknowledgements.json',ack_data)
            return {'snapshotRevision':snapshot['revision'],'acknowledgements':results}
        for e in selected:
            if any(p['sequence']<e['sequence'] and edit_key(p)==edit_key(e) and p['id'] not in prior and p['id'] not in chosen for p in edits):
                raise ValueError('include all pending predecessors for each row')
        candidate=copy.deepcopy(snapshot); columns={c['id']:c for c in candidate['columns']}; results=[]
        # Recover a published-but-unacknowledged chain by its last matching row
        # state. Only a contiguous, valid replace chain can be recognized.
        recovered=set(); groups={}
        for e in selected: groups.setdefault((e['columnID'],e['rowID']),[]).append(e)
        for (column_id,row_id),chain in groups.items():
            column=columns.get(column_id)
            if not column: continue
            row=next((i for i in items_for(column) if i['id']==row_id),None)
            if not row: continue
            valid=[]
            for e in chain:
                if e['section']!=row['section'] or e['baseSnapshotRevision']>expected: break
                if e['operation']=='add' and e['columnID']!='tasks': break
                if valid and (e['operation']!='replace' or e['baseText']!=valid[-1]['text']): break
                valid.append(e)
            matches=[n for n,e in enumerate(valid) if e['text']==row['text']]
            if matches: recovered.update(e['id'] for e in valid[:max(matches)+1])
        failed_rows=set()
        for e in selected:
            key=(e['columnID'],e['rowID']); column=columns.get(e['columnID']); status='conflict'; note='Row or column missing.'
            if key in failed_rows: note='Earlier edit on this row conflicted.'
            elif e['baseSnapshotRevision']>expected: note='Edit refers to a future snapshot.'
            elif column:
                items=items_for(column); row=next((i for i in items if i['id']==e['rowID']),None)
                if e['id'] in recovered: status='applied'; note='Already present in snapshot; recovered acknowledgement.'
                elif e['operation']=='add':
                    if e['columnID']!='tasks': note='Rows can only be added to Tasks.'
                    elif row: note='Row ID already exists with different content.'
                    elif len(items)>=100: note='Column already has 100 rows.'
                    else:
                        items.append({'id':e['rowID'],'section':e['section'],'text':e['text']}); status='applied'; note='Added local task.'
                elif row and row['section']==e['section']:
                    if row['text']!=e['baseText']: note='Snapshot text changed since this edit.'
                    else: row['text']=e['text']; status='applied'; note='Applied local text edit.'
            if status=='conflict': failed_rows.add(key)
            results.append({'editID':e['id'],'status':status,'note':note})
        for c in candidate['columns']:
            if 'items' in c:
                for section in ('current','next'): c[section]=[i['text'] for i in c['items'] if i['section']==section]
        # Publish while holding the SAME lock used for ordinary publications.
        # Never touch the outbox: a concurrently appended edit remains pending.
        if candidate!=snapshot:
            snapshot=publish.publish_locked(candidate,expected,root)
        revision=snapshot['revision']
        for result in results:
            result.update(snapshotRevision=revision,acknowledgedAt=publish.stamp())
            ack_data['acknowledgements'].append(result)
        if results: publish.atomic_json(root/'edit-acknowledgements.json',ack_data)
        return {'snapshotRevision':revision,'acknowledgements':[a for a in ack_data['acknowledgements'] if a['editID'] in chosen]}

if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root',type=pathlib.Path,default=ROOT)
    commands=parser.add_subparsers(dest='command',required=True)
    commands.add_parser('list-pending')
    action=commands.add_parser('apply'); action.add_argument('--edit-id',action='append',required=True); action.add_argument('--expected-revision',type=int,required=True)
    args=parser.parse_args()
    try: result=list_pending(args.root) if args.command=='list-pending' else apply(args.edit_id,args.expected_revision,args.root)
    except (ValueError,OSError) as exc: parser.exit(1,f'{exc}\n')
    print(json.dumps(result,ensure_ascii=False,indent=2))
