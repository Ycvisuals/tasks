"""Update two public market quotes; never touches Tasks or news."""
from datetime import datetime, timezone
from pathlib import Path
import json
import fcntl
import sys
import math
import subprocess

import publish

BOI='https://www.boi.org.il/currency.xml'
COINBASE='https://api.coinbase.com/v2/prices/BTC-USD/spot'

def fetch(url):
    data=subprocess.check_output(['/usr/bin/curl','--disable','--fail','--silent','--show-error','--location','--max-redirs','4','--proto','=https','--proto-redir','=https','--max-time','10','--max-filesize','200000',url],timeout=12)
    return json.loads(data)

def stamp():
    return datetime.now(timezone.utc).isoformat(timespec='seconds').replace('+00:00','Z')

def quote(rate,low,high,date):
    value=float(rate)
    if not math.isfinite(value) or not low<=value<=high:
        raise ValueError("invalid quote")
    verified=datetime.fromisoformat(date.replace('Z','+00:00'))
    if verified.tzinfo is None or verified>datetime.now(timezone.utc):
        raise ValueError("invalid quote time")
    return {'value':value,'asOf':date}

def main():
    root=Path(__file__).resolve().parents[1]
    with (root/'.market-fetch.lock').open('a') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        refresh(root,'--force' in sys.argv[1:])

def refresh(root,force=False):
    path=root/'market-quotes.json'
    previous=json.loads(path.read_text()) if path.is_file() else {"schemaVersion":1}
    hour=stamp()[:13]
    if not force and previous.get('checkedAt','')[:13]==hour:
        print(json.dumps(previous));return
    pending={}
    for key in ('usdIls','btcUsd'):
        try:
            if key=='usdIls':
                row=next(x for x in fetch(BOI)['exchangeRates'] if x['key']=='USD' and x['unit']==1)
                pending[key]=quote(row['currentExchangeRate'],0.05,100,row['lastUpdate'])
            else:
                row=fetch(COINBASE)['data']
                if row['base']!='BTC' or row['currency']!='USD': raise ValueError("wrong pair")
                pending[key]=quote(row['amount'],0.01,100_000_000,stamp())
        except (OSError,subprocess.SubprocessError,ValueError,KeyError,StopIteration,TypeError):
            print(f'{key}: latest source unavailable, retaining any previous verified quote')
    with publish.publication_lock(root):
        current=json.loads(path.read_text()) if path.is_file() else {"schemaVersion":1}
        result=dict(current)
        if pending: result["checkedAt"]=stamp()
        for key,value in pending.items():
            if value['asOf']>=result.get(key,{}).get('asOf',''): result[key]=value
        if current!=result: publish.atomic_json(path,result)
        print(json.dumps(result))

if __name__=='__main__':
    main()
