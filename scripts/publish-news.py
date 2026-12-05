"""Publish only the latest verified AI digest; does not edit tasks or status.json."""
import datetime as dt
import fcntl
import json
import os
from pathlib import Path
import re
import sys
import tempfile
from urllib.parse import urlsplit

def main():
    if len(sys.argv)!=2:
        raise SystemExit("Usage: publish-news.py DIGEST.json")
    root=Path(__file__).resolve().parents[1]
    inp=Path(sys.argv[1])
    if inp.stat().st_size>24000:
        raise ValueError("Digest too large")
    data=json.loads(inp.read_text())
    assert isinstance(data,dict) and set(data)=={"date","messageID","items"}
    day=dt.date.fromisoformat(data["date"])
    assert re.fullmatch(r"Sentinel_[\da-f]{20,45}",data["messageID"])
    assert isinstance(data["items"],list) and len(data["items"])<=5
    for item in data["items"]:
        assert set(item)=={"title","detail","url"}
        assert isinstance(item["title"],str) and 1<=len(item["title"])<=160
        assert isinstance(item["detail"],str) and len(item["detail"])<=600
        u=urlsplit(item["url"])
        assert u.scheme=="https" and u.hostname and not u.username and not u.password and len(item["url"]) <= 1200
    path=root/"daily-news.json"
    with (root/".news.lock").open("a") as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        if path.is_file():
            old=json.loads(path.read_text())
            if dt.date.fromisoformat(old["date"])>day or old["messageID"]==data["messageID"]:
                print("unchanged"); return
        fd,tmp=tempfile.mkstemp(prefix=".daily-news.",dir=root)
        try:
            with os.fdopen(fd,"w",encoding="utf-8") as f:
                json.dump(data,f,ensure_ascii=False)
                f.flush();os.fsync(f.fileno())
            os.replace(tmp,path)
        finally:
            if os.path.exists(tmp):os.unlink(tmp)
    print(f"Published {day}, {len(data['items'])} stories")

if __name__ == "__main__":
    main()
