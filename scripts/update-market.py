"""Update public exchange rates and spot quotes."""
from datetime import datetime, timezone
from pathlib import Path
import json
import fcntl
import sys
import math
import re
import subprocess

import publish

BOI='https://www.boi.org.il/currency.xml'
COINBASE='https://api.coinbase.com/v2/prices/{currency}-USD/spot'
REPRESENTATIVE={"USD":"usdIls","EUR":"eurIls","GBP":"gbpIls","CHF":"chfIls"}
SPOT={"BTC":"btcUsd","ETH":"ethUsd"}
SOURCE_ERRORS=(OSError,subprocess.SubprocessError,ValueError,KeyError,TypeError)

def fetch(url):
    data=subprocess.check_output(['/usr/bin/curl','--disable','--fail','--silent','--show-error','--location','--max-redirs','4','--proto','=https','--proto-redir','=https','--max-time','10','--max-filesize','200000',url],timeout=12)
    return json.loads(data)

def stamp():
    return datetime.now(timezone.utc).isoformat(timespec='seconds').replace('+00:00','Z')

def timestamp(value):
    normalized=re.sub(r"\.(\d+)(?=Z$|[+-]\d{2}:\d{2}$)",
                      lambda fraction: "."+fraction[1][:6].ljust(6,"0"),value)
    parsed=datetime.fromisoformat(normalized.replace('Z','+00:00'))
    if parsed.tzinfo is None:
        raise ValueError("invalid quote time")
    return parsed

def quote(rate,low,high,date):
    value=float(rate)
    if not math.isfinite(value) or not low<=value<=high:
        raise ValueError("invalid quote")
    if timestamp(date)>datetime.now(timezone.utc):
        raise ValueError("invalid quote time")
    return {'value':value,'asOf':date}

def representative_quotes(rows):
    pending={}
    for row in rows:
        if not isinstance(row,dict):
            continue
        key=REPRESENTATIVE.get(row.get("key"))
        if key is None or row.get("unit")!=1:
            continue
        try:
            value=quote(row["currentExchangeRate"],0.05,100,row["lastUpdate"])
            change=row.get("currentChange")
            if isinstance(change,(int,float)) and not isinstance(change,bool) and math.isfinite(change):
                value["changePercent"]=change
            pending[key]=value
        except (ValueError,KeyError,TypeError):
            print(f"{key}: invalid representative quote, retaining any previous verified quote")
    return pending

def spot_quote(currency, row):
    if row["base"]!=currency or row["currency"]!="USD":
        raise ValueError("wrong spot pair")
    return quote(row["amount"],0.01,100_000_000,stamp())

def update_quote(result, key, latest):
    previous=result.get(key)
    if previous is not None:
        try:
            interval=(timestamp(latest["asOf"])-timestamp(previous["asOf"])).total_seconds()
            if interval<0:
                return
            if key in SPOT.values() and 0<interval<=7200:
                old=float(previous["value"])
                if math.isfinite(old) and old>0:
                    latest["changePercent"]=(latest["value"]/old-1)*100
        except (TypeError,ValueError,KeyError):
            pass
    result[key]=latest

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
    try:
        pending.update(representative_quotes(fetch(BOI)["exchangeRates"]))
    except SOURCE_ERRORS:
        print("Bank of Israel: retaining previous representative quotes")
    for currency,key in SPOT.items():
        try:
            pending[key]=spot_quote(currency,fetch(COINBASE.format(currency=currency))["data"])
        except SOURCE_ERRORS:
            print(f'{key}: latest source unavailable, retaining any previous verified quote')
    with publish.publication_lock(root):
        current=json.loads(path.read_text()) if path.is_file() else {"schemaVersion":1}
        result=dict(current)
        if pending: result["checkedAt"]=stamp()
        for key,value in pending.items():
            update_quote(result,key,value)
        if current!=result: publish.atomic_json(path,result)
        print(json.dumps(result))

if __name__=='__main__':
    main()
