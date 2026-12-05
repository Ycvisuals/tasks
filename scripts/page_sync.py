#!/usr/bin/env python3
"""Credential-free, guarded Tasks Page import/merge/recovery coordinator.

Only emits connector operations; NEVER calls a network service. See PAGE_SYNC.md.
"""
import argparse, copy, hashlib, html, json, os, pathlib, re, uuid
from html.parser import HTMLParser
import publish
import edits
PAGE_ID=os.environ.get('DOT_PROGRESS_PAGE_ID', 'page_demo')
BLOCK_ID=os.environ.get('DOT_PROGRESS_BLOCK_ID', '00000000-0000-4000-8000-000000000001')
STATE='page-sync-state.json'
JOURNAL='page-sync-transaction.json'

def digest(text): return hashlib.sha256(text.encode()).hexdigest()
def identifier(seed): return str(uuid.uuid5(uuid.NAMESPACE_URL,PAGE_ID+'/'+BLOCK_ID+'/'+seed))
def load(path): return json.loads(pathlib.Path(path).read_text())
def text_value(value,limit=2000):
    if not isinstance(value,str) or not value.strip() or len(value)>limit or '\n' in value or '\r' in value or any(ord(c)<32 for c in value): raise ValueError('nonempty single-line text required')
    return value

def escape(value): return html.escape(text_value(value),quote=False).replace('|','&#124;')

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
def editable_span(raw,start,end):
    value=raw[start:end]
    # Retain wrappers/links when the label has a single text run. Complex rich
    # text remains readable/checkable but requires editing on the Page itself.
    matches=[m for m in re.finditer(r'[^<>]+|<[^>]*>',value) if not m.group().startswith('<') and html.unescape(m.group()).strip()]
    if len(matches)!=1: return None
    m=matches[0]; return [start+m.start(),start+m.end()]

def cells(line,offset):
    if not line.startswith('|') or not line.rstrip('\n').endswith('|'): raise ValueError('unsupported table row')
    bars=[m.start() for m in re.finditer(r'(?<!\\)\|',line)]
    result=[]
    for a,b in zip(bars,bars[1:]):
        chunk=line[a+1:b]; left=len(chunk)-len(chunk.lstrip()); right=len(chunk.rstrip())
        result.append({'start':offset+a+1+left,'end':offset+a+1+right,'raw':chunk[left:right]})
    return result

def parse_table(markdown,previous=None,trust_positions=False):
    lines=markdown.splitlines(keepends=True)
    if len(lines)!=3: raise ValueError('only the observed single-body-row table is supported; preserve unsupported content')
    headers=cells(lines[0],0); body=cells(lines[2],len(lines[0])+len(lines[1]))
    separators=cells(lines[1],len(lines[0]))
    if len(headers)!=4 or len(body)!=4 or len(separators)!=4 or not all(re.fullmatch(':?-+:?',c['raw'].replace(' ','')) for c in separators): raise ValueError('expected exactly four task-list cells')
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
            p=paragraphs[0]; label=plain(markdown[p['innerStart']:p['innerEnd']]); text_value(label)
            checked=node['attrs'].get('data-checked'); checkable=checked is not None
            if checked not in (None,'true','false'): raise ValueError('invalid checkbox')
            ancestor=node['parent']
            while ancestor is not None and ancestor['tag']!='li': ancestor=ancestor['parent']
            parent_index=node_indices.get(id(ancestor)) if ancestor is not None else None
            row={'text':label,'completed':checked=='true','checkable':checkable,'parentIndex':parent_index,'labelSpan':editable_span(markdown,p['innerStart'],p['innerEnd']),'startTagSpan':[node['start'],node['innerStart']]}
            links=[n['attrs'].get('href') for n in frag.nodes if n['tag']=='a' and p['innerStart']<=n['start']<p['innerEnd']]
            if len(links)==1:
                try: row['url']=publish.safe_url(links[0])
                except ValueError: pass
            former=(prior or {}).get('items',[])
            if prior and (trust_positions or prior.get('cellRaw')==cell['raw']) and row_index<len(former): row_id=former[row_index]['id']
            else:
                matches=[r for r in former if r['text']==label and r.get('checkable',True)==checkable]
                occurrences=sum(1 for n in nodes if any(q['tag']=='p' and q['parent'] is n and plain(markdown[q['innerStart']:q['innerEnd']])==label for q in frag.nodes))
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

def plan(source,previous,selected):
    raw=source['markdown']; model=parse_table(raw,previous); results=[]; failed=set()
    for e in selected:
        target=key(e); status='conflict'; note='Target no longer maps unambiguously.'
        column=next((c for c in model['lists'] if c['id']==e['listID']),None)
        row=next((r for r in column['items'] if r['id']==e.get('rowID')),None) if column else None
        replacement=None; span=None; new_row=None
        if target in failed: note='An earlier edit to this target conflicted.'
        elif column:
            op=e['operation']
            if e['target']=='pageList':
                if column['title']==e['text']: status='applied'; note='List title already matches.'
                elif column['title']!=e['baseText']: note='List title changed on the Page.'
                elif column['titleSpan'] is None: note='Rich title requires editing on the Page.'
                else: replacement=escape(e['text']); span=column['titleSpan']
            elif op=='add':
                if row: note='Row ID already exists; reconcile the original transaction.'
                elif e.get('parentID'): note='Nested additions require editing on the Page.'
                elif len(column['items'])>=100: note='List already contains 100 rows.'
                else:
                    span=[column['cellSpan'][1]]*2
                    replacement='<ul data-spread="true"><li data-checked="false"><p>'+escape(e['text'])+'</p></li></ul>'
                    new_row=e['rowID']
            elif row and op=='replace':
                if row['text']==e['text']: status='applied'; note='Text already matches.'
                elif row['text']!=e['baseText']: note='Text changed on the Page.'
                elif row['labelSpan'] is None: note='Rich text requires editing on the Page.'
                else: span=row['labelSpan']; replacement=escape(e['text'])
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
            model=parse_table(raw,model,trust_positions=True)
            if new_row: model['lists'][index]['items'][-1]['id']=new_row
            status='applied'; note='Merged against current canonical Page.'
        if status=='conflict': failed.add(target)
        results.append({'editID':e['id'],'status':status,'note':note})
    return {'source':source,'intendedMarkdown':raw,'intendedHash':digest(raw),'model':model,'results':results}

def prepare(page_read,edit_ids,expected,root=publish.ROOT):
    root=pathlib.Path(root); source=source_read(page_read)
    with publish.publication_lock(root):
        old=edits.read_json(root/JOURNAL,None)
        if old and old.get('phase')!='finalized': raise ValueError('unfinished transaction exists: verify/finalize or explicitly abandon a confirmed uncommitted transaction')
        snapshot=load(root/'status.json')
        if snapshot['revision']!=expected: raise ValueError('snapshot revision conflict')
        outbox=edits.read_outbox(root); by_id={e['id']:e for e in outbox}; ack=edits.read_acks(root); done={a['editID'] for a in ack['acknowledgements']}
        if len(set(edit_ids))!=len(edit_ids) or set(edit_ids)-set(by_id): raise ValueError('unknown/duplicate edit ID')
        selected=[e for e in outbox if e['id'] in edit_ids and e['id'] not in done]
        for e in selected:
            if e.get('target') not in ('pageTask','pageList'): raise ValueError('non-Page edit: use edits.py apply')
            if e['baseSnapshotRevision']>expected: raise ValueError('edit refers to future snapshot')
            if e['operation']!='setCompleted': text_value(e['text'],120 if e['target']=='pageList' else 2000)
            if any(p['sequence']<e['sequence'] and key(p)==key(e) and p['id'] not in done and p['id'] not in edit_ids for p in outbox): raise ValueError('include all pending target predecessors')
        previous=edits.read_json(root/STATE,None)
        if previous and (previous.get('pageID')!=PAGE_ID or previous.get('blockID')!=BLOCK_ID): raise ValueError('wrong mapping manifest')
        proposal=plan(source,(previous or {}).get('model'),selected)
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
                ack['acknowledgements'].append({**result,'snapshotRevision':revision,'acknowledgedAt':publish.stamp(),'pageHash':tx['verifiedSource']['hash']})
        if tx['results']: publish.atomic_json(root/'edit-acknowledgements.json',ack)
        tx.update(phase='finalized',snapshotRevision=revision)
        publish.atomic_json(root/JOURNAL,tx)
        return {'status':'finalized','snapshotRevision':revision,'acknowledgements':[a for a in ack['acknowledgements'] if a['editID'] in {e['id'] for e in tx['edits']}]}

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
    for name in ('prepare','import','verify-commit','abandon'):
        p=sub.add_parser(name); p.add_argument('--page-read',type=pathlib.Path,required=True)
        if name in ('prepare','import'): p.add_argument('--expected-revision',type=int,required=True)
        if name=='prepare': p.add_argument('--edit-id',action='append',required=True)
        if name=='abandon':
            p.add_argument('--write-receipt',type=pathlib.Path,required=True); p.add_argument('--transaction-id',required=True)
    p=sub.add_parser('finalize'); p.add_argument('--expected-revision',type=int,required=True)
    sub.add_parser('status')
    args=parser.parse_args()
    try:
        if args.command in ('prepare','import'): result=prepare(load(args.page_read),args.edit_id if args.command=='prepare' else [],args.expected_revision,args.root)
        elif args.command=='verify-commit': result=verify_commit(load(args.page_read),args.root)
        elif args.command=='finalize': result=finalize(args.expected_revision,args.root)
        elif args.command=='abandon': result=abandon(load(args.page_read),load(args.write_receipt),args.transaction_id,args.root)
        else: result=edits.read_json(args.root/JOURNAL,{'status':'none'})
    except (ValueError,OSError,KeyError,TypeError) as exc: parser.exit(1,str(exc)+'\n')
    print(json.dumps(result,ensure_ascii=False,indent=2))
