"""Cache approved public source images for highlighted articles and replacements."""
import hashlib
import ipaddress
import json
from pathlib import Path
import socket
import subprocess
import tempfile
from urllib.parse import urlsplit

ROOT=Path(__file__).resolve().parents[1]

def public_https(value):
    u=urlsplit(value)
    if (u.scheme!="https" or u.username or u.password or not u.hostname or u.port not in (None,443)
        or "." not in u.hostname or u.hostname.endswith((".local",".internal",".test"))):
        raise ValueError("not a public HTTPS source")
    ips={a[4][0] for a in socket.getaddrinfo(u.hostname,443,type=socket.SOCK_STREAM)}
    if not ips or any(not ipaddress.ip_address(ip).is_global for ip in ips):
        raise ValueError("not a public source address")
    return u.hostname, sorted(ips)[0]

def cache_urls(urls):
    directory=ROOT/'news-thumbnails'
    directory.mkdir(mode=0o700,exist_ok=True)
    cached=set()
    seen=set()
    for url in urls:
        if not url or url in seen: continue
        seen.add(url)
        digest=hashlib.sha256(url.encode()).hexdigest()
        dest=directory/(digest+'.jpg')
        if dest.is_file(): cached.add(url); continue
        try:
            host,ip=public_https(url)
            if ':' in ip: ip='['+ip+']'
            with tempfile.TemporaryDirectory(prefix='.image-',dir=directory) as temp:
                raw=Path(temp)/'source'; converted=Path(temp)/'thumbnail.jpg'
                headers=subprocess.check_output(['/usr/bin/curl','--disable','--proto','=https','--fail','--silent','--show-error','--max-time','12','--max-filesize','4000000','--resolve',host+':443:'+ip,'--output',str(raw),'--write-out','%{http_code} %{content_type}',url],text=True,timeout=14)
                if not headers.startswith('200 image/'): raise ValueError('source did not return an image')
                subprocess.run(['/usr/bin/sips','-s','format','jpeg','-Z','512',str(raw),'--out',str(converted)],check=True,timeout=12,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
                if not 0<converted.stat().st_size<1_000_000: raise ValueError('invalid thumbnail size')
                converted.replace(dest)
                cached.add(url)
        except (ValueError,OSError,subprocess.SubprocessError):
            print('A source image was unavailable; the article stays visible.')
    return cached

def main():
    data=json.loads((ROOT/'daily-news.json').read_text())
    old=ROOT/'news-archive.json'
    prior=json.loads(old.read_text())['items'] if old.is_file() else []
    cached=cache_urls(it.get('imageURL') for it in data['items']+prior[:10])
    print(f'Cached thumbnails: {len(cached)}')

if __name__=='__main__':
    main()
