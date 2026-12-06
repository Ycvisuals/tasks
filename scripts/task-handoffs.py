#!/usr/bin/env python3
"""Private, bounded widget-to-Dot queue. No network or account credentials."""
import argparse
import json
import os
from pathlib import Path
import re
import stat
import uuid

import publish

FILE = re.compile(r'^[0-9a-f-]{36}\.json$')
RECEIPT = re.compile(r'^Sentinel_[A-Za-z0-9_-]{10,100}$')

def uuid_ok(value):
    if not isinstance(value,str): return False
    try:
        return str(uuid.UUID(value))==value.lower()
    except ValueError:
        return False

def safe_directory(directory):
    try: st=directory.lstat()
    except FileNotFoundError: return False
    if not stat.S_ISDIR(st.st_mode) or st.st_uid!=os.getuid() or stat.S_IMODE(st.st_mode)&0o077:
        raise ValueError('Unexpected handoff queue ownership or permissions.')
    return True

def read_file(path):
    fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
    with os.fdopen(fd,'r',encoding='utf-8') as f:
        st=os.fstat(f.fileno())
        if not stat.S_ISREG(st.st_mode) or st.st_uid!=os.getuid() or st.st_size>16384 or stat.S_IMODE(st.st_mode)&0o077:
            raise ValueError('Unexpected handoff file.')
        return json.loads(f.read(16385))

def validate(request,expected):
    if set(request)!={'schemaVersion','id','listID','taskID','text','revision','createdAt'} or request['schemaVersion']!=1: raise ValueError('Invalid request schema.')
    if not all(uuid_ok(request[key]) for key in ('id','listID','taskID')) or request['id'].lower()!=expected:
        raise ValueError('Invalid request ID.')
    text=request['text']
    if not isinstance(text,str) or not text.strip() or len(text)>2000 or len(text.encode())>8000 or any((ord(c)<32 and c!='\n') or ord(c)==127 for c in text):
        raise ValueError('Invalid selected task text.')
    if type(request['revision']) is not int or request['revision']<1: raise ValueError('Invalid task revision.')
    publish.timestamp(request['createdAt'])
    return request

def validate_current(root,request):
    # Read only the identity and title selected in the widget, not its notes,
    # links, other tasks, or descendants. If it changed, do not act on it.
    snapshot=json.loads((root/'status.json').read_text())
    if snapshot['revision']<request['revision']: raise ValueError('Waiting for widget revision.')
    wanted=None
    for section in snapshot.get('taskLists',[]):
        if section['id']==request['listID']:
            wanted=next((r for r in section['items'] if r['id']==request['taskID']),None)
            break
    if not wanted or wanted.get('completed') or wanted.get('checkable') is False or wanted.get('text','').strip()!=request['text']:
        raise ValueError('Selected task changed or is awaiting sync.')

def write_private(path,data):
    # The directory itself is user-only, and the receipt is readable only by this account.
    fd=os.open(path,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600)
    with os.fdopen(fd,'w',encoding='utf-8') as f:
        json.dump(data,f,ensure_ascii=False)
        f.flush()
        os.fsync(f.fileno())

def work(root,action,request_id=None,message_id=None):
    directory=root/'dot-handoffs'
    if not safe_directory(directory):
        return None if action=='next' else {'status':'missing'}
    with publish.publication_lock(root):
        if action=='next':
            ready=[]
            for path in list(directory.iterdir())[:1200]:
                if not FILE.fullmatch(path.name): continue
                token=path.stem
                if (directory/(token+'.claim')).exists() or (directory/(token+'.done')).exists(): continue
                try:
                    row=validate(read_file(path),token)
                    validate_current(root,row)
                    ready.append(row)
                except (ValueError,KeyError,TypeError,OSError):
                    continue
            if not ready: return None
            return min(ready,key=lambda row:(row['createdAt'],row['id']))
        if not uuid_ok(request_id): raise ValueError('Invalid request ID.')
        token=request_id.lower()
        row=validate(read_file(directory/(token+'.json')),token)
        claim=directory/(token+'.claim')
        done=directory/(token+'.done')
        if action=='claim':
            if claim.exists() or done.exists(): return {'status':'already_claimed'}
            try:
                validate_current(root,row)
            except ValueError:
                return {'status':'not_current'}
            write_private(claim,{'id':token,'at':publish.stamp()})
            return {'status':'claimed','request':row}
        if action=='finish':
            if not claim.exists() or done.exists() or not isinstance(message_id,str) or not RECEIPT.fullmatch(message_id):
                raise ValueError('Verified private-chat receipt is required.')
            write_private(done,{'id':token,'messageID':message_id,'at':publish.stamp()})
            (directory/(token+'.json')).unlink()
            return {'status':'completed'}
        raise ValueError('unsupported action')

if __name__=='__main__':
    parser=argparse.ArgumentParser()
    parser.add_argument('--root',type=Path,default=publish.ROOT)
    parser.add_argument('action',choices=['next','claim','finish'])
    parser.add_argument('--id')
    parser.add_argument('--message-id')
    options=parser.parse_args()
    print(json.dumps(work(options.root,options.action,options.id,options.message_id),ensure_ascii=False))
