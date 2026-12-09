#!/usr/bin/env python3
"""Credential-free, guarded Tasks Page import/merge/recovery coordinator.

Only emits connector operations; NEVER calls a network service. See PAGE_SYNC.md.
"""
import argparse, copy, hashlib, html, json, pathlib, re, uuid
from html.parser import HTMLParser
import publish
import edits
import sync_sources

PAGE_ID='page_00000000000040008000000000000001'
BLOCK_ID='00000000-0000-4000-8000-000000000002'
STATE='page-sync-state.json'
JOURNAL='page-sync-transaction.json'
LINE_BREAK=re.compile(r'<br\s*/?>',re.IGNORECASE)

def digest(text): return hashlib.sha256(text.encode()).hexdigest()
def identifier(seed): return str(uuid.uuid5(uuid.NAMESPACE_URL,PAGE_ID+'/'+BLOCK_ID+'/'+seed))
def load(path): return json.loads(pathlib.Path(path).read_text())
def text_value(value,limit=2000,multiline=False):
    if not isinstance(value,str) or not value.strip() or len(value)>limit or any(ord(c)<32 and not (multiline and c=='\n') for c in value):
        raise ValueError('invalid or empty text')
    return value

def escape(value,multiline=False):
    return html.escape(text_value(value,multiline=multiline),quote=False).replace('|','&#124;').replace('\n','<br>')

def source_read(value):
    if 'structuredContent' in value: value=value['structuredContent']
    content=value.get('content')
    if not isinstance(content,dict) or content.get('page_id')!=PAGE_ID: raise ValueError('wrong/missing Page identity')
    blocks=[b for b in content.get('blocks',[]) if b.get('id')==BLOCK_ID]
    if len(blocks)!=1: raise ValueError('canonical task table block missing or duplicate')
    block=blocks[0]
    if block.get('kind')!='markdown' or not isinstance(block.get('markdown'),str) or block.get('hash')!=digest(block['markdown']): raise ValueError('invalid complete block or hash')
    return {'pageID':PAGE_ID,'blockID':BLOCK_ID,'hash':block['hash'],'markdown':block['markdown']}

class Fragment(HTMLParser):
    def __init__(self,raw,offset):
        super().__init__(convert_charrefs=False); self.raw=raw; self.origin=offset; self.stack=[]; self.nodes=[]
        self.lines=[0]
        for m in re.finditer('\n',raw): self.lines.append(m.end())
        self.feed(raw); self.close()
        if self.stack: raise ValueError('unbalanced HTML')
    def pos(self):
        line,col=self.getpos(); return self.origin+self.lines[line-1]+col
    def handle_starttag(self,tag,attrs):
        node={'tag':tag,'attrs':dict(attrs),'start':self.pos(),'innerStart':self.pos()+len(self.get_starttag_text()),'parent':self.stack[-1] if self.stack else None}
        self.nodes.append(node)
        if tag not in ('br','img','hr','input'): self.stack.append(node)
        else: node.update(innerEnd=node['innerStart'],end=node['innerStart'])
    def handle_startendtag(self,tag,attrs):
        self.handle_starttag(tag,attrs)
        if self.stack and self.stack[-1]['tag']==tag:
            node=self.stack.pop(); node.update(innerEnd=node['innerStart'],end=node['innerStart'])
    def handle_endtag(self,tag):
        if not self.stack or self.stack[-1]['tag']!=tag: raise ValueError('unsupported/mismatched HTML')
        node=self.stack.pop(); end=self.raw.find('>',self.pos()-self.origin)+self.origin+1
        node.update(innerEnd=self.pos(),end=end)

def plain(raw): return html.unescape(re.sub('<[^>]*>','',raw)).strip()
def task_plain(raw): return plain(LINE_BREAK.sub('\n',raw))
def editable_span(raw,start,end,multiline=False):
    value=raw[start:end]
    # Retain wrappers/links when the label has a single text run. Complex rich
    # text remains readable/checkable but requires editing on the Page itself.
    matches=[m for m in re.finditer(r'[^<>]+|<[^>]*>',value) if not m.group().startswith('<') and html.unescape(m.group()).strip()]
    if not matches: return None
    left,right=matches[0].start(),matches[-1].end()
    if len(matches)>1 and (not multiline or '<' in LINE_BREAK.sub('',value[left:right])): return None
    return [start+left,start+right]

def cells(line,offset):
    if not line.startswith('|') or not line.rstrip('\n').endswith('|'): raise ValueError('unsupported table row')
    bars=[m.start() for m in re.finditer(r'(?<!\\)\|',line)]
    result=[]
    for a,b in zip(bars,bars[1:]):
        chunk=line[a+1:b]; left=len(chunk)-len(chunk.lstrip()); right=max(left,len(chunk.rstrip()))
        result.append({'start':offset+a+1+left,'end':offset+a+1+right,'raw':chunk[left:right],
                       'bars':(a,b)})
    return result

def parse_table(markdown,previous=None,trust_positions=False):
    lines=markdown.removesuffix('\n').split('\n')
    if len(lines)!=3: raise ValueError('only the observed single-body-row table is supported; preserve unsupported content')
    headers=cells(lines[0],0); body=cells(lines[2],len(lines[0])+len(lines[1])+2)
    separators=cells(lines[1],len(lines[0])+1)
    if not 1<=len(headers)<=12 or len(body)!=len(headers) or len(separators)!=len(headers):
        raise ValueError('expected matching rows with one to twelve task-list cells')
    if not all(re.fullmatch(':?-+:?',c['raw'].replace(' ','')) for c in separators):
        raise ValueError('unsupported table separator')
    old=(previous or {}).get('lists',[]); lists=[]; used=set()
    for index,(header,cell) in enumerate(zip(headers,body)):
        title=plain(header['raw']); text_value(title,120)
        prior=None
        if trust_positions and index<len(old): prior=old[index]
        else:
            matches=[v for v in old if v['title']==title and v['id'] not in used]
            if len(matches)==1: prior=matches[0]
            elif not matches:
                matches=[v for v in old if v.get('cellRaw')==cell['raw'] and v['id'] not in used]
                if len(matches)==1: prior=matches[0]
        list_id=prior['id'] if prior else identifier('list/'+str(index)+'/'+title+'/'+digest(cell['raw']))
        used.add(list_id)
        frag=Fragment(cell['raw'],cell['start']); rows=[]; nodes=[n for n in frag.nodes if n['tag']=='li']; node_indices={id(n):i for i,n in enumerate(nodes)}
        for row_index,node in enumerate(nodes):
            paragraphs=[p for p in frag.nodes if p['tag']=='p' and p['parent'] is node]
            if len(paragraphs)!=1: raise ValueError('task requires exactly one direct label paragraph')
            p=paragraphs[0]; label=task_plain(markdown[p['innerStart']:p['innerEnd']]); text_value(label,multiline=True)
            checked=node['attrs'].get('data-checked'); checkable=checked is not None
            if checked not in (None,'true','false'): raise ValueError('invalid checkbox')
            ancestor=node['parent']
            while ancestor is not None and ancestor['tag']!='li': ancestor=ancestor['parent']
            parent_index=node_indices.get(id(ancestor)) if ancestor is not None else None
            row={'text':label,'completed':checked=='true','checkable':checkable,'parentIndex':parent_index,'labelSpan':editable_span(markdown,p['innerStart'],p['innerEnd'],multiline=True),'startTagSpan':[node['start'],node['innerStart']]}
            row['deleteSpan']=[node['start'],node['end']]
            children=[n for n in frag.nodes if n['parent'] is node and n['tag'] in ('ul','ol')]
            if not children: row['childInsert']=[node['innerEnd'],True]
            elif len(children)==1 and children[0]['tag']=='ul': row['childInsert']=[children[0]['innerEnd'],False]
            container=node['parent']
            if container and container['tag'] in ('ul','ol'):
                row['siblingInsert']=node['end']
                if len(children)==1 and children[0]['tag']==container['tag']:
                    nested=children[0]
                    gaps=[markdown[node['innerStart']:p['start']],markdown[p['end']:nested['start']],
                          markdown[nested['end']:node['innerEnd']]]
                    if p['end']<=nested['start'] and not any(gap.strip() for gap in gaps):
                        row['promotionSpan']=[nested['innerStart'],nested['innerEnd']]
            if container and container['tag'] in ('ul','ol') and not any(n is not node and n['parent'] is container for n in frag.nodes):
                if not markdown[container['innerStart']:node['start']].strip() and not markdown[node['end']:container['innerEnd']].strip():
                    row['deleteSpan']=[container['start'],container['end']]
            links=[n['attrs'].get('href') for n in frag.nodes if n['tag']=='a' and p['innerStart']<=n['start']<p['innerEnd']]
            if len(links)==1:
                try: row['url']=publish.safe_url(links[0])
                except ValueError: pass
            former=(prior or {}).get('items',[])
            if prior and (trust_positions or prior.get('cellRaw')==cell['raw']) and row_index<len(former): row_id=former[row_index]['id']
            else:
                matches=[r for r in former if r['text']==label and r.get('checkable',True)==checkable]
                occurrences=sum(1 for n in nodes if any(q['tag']=='p' and q['parent'] is n and task_plain(markdown[q['innerStart']:q['innerEnd']])==label for q in frag.nodes))
                row_id=matches[0]['id'] if len(matches)==1 and occurrences==1 else identifier('row/'+list_id+'/'+str(row_index)+'/'+digest(markdown)+'/'+label)
            row['id']=row_id; rows.append(row)
        for row in rows:
            if row['parentIndex'] is not None: row['parentID']=rows[row['parentIndex']]['id']
        lists.append({'id':list_id,'title':title,'titleSpan':editable_span(markdown,header['start'],header['end']),'cellSpan':[cell['start'],cell['end']],'cellRaw':cell['raw'],'items':rows})
    return {'lists':lists}

def public_lists(model):
    return [{ 'id':c['id'],'title':c['title'],'items':[{k:r[k] for k in ('id','text','completed','checkable','parentID','url') if k in r} for r in c['items']]} for c in model['lists']]

def key(edit): return (edit.get('target'),edit.get('listID'),edit.get('rowID') if edit.get('target')=='pageTask' else None)
def patch(raw,span,replacement): return raw[:span[0]]+replacement+raw[span[1]:]

def change_list(raw,model,source_hash,e,column):
    op=e['operation']
    expected=public_lists(model)
    ending='\n' if raw.endswith('\n') else ''
    lines=raw.removesuffix('\n').split('\n')
    if op=='add':
        if column and column['title']==e['text']:
            return raw,model,None
        if column or len(expected)>=12:
            return raw,model,'Task list ID already exists or the table has twelve lists.'
        if any(c['title'].casefold()==e['text'].casefold() for c in expected):
            return raw,model,'A list with that name already exists.'
        expected.append({'id':e['listID'],'title':e['text'],'items':[]})
        new_lines=[line+' '+value+' |' for line,value in zip(lines,[escape(e['text']),'-','<p></p>'])]
    else:
        if column is None:
            return raw,model,'The original list no longer maps unambiguously.'
        if (source_hash!=e['basePageHash'] or column['title']!=e['baseText'] or len(expected)<=1
                or column['items'] or not re.fullmatch(r'(?:<p>\s*(?:<br\s*/?>)?\s*</p>\s*)*',column['cellRaw'],re.I)):
            return raw,model,'The list changed, contains content, or is the last list.'
        index=model['lists'].index(column)
        expected.pop(index)
        new_lines=[]
        for line in lines:
            left,right=cells(line,0)[index]['bars']
            new_lines.append(line[:left+1]+line[right+1:])
    intended='\n'.join(new_lines)+ending
    validated=parse_table(intended,{'lists':expected},trust_positions=True)
    if public_lists(validated)!=expected:
        raise ValueError('task-list change altered existing identities or content')
    return intended,validated,None

def move_references(edit):
    move=edit.get('move',{})
    anchors={move.get(name) for name in ('parentID','beforeID','sourceParentID') if move.get(name)}
    return set(move.get('branchIDs',[])) | anchors

def move_task(raw,model,column,row,edit):
    placement=edit['move']
    destination=next((item for item in model['lists'] if item['id']==placement['destinationListID']),None)
    if (destination is None or row is None or not row['checkable']
            or row['text']!=edit['baseText'] or row.get('parentID')!=placement.get('sourceParentID')):
        return None
    parent_id=placement.get('parentID')
    before_id=placement.get('beforeID')
    if destination is column and parent_id==row.get('parentID'):
        return None
    start=row['startTagSpan'][0]
    end=row.get('siblingInsert',row['deleteSpan'][1])
    branch=[item for item in column['items'] if start<=item['startTagSpan'][0]<end]
    branch_ids={item['id'] for item in branch}
    siblings=[item for item in destination['items'] if item['id'] not in branch_ids]
    if branch_ids!=set(placement['branchIDs']) or len(siblings)+len(branch)>100:
        return None
    if destination is not column and len(siblings)!=len(destination['items']):
        return None
    parent=next((item for item in siblings if item['id']==parent_id),None)
    anchor=next((item for item in siblings if item['id']==before_id),None)
    if parent_id and parent is None:
        return None
    if before_id:
        if anchor is None or anchor.get('parentID')!=parent_id or 'siblingInsert' not in anchor:
            return None
        where=anchor['startTagSpan'][0]
        wrapper=False
    elif parent or destination is column:
        last_sibling=next((item for item in reversed(siblings) if item.get('parentID')==parent_id),None)
        if last_sibling and 'siblingInsert' in last_sibling:
            where=last_sibling['siblingInsert']
            wrapper=False
        elif parent and 'childInsert' in parent:
            where,wrapper=parent['childInsert']
        elif parent is None:
            where=destination['cellSpan'][1]
            wrapper=True
        else:
            return None
    else:
        where=destination['cellSpan'][1]
        wrapper=True

    # Move the existing HTML rather than reconstructing labels, links or nested rows.
    if row['deleteSpan'][0]<where<row['deleteSpan'][1]:
        return None
    fragment=raw[start:end]
    inserted='<ul data-spread="true">'+fragment+'</ul>' if wrapper else fragment
    next_raw=raw
    patches=[(row['deleteSpan'],''),([where,where],inserted)]
    for span,replacement in sorted(patches,key=lambda entry:entry[0],reverse=True):
        next_raw=patch(next_raw,span,replacement)

    expected=public_lists(model)
    source_rows=expected[model['lists'].index(column)]['items']
    destination_rows=expected[model['lists'].index(destination)]['items']
    slot=sum(item['startTagSpan'][0]<where for item in siblings)
    moved=[item for item in source_rows if item['id'] in branch_ids]
    source_rows[:]=[item for item in source_rows if item['id'] not in branch_ids]
    if parent_id:
        moved[0]['parentID']=parent_id
    else:
        moved[0].pop('parentID',None)
    destination_rows[slot:slot]=moved
    try:
        next_model=parse_table(next_raw,{'lists':expected},trust_positions=True)
    except ValueError:
        return None
    if public_lists(next_model)!=expected:
        return None
    return next_raw,next_model

def plan(source,previous,selected,cancelled=(),restore=None):
    raw=source['markdown']; model=parse_table(raw,previous); results=[]; failed=set()
    restoration=restore or {}
    deleted={}
    for e in selected:
        target=key(e); status='conflict'; note='Target no longer maps unambiguously.'
        column=next((c for c in model['lists'] if c['id']==e['listID']),None)
        row=next((r for r in column['items'] if r['id']==e.get('rowID')),None) if column else None
        replacement=None; span=None; new_row=None; expected_parent=e.get('parentID')
        if e['id'] in cancelled:
            status='applied'; note='Deletion cancelled before a Page write.'
        elif target in failed: note='An earlier edit to this target conflicted.'
        elif e['target']=='pageList' and e['operation'] in ('add','delete'):
            raw,model,reason=change_list(raw,model,source['hash'],e,column)
            status='applied' if reason is None else 'conflict'
            note=reason or 'Updated the task lists; other cells were preserved.'
        elif column:
            op=e['operation']
            if e['target']=='pageList':
                if column['title']==e['text']: status='applied'; note='List title already matches.'
                elif column['title']!=e['baseText']: note='List title changed on the Page.'
                elif column['titleSpan'] is None: note='Rich title requires editing on the Page.'
                else: replacement=escape(e['text']); span=column['titleSpan']
            elif op=='move':
                note='The task branch or its destination changed; nothing moved.'
                references=move_references(e)
                if not any(failed_key[2] in references for failed_key in failed):
                    moved=move_task(raw,model,column,row,e)
                    if moved is not None:
                        raw,model=moved
                        status='applied'; note='Moved the task branch.'
            elif op=='add':
                if row: note='Row ID already exists; reconcile the original transaction.'
                elif len(column['items'])>=100: note='List already contains 100 rows.'
                else:
                    parent_id=e.get('parentID'); after_id=e.get('afterID'); before_id=e.get('beforeID')
                    parent=next((r for r in column['items'] if r['id']==parent_id),None) if parent_id else None
                    anchor_id=after_id or before_id
                    anchor=next((r for r in column['items'] if r['id']==anchor_id),None) if anchor_id else None
                    if anchor_id and not (anchor and anchor.get('parentID')==parent_id and 'siblingInsert' in anchor):
                        note='The insertion anchor moved or is unavailable; task kept locally.'
                    elif not anchor_id and parent_id and not (parent and parent.get('childInsert')):
                        note='Parent task missing or its sublist cannot be extended safely.'
                    else:
                        if anchor: where,needs_list=(anchor['startTagSpan'][0] if before_id else anchor['siblingInsert']),False
                        elif parent: where,needs_list=parent['childInsert']
                        else: where,needs_list=column['cellSpan'][1],True
                        span=[where,where]
                        item='<li data-checked="false"><p>'+escape(e['text'],multiline=True)+'</p></li>'
                        replacement='<ul data-spread="true">'+item+'</ul>' if needs_list else item
                        new_row=e['rowID']
            elif row and op=='delete':
                if source['hash']!=e['basePageHash']: note='The Page changed; confirm deletion again after sync.'
                elif not row['checkable'] or row['text']!=e['baseText'] or row['completed']!=e['baseCompleted']:
                    note='The original task changed; nothing deleted.'
                else:
                    children=[child['id'] for child in column['items'] if child.get('parentID')==row['id']]
                    requested=e.get('promotedChildIDs') or []
                    if children!=requested or (children and not row.get('promotionSpan')) or any(
                            (e['target'],e['listID'],child) in failed for child in children):
                        note='The subtasks cannot be preserved at their current positions; nothing deleted.'
                    else:
                        if children:
                            span=[row['startTagSpan'][0],row['siblingInsert']]
                            begin,end=row['promotionSpan']
                            replacement=raw[begin:end]
                        else:
                            span=row['deleteSpan']; replacement=''
                        relative=[v-column['cellSpan'][0] for v in span]
                        if 0<=relative[0]<relative[1]<=len(column['cellRaw']):
                            deleted[e['id']]={'cellHash':digest(patch(column['cellRaw'],relative,replacement)),
                                              'offset':relative[0],'fragment':raw[span[0]:span[1]],
                                              'replacementLength':len(replacement),'parentID':row.get('parentID'),'url':row.get('url')}
            elif op=='undoDelete':
                previous_delete=restoration.get(e['id'])
                if not previous_delete: note='The verified fragment for this deletion is unavailable.'
                elif row: note='The original task ID is already present; no duplicate was inserted.'
                elif digest(column['cellRaw'])!=previous_delete['cellHash']:
                    note='This list changed after deletion; the original position cannot be verified.'
                else:
                    offset=previous_delete['offset']
                    length=previous_delete.get('replacementLength',0)
                    if type(offset) is not int or type(length) is not int or not 0<=offset<=offset+length<=len(column['cellRaw']):
                        raise ValueError('invalid restoration offset')
                    where=column['cellSpan'][0]+offset
                    span=[where,where+length]; replacement=previous_delete['fragment']; new_row=e['rowID']
                    expected_parent=previous_delete['parentID']
            elif row and op=='replace':
                if row['text']==e['text']: status='applied'; note='Text already matches.'
                elif row['text']!=e['baseText']: note='Text changed on the Page.'
                elif row['labelSpan'] is None: note='Rich text requires editing on the Page.'
                else: span=row['labelSpan']; replacement=escape(e['text'],multiline=True)
            elif row and op=='makeCheckable':
                if row['checkable'] and row['text']==e['text']:
                    status='applied'; note='Already a task with the requested text.'
                elif row['checkable'] or row['text']!=e['baseText']:
                    note='Source row changed; no conversion applied.'
                elif row['labelSpan'] is None and row['text']!=e['text']:
                    note='Rich label requires direct editing on the Page.'
                else:
                    start,end=row['startTagSpan']; tag=raw[start:end]
                    if not re.fullmatch(r'<li(?:\s[^>]*)?>',tag,re.IGNORECASE) or re.search(r'(?i)\bdata-checked\s*=',tag):
                        raise ValueError('unsupported non-checkbox row')
                    tag=tag[:-1]+' data-checked="false">'
                    if row['text']==e['text']:
                        span=[start,end]; replacement=tag
                    else:
                        labelStart,labelEnd=row['labelSpan']
                        span=[start,labelEnd]; replacement=tag+raw[end:labelStart]+escape(e['text'],multiline=True)
            elif row and op=='setCompleted':
                if not row['checkable']: note='This is a context heading, not a checkbox.'
                elif row['completed']==e['completed']: status='applied'; note='Checkbox already matches.'
                elif row['completed']!=e['baseCompleted']: note='Checkbox changed on the Page.'
                else:
                    span=row['startTagSpan']; tag=raw[span[0]:span[1]]
                    replacement=re.sub(r'(data-checked\s*=\s*[\"\x27])(true|false)([\"\x27])',lambda m:m[1]+str(e['completed']).lower()+m[3],tag)
                    if replacement==tag: raise ValueError('unsupported checkbox attribute formatting')
        if replacement is not None:
            index=model['lists'].index(column); raw=patch(raw,span,replacement)
            if e['operation']=='delete':
                column['items'].remove(row)  # Align remaining IDs with their existing logical rows.
            if new_row:
                slot=sum(r['startTagSpan'][0]<span[0] for r in column['items'])
                column['items'].insert(slot,{'id':new_row})
            model=parse_table(raw,model,trust_positions=True)
            if e['operation']=='delete' and e.get('promotedChildIDs'):
                promoted=[r for r in model['lists'][index]['items'] if r['id'] in e['promotedChildIDs']]
                if [r['id'] for r in promoted]!=e['promotedChildIDs'] or any(r.get('parentID')!=row.get('parentID') for r in promoted):
                    raise ValueError('task deletion changed the identities or parents of preserved tasks')
            if new_row:
                inserted=model['lists'][index]['items'][slot]
                if inserted.get('parentID')!=expected_parent:
                    raise ValueError('task insertion produced unexpected parent')
                if e['operation']=='undoDelete' and not (inserted['checkable'] and inserted['text']==e['baseText']
                    and inserted['completed']==e['baseCompleted'] and inserted.get('url')==previous_delete.get('url')):
                    raise ValueError('restored task does not match the verified deletion')
                if e['operation']=='undoDelete':
                    children=[r['id'] for r in model['lists'][index]['items'] if r.get('parentID')==new_row]
                    if children!=(e.get('promotedChildIDs') or []):
                        raise ValueError('restored subtasks do not match the verified deletion')
            status='applied'; note='Merged against current canonical Page.'
        if status=='conflict': failed.add(target)
        results.append({'editID':e['id'],'status':status,'note':note})
    return {'source':source,'intendedMarkdown':raw,'intendedHash':digest(raw),'model':model,'results':results,'deletedTasks':deleted}

def prepare(page_read,edit_ids,expected,root=publish.ROOT):
    root=pathlib.Path(root); source=source_read(page_read)
    with publish.publication_lock(root):
        old=edits.read_json(root/JOURNAL,None)
        if old and old.get('phase')!='finalized': raise ValueError('unfinished transaction exists: verify/finalize or explicitly abandon a confirmed uncommitted transaction')
        snapshot=load(root/'status.json')
        if snapshot['revision']!=expected: raise ValueError('snapshot revision conflict')
        outbox=edits.read_outbox(root); by_id={e['id']:e for e in outbox}; ack=edits.read_acks(root)
        acknowledgements={a['editID']:a for a in ack['acknowledgements']}
        done=set(acknowledgements)
        if len(set(edit_ids))!=len(edit_ids) or set(edit_ids)-set(by_id): raise ValueError('unknown/duplicate edit ID')
        requested=set(edit_ids); cancelled=set(); restore={}
        for e in outbox:
            if e['operation']!='undoDelete' or e['id'] in done: continue
            deletion=e['undoDeleteID']
            if not ({e['id'],deletion} & requested): continue
            before=acknowledgements.get(deletion)
            if before is None:
                requested.update((e['id'],deletion))
                cancelled.update((e['id'],deletion))
            elif before['status']=='conflict':
                cancelled.add(e['id'])
            else:
                restore[e['id']]=before.get('deletedTask')
        selected=[e for e in outbox if e['id'] in requested and e['id'] not in done]
        for e in selected:
            if e.get('target') not in ('pageTask','pageList'): raise ValueError('non-Page edit: use edits.py apply')
            if e['baseSnapshotRevision']>expected: raise ValueError('edit refers to future snapshot')
            if e['operation']!='setCompleted': text_value(e['text'],120 if e['target']=='pageList' else 2000,multiline=e['target']=='pageTask')
            prerequisite={(e['target'],e['listID'],e[field]) for field in ('parentID','afterID','beforeID') if e.get(field)}
            prerequisite.update((e['target'],e['listID'],child) for child in e.get('promotedChildIDs') or [])
            prerequisite.add(key(e))
            related={value for value in (e.get('rowID'),e.get('parentID'),e.get('afterID'),e.get('beforeID')) if value}
            related.update(e.get('promotedChildIDs') or [])
            places=move_references(e)
            referenced_lists={e['listID'],(e.get('move') or {}).get('destinationListID')}
            for prior in outbox:
                if prior['sequence']>=e['sequence'] or prior['id'] in done or prior['id'] in requested:
                    continue
                if (key(prior) in prerequisite
                        or prior.get('target')=='pageList' and prior['operation']=='add' and prior['listID'] in referenced_lists
                        or e['target']=='pageList' and e['operation']=='delete'
                           and (prior.get('listID')==e['listID'] or (prior.get('move') or {}).get('destinationListID')==e['listID'])
                        or prior.get('target')=='pageTask' and prior['rowID'] in places
                        or prior['operation']=='move' and set(prior['move']['branchIDs']).intersection(related | places)):
                    raise ValueError('include all pending target predecessors')
        previous=edits.read_json(root/STATE,None)
        if previous and (previous.get('pageID')!=PAGE_ID or previous.get('blockID')!=BLOCK_ID): raise ValueError('wrong mapping manifest')
        proposal=plan(source,(previous or {}).get('model'),selected,cancelled,restore)
        if len(proposal['intendedMarkdown'].encode())>250*1024: raise ValueError('replacement exceeds safe connector payload size')
        transaction={**proposal,'schemaVersion':1,'transactionID':str(uuid.uuid4()),'phase':'prepared','baseSnapshotRevision':expected,'baseTaskPage':copy.deepcopy(snapshot.get('taskPage')),'edits':selected,'preparedAt':publish.stamp()}
        publish.atomic_json(root/JOURNAL,transaction)
        operation=None
        if proposal['intendedMarkdown']!=source['markdown']:
            operation={'op':'replace_block_markdown','block_id':BLOCK_ID,'expected_hash':source['hash'],'markdown':proposal['intendedMarkdown']}
        return {'transactionID':transaction['transactionID'],'pageID':PAGE_ID,'operation':operation,'results':proposal['results'],'taskLists':public_lists(proposal['model'])}

def verify_commit(page_read,root=publish.ROOT):
    source=source_read(page_read); root=pathlib.Path(root)
    with publish.publication_lock(root):
        tx=load(root/JOURNAL)
        if tx['phase']=='finalized': return {'status':'finalized','transactionID':tx['transactionID']}
        if source['markdown']==tx['intendedMarkdown']:
            tx.update(phase='verified',verifiedAt=publish.stamp(),verifiedSource=source)
            publish.atomic_json(root/JOURNAL,tx)
            return {'status':'verified','transactionID':tx['transactionID']}
        if source['markdown']==tx['source']['markdown']:
            return {'status':'base_unchanged','transactionID':tx['transactionID'],'note':'Do not acknowledge. Retry the same guarded operation only after its outcome is known.'}
        return {'status':'uncertain','transactionID':tx['transactionID'],'note':'Page differs from both base and intended content. Do not retry or acknowledge; reconcile before continuing.'}

def finalize(expected,root=publish.ROOT):
    root=pathlib.Path(root)
    with publish.publication_lock(root):
        tx=load(root/JOURNAL)
        if tx['phase']=='finalized': return {'status':'finalized','snapshotRevision':tx['snapshotRevision']}
        if tx['phase']!='verified': raise ValueError('canonical Page readback required before publication/acknowledgement')
        snapshot=load(root/'status.json')
        if snapshot['revision']!=expected: raise ValueError('snapshot revision conflict')
        ack=edits.read_acks(root); known={a['editID']:a for a in ack['acknowledgements']}
        for result in tx['results']:
            if result['editID'] in known and known[result['editID']]['status']!=result['status']: raise ValueError('edit acknowledgement changed during transaction')
        candidate=copy.deepcopy(snapshot)
        desired_lists=public_lists(tx['model']); current_page=snapshot.get('taskPage',{})
        same_source=all(current_page.get(k)==v for k,v in {'pageID':PAGE_ID,'blockID':BLOCK_ID,'hash':tx['verifiedSource']['hash']}.items())
        same_content=snapshot.get('taskLists')==desired_lists
        if current_page.get('transactionID')==tx['transactionID'] and not (same_source and same_content): raise ValueError('published transaction content changed; reconcile before finalizing')
        base_page=tx.get('baseTaskPage') or {}
        if current_page.get('transactionID') not in (base_page.get('transactionID'),tx['transactionID']) and not (same_source and same_content): raise ValueError('another Page transaction changed the snapshot')
        # Identical imports are true no-ops: preserve checkedAt and transactionID.
        if not (same_source and same_content):
            candidate['taskLists']=desired_lists
            candidate['taskPage']={'pageID':PAGE_ID,'blockID':BLOCK_ID,'hash':tx['verifiedSource']['hash'],'checkedAt':tx['verifiedAt'],'transactionID':tx['transactionID']}
        if candidate!=snapshot: snapshot=publish.publish_locked(candidate,expected,root)
        revision=snapshot['revision']
        # Publication precedes manifest/ack. Transaction ID in snapshot enables
        # idempotent recovery if any following atomic write fails.
        publish.atomic_json(root/STATE,{'schemaVersion':1,'pageID':PAGE_ID,'blockID':BLOCK_ID,'hash':tx['verifiedSource']['hash'],'model':tx['model']})
        for result in tx['results']:
            if result['editID'] not in known:
                record={**result,'snapshotRevision':revision,'acknowledgedAt':publish.stamp(),'pageHash':tx['verifiedSource']['hash']}
                deleted=tx.get('deletedTasks',{}).get(result['editID'])
                if deleted is not None: record['deletedTask']=deleted
                ack['acknowledgements'].append(record)
        if tx['results']: publish.atomic_json(root/'edit-acknowledgements.json',ack)
        tx.update(phase='finalized',snapshotRevision=revision)
        publish.atomic_json(root/JOURNAL,tx)
        return {'status':'finalized','snapshotRevision':revision,'acknowledgements':[a for a in ack['acknowledgements'] if a['editID'] in {e['id'] for e in tx['edits']}]}

def retire_stale_read(page_read,transaction_id,expected,root=publish.ROOT):
    """Retire only a stale read-only import that could not emit a Page write."""
    root=pathlib.Path(root); current=source_read(page_read)
    with publish.publication_lock(root):
        tx=load(root/JOURNAL); snapshot=load(root/'status.json')
        if tx.get('phase')!='prepared' or tx.get('transactionID')!=transaction_id:
            raise ValueError('transaction identity/state mismatch')
        if snapshot.get('revision')!=expected or tx.get('baseSnapshotRevision')!=expected or snapshot.get('taskPage')!=tx.get('baseTaskPage'):
            raise ValueError('snapshot changed; reconcile before retiring')
        base=tx['source']
        if (tx.get('schemaVersion')!=1 or tx.get('edits')!=[] or tx.get('results')!=[]
            or any(k in tx for k in ('operation','receipt','verifiedSource','verifiedAt'))
            or base.get('pageID')!=PAGE_ID or base.get('blockID')!=BLOCK_ID
            or base['markdown']!=tx['intendedMarkdown']
            or digest(base['markdown'])!=base['hash'] or base['hash']!=tx['intendedHash']):
            raise ValueError('not a proven read-only transaction; never retire an unknown write')
        if current['hash']==base['hash']:
            raise ValueError('canonical source is unchanged; verify and finalize normally')
        history=root/('page-sync-retired-read-'+transaction_id+'.json')
        record={**tx,'readbackHash':current['hash']}
        if history.exists() and load(history)!=record:
            raise ValueError('retired-read history mismatch')
        if not history.exists(): publish.atomic_json(history,record)
        tx.update(phase='finalized',retiredRead=True,snapshotRevision=expected)
        publish.atomic_json(root/JOURNAL,tx)
        return {'status':'retired_stale_read','acknowledged':False,'snapshotRevision':expected}

def abandon(page_read,receipt,transaction_id,root=publish.ROOT):
    """Rebase only after the connector definitively rejected this transaction.

    A base-unchanged read alone is NOT proof that an in-flight write failed.
    The scheduled caller must associate the receipt with this exact transaction.
    """
    root=pathlib.Path(root); source=source_read(page_read)
    receipt=receipt.get('structuredContent',receipt)
    error=receipt.get('error',{})
    if error.get('commit_status')!='not_committed': raise ValueError('definitive not_committed connector receipt required; never abandon unknown outcomes')
    operations=error.get('details',{}).get('operation_results',[])
    if any(o.get('status')!='rejected' for o in operations): raise ValueError('receipt contains an applied or uncertain operation')
    with publish.publication_lock(root):
        tx=load(root/JOURNAL)
        if tx['phase']!='prepared' or tx['transactionID']!=transaction_id: raise ValueError('transaction identity/state mismatch')
        if source['markdown']==tx['intendedMarkdown']: raise ValueError('intended state already present: verify and finalize instead')
        history=root/('page-sync-abandoned-'+tx['transactionID']+'.json')
        if history.exists(): raise ValueError('abandon history already exists')
        publish.atomic_json(history,{**tx,'rejectionReceipt':receipt,'readbackHash':source['hash']})
        tx.update(phase='finalized',abandoned=True,snapshotRevision=tx['baseSnapshotRevision'])
        publish.atomic_json(root/JOURNAL,tx)
        return {'status':'abandoned','acknowledged':False}

if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__); parser.add_argument('--root',type=pathlib.Path,default=publish.ROOT)
    sub=parser.add_subparsers(dest='command',required=True)
    for name in ('prepare','import','verify-commit','abandon','retire-stale-read'):
        p=sub.add_parser(name); p.add_argument('--page-read',type=pathlib.Path,required=True)
        if name in ('prepare','import'): p.add_argument('--expected-revision',type=int,required=True)
        if name=='prepare': p.add_argument('--edit-id',action='append',required=True)
        if name=='retire-stale-read':
            p.add_argument('--transaction-id',required=True); p.add_argument('--expected-revision',type=int,required=True)
        if name=='abandon':
            p.add_argument('--write-receipt',type=pathlib.Path,required=True); p.add_argument('--transaction-id',required=True)
    p=sub.add_parser('finalize'); p.add_argument('--expected-revision',type=int,required=True)
    sub.add_parser('status')
    args=parser.parse_args()
    try:
        if args.command != 'status':
            PAGE_ID, BLOCK_ID = sync_sources.page(sync_sources.load(args.root))
        if args.command in ('prepare','import'): result=prepare(load(args.page_read),args.edit_id if args.command=='prepare' else [],args.expected_revision,args.root)
        elif args.command=='verify-commit': result=verify_commit(load(args.page_read),args.root)
        elif args.command=='finalize': result=finalize(args.expected_revision,args.root)
        elif args.command=='retire-stale-read': result=retire_stale_read(load(args.page_read),args.transaction_id,args.expected_revision,args.root)
        elif args.command=='abandon': result=abandon(load(args.page_read),load(args.write_receipt),args.transaction_id,args.root)
        else: result=edits.read_json(args.root/JOURNAL,{'status':'none'})
    except (ValueError,OSError,KeyError,TypeError) as exc: parser.exit(1,str(exc)+'\n')
    print(json.dumps(result,ensure_ascii=False,indent=2))
