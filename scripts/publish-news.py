"""Publish only the latest verified AI digest; does not edit tasks or status.json."""
import argparse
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
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("digest",type=Path)
    mode=parser.add_mutually_exclusive_group()
    mode.add_argument("--enrich-current",action="store_true",help="Fill verified source thumbnails and display titles, preserving the sent edition's stories and order.")
    mode.add_argument("--archive-edition",action="store_true",help="Retain a verified previous edition without replacing the current news.")
    args=parser.parse_args()
    root=Path(__file__).resolve().parents[1]
    inp=args.digest
    if inp.stat().st_size>24000:
        raise ValueError("Digest too large")
    data=json.loads(inp.read_text())
    assert isinstance(data,dict) and set(data)=={"date","messageID","items"}
    day=dt.date.fromisoformat(data["date"])
    assert re.fullmatch(r"Sentinel_[\da-f]{20,45}",data["messageID"])
    assert isinstance(data["items"],list) and len(data["items"])<=5
    def https(value):
        assert isinstance(value,str) and len(value)<=2000
        u=urlsplit(value)
        assert u.scheme=="https" and u.hostname and not u.username and not u.password
    def signatures(items):
        return [(i["title"],i["detail"],i["url"]) for i in items]
    for index,item in enumerate(data["items"]):
        assert {"title","detail","url"}<=set(item)<={"title","detail","url","imageURL","displayTitle"}
        assert isinstance(item["title"],str) and 1<=len(item["title"])<=160
        assert isinstance(item["detail"],str) and len(item["detail"])<=600
        https(item["url"])
        if "displayTitle" in item:
            assert isinstance(item["displayTitle"],str) and 1<=len(item["displayTitle"])<=160
        if "imageURL" in item:
            https(item["imageURL"])
    def atomic(path,value):
        fd,tmp=tempfile.mkstemp(prefix="."+path.name+".",dir=root)
        try:
            with os.fdopen(fd,"w",encoding="utf-8") as f:
                json.dump(value,f,ensure_ascii=False)
                f.flush();os.fsync(f.fileno())
            os.replace(tmp,path)
        finally:
            if os.path.exists(tmp):os.unlink(tmp)
    def append_archive(edition):
        target=root/"news-archive.json"
        previous=json.loads(target.read_text()) if target.is_file() else {"items":[]}
        seen=set()
        items=[]
        for story in edition["items"]+previous["items"]:
            if story["url"] not in seen: items.append(story);seen.add(story["url"])
        candidate={"items":items[:28]}
        if candidate!=previous: atomic(target,candidate)
    path=root/"daily-news.json"
    with (root/".news.lock").open("a") as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        if args.archive_edition:
            if not path.is_file() or dt.date.fromisoformat(json.loads(path.read_text())["date"])<day:
                raise ValueError("Only a verified previous edition may be archived")
            append_archive(data)
            print(f"Archived {len(data['items'])} stories");return
        if path.is_file():
            old=json.loads(path.read_text())
            if args.enrich_current:
                if (old["date"]!=data["date"] or old["messageID"]!=data["messageID"]
                    or signatures(old["items"])!=signatures(data["items"])):
                    raise ValueError("Enrichment must preserve the exact current edition and its order")
                if old==data:
                    print("unchanged");return
            elif dt.date.fromisoformat(old["date"])>day or old["messageID"]==data["messageID"]:
                print("unchanged");return
            else:
                append_archive(old)
        elif args.enrich_current:
            raise ValueError("No existing edition to enrich")
        atomic(path,data)
    print(f"Published {day}, {len(data['items'])} stories")

if __name__ == "__main__":
    main()
