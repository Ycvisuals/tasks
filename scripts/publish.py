#!/usr/bin/env python3
"""Publish user-facing snapshots atomically with optimistic revision checks."""
import argparse, contextlib, datetime as dt, fcntl, json, os, pathlib, tempfile
from urllib.parse import urlsplit
ROOT = pathlib.Path(__file__).resolve().parents[1]
STATUSES = {'active','waiting','blocked','done','unknown'}
def stamp(): return dt.datetime.now(dt.timezone.utc).isoformat(timespec='seconds').replace('+00:00','Z')
def timestamp(value):
    if not isinstance(value,str): raise ValueError('timestamp must be a string')
    result = dt.datetime.fromisoformat(value.replace('Z','+00:00'))
    if result.tzinfo is None: raise ValueError('timestamps must include timezone')
    if result > dt.datetime.now(dt.timezone.utc)+dt.timedelta(minutes=5): raise ValueError('future timestamp')
    return result

def safe_url(value):
    if not isinstance(value,str) or any(ch.isspace() or ord(ch)<32 or ord(ch)==127 for ch in value) or '\\' in value:
        raise ValueError('unsafe URL')
    try:
        parts=urlsplit(value)
        if parts.scheme not in ('http','https') or not parts.hostname or parts.username is not None or parts.password is not None:
            raise ValueError('unsafe URL')
        parts.port
    except (ValueError,TypeError) as exc: raise ValueError('unsafe URL') from exc
    return value

def validate(data):
    if data.get('schemaVersion') != 1: raise ValueError('schemaVersion must be 1')
    if type(data.get('revision')) is not int or data['revision'] < 1: raise ValueError('invalid revision')
    for name in ('updatedAt','checkedAt'): timestamp(data.get(name))
    if data.get('syncMode') not in {'manual','scheduled','live'}: raise ValueError('invalid syncMode')
    if not isinstance(data.get('syncNote'),str) or not data['syncNote'].strip(): raise ValueError('syncNote required')
    columns=data.get('columns',[])
    if not isinstance(columns,list) or not 1<=len(columns)<=12: raise ValueError('1–12 columns required')
    ids=set()
    for c in columns:
        if not isinstance(c,dict): raise ValueError('invalid column')
        for k in ('id','title','symbol','summary','sourceLabel'):
            if not isinstance(c.get(k),str) or not c[k].strip(): raise ValueError(f'{k} required')
        if c['id'] in ids: raise ValueError('duplicate column id')
        ids.add(c['id'])
        if c.get('status') not in STATUSES: raise ValueError('invalid status')
        for k in ('current','next'):
            if not isinstance(c.get(k),list) or not all(isinstance(s,str) and s.strip() for s in c[k]): raise ValueError('invalid bullets')
        if len(c['current'])+len(c['next'])>100: raise ValueError('maximum 100 rows per column')
        timestamp(c.get('verifiedAt'))
        if c.get('sourceURL') is not None: safe_url(c['sourceURL'])
        if 'items' in c:
            items=c['items']; row_ids=set()
            if not isinstance(items,list) or len(items)>100: raise ValueError('invalid items')
            for item in items:
                if not isinstance(item,dict) or not isinstance(item.get('id'),str) or not item['id'].strip() or item['id'] in row_ids: raise ValueError('invalid/duplicate item id')
                row_ids.add(item['id'])
                if item.get('section') not in ('current','next') or not isinstance(item.get('text'),str) or not item['text'].strip(): raise ValueError('invalid item')
                if item.get('url') is not None: safe_url(item['url'])
            for section in ('current','next'):
                if c[section]!=[i['text'] for i in items if i['section']==section]: raise ValueError('items and legacy arrays must agree')
        if 'stages' in c:
            stages=c['stages']; stage_ids=set()
            if not isinstance(stages,list) or len(stages)>100: raise ValueError('invalid stages')
            for stage in stages:
                if not isinstance(stage,dict) or not isinstance(stage.get('id'),str) or not stage['id'].strip() or stage['id'] in stage_ids: raise ValueError('invalid/duplicate stage id')
                stage_ids.add(stage['id'])
                if not isinstance(stage.get('title'),str) or not stage['title'].strip() or type(stage.get('complete')) is not bool: raise ValueError('invalid stage')
    if 'taskLists' in data:
        lists=data['taskLists']; list_ids=set(); row_ids=set()
        if not isinstance(lists,list) or not 1<=len(lists)<=12: raise ValueError('invalid task lists')
        for task_list in lists:
            if not isinstance(task_list,dict) or not isinstance(task_list.get('id'),str) or not task_list['id'] or task_list['id'] in list_ids: raise ValueError('invalid task list ID')
            list_ids.add(task_list['id'])
            if not isinstance(task_list.get('title'),str) or not task_list['title'].strip() or len(task_list['title'])>120: raise ValueError('task list title required')
            rows=task_list.get('items'); seen=set()
            if not isinstance(rows,list) or len(rows)>100: raise ValueError('invalid task list items')
            for row in rows:
                if not isinstance(row,dict) or not isinstance(row.get('id'),str) or not row['id'] or row['id'] in row_ids: raise ValueError('invalid task row ID')
                if not isinstance(row.get('text'),str) or not row['text'].strip() or len(row['text'])>2000 or type(row.get('completed')) is not bool: raise ValueError('invalid task row')
                if 'checkable' in row and type(row['checkable']) is not bool: raise ValueError('invalid checkable flag')
                if row.get('parentID') is not None and row['parentID'] not in seen: raise ValueError('parent must precede child in same list')
                if row.get('url') is not None: safe_url(row['url'])
                row_ids.add(row['id']); seen.add(row['id'])
        source=data.get('taskPage')
        if not isinstance(source,dict) or any(not isinstance(source.get(k),str) or not source[k] for k in ('pageID','blockID','hash')): raise ValueError('taskPage source required')
        if len(source['hash'])!=64 or any(c not in '0123456789abcdef' for c in source['hash']): raise ValueError('invalid Page hash')
        timestamp(source.get('checkedAt'))
    return data

@contextlib.contextmanager
def publication_lock(root):
    with (pathlib.Path(root)/'.publish.lock').open('a') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        yield

def atomic_json(dest,data):
    dest=pathlib.Path(dest)
    fd,path=tempfile.mkstemp(dir=dest.parent,prefix='.'+dest.stem+'-',suffix='.json')
    try:
        with os.fdopen(fd,'w') as f:
            json.dump(data,f,ensure_ascii=False,indent=2); f.write('\n'); f.flush(); os.fsync(f.fileno())
        os.replace(path,dest)
        directory=os.open(dest.parent,os.O_RDONLY)
        try: os.fsync(directory)
        finally: os.close(directory)
    finally:
        if os.path.exists(path): os.unlink(path)

def publish_locked(payload, expected, root=ROOT):
    """Caller MUST hold publication_lock through any dependent acknowledgement."""
    root=pathlib.Path(root); dest=root/'status.json'
    previous=json.loads(dest.read_text()) if dest.exists() else None
    revision=previous['revision'] if previous else 0
    if revision != expected: raise ValueError(f'revision conflict: expected {expected}, found {revision}')
    data=dict(payload); data['revision']=revision+1
    data['updatedAt']=stamp(); data['checkedAt']=stamp()
    validate(data)
    if previous:
        prior={c['id']:c for c in previous['columns']}
        for c in data['columns']:
            if c['id'] in prior and timestamp(c['verifiedAt']) < timestamp(prior[c['id']]['verifiedAt']): raise ValueError('older evidence rejected')
    atomic_json(dest,data)
    return data

def publish(payload,expected,root=ROOT):
    with publication_lock(root): return publish_locked(payload,expected,root)

if __name__=='__main__':
    parser=argparse.ArgumentParser(); parser.add_argument('--input',required=True,type=pathlib.Path); parser.add_argument('--expected-revision',required=True,type=int)
    args=parser.parse_args()
    result=publish(json.loads(args.input.read_text()),args.expected_revision)
    print(json.dumps({'published':True,'revision':result['revision'],'path':str(ROOT/'status.json')},ensure_ascii=False))
