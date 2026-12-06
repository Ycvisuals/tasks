#!/usr/bin/env python3
"""Public publisher headlines. No account connection and no private data."""
from datetime import timezone
from email.utils import parsedate_to_datetime
from html import unescape
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import urlsplit, urlunsplit
import json
import re
import runpy
import subprocess
import xml.etree.ElementTree as ET

import publish

C14='https://www.c14.co.il/feed/'
TECH='https://www.calcalist.co.il/calcalistech'
MARKET='https://www.calcalist.co.il/market'
WORLD='https://feeds.bbci.co.uk/news/world/rss.xml'
PUBLISHERS={
    'C14': {'www.c14.co.il','c14.co.il'},
    'כלכליסט · טק': {'www.calcalist.co.il','calcalist.co.il'},
    'כלכליסט · פיננסים': {'www.calcalist.co.il','calcalist.co.il'},
    'BBC News': {'www.bbc.com','www.bbc.co.uk','bbc.com','bbc.co.uk'},
}
DOMESTIC=('פוליטי-מדיני','התיישבות','בארץ','חדשות בארץ','חינוך','תחבורה','בריאות','מזג אוויר','תרבות','משפט','חברה')
HIGH_RISK=re.compile(r'RPG|חגור[תו]|טבח|פיגוע|מרגמ|רוב[הי]|אמל["״]ח|מבצע ירי|סכין|טבח|mass shooting|gunmen|explosives',re.IGNORECASE)

def web_url(value,hosts,path_required=None,drop_params=True):
    u=urlsplit(value or '')
    if (u.scheme!='https' or u.hostname not in hosts or u.username or u.password
        or u.port not in (None,443) or not u.path.startswith('/') or (path_required and not path_required.fullmatch(u.path))):
        return None
    return urlunsplit((u.scheme,u.netloc,u.path,'' if drop_params else u.query,''))

class Fragment(HTMLParser):
    def __init__(self,raw):
        super().__init__(convert_charrefs=True)
        self.words=[];self.images=[];self.links=[];self.descriptions={}
        self.hidden=0
        self.feed(raw)
    def handle_data(self,text):
        if not self.hidden: self.words.append(text)
    def handle_starttag(self,tag,attrs):
        d=dict(attrs)
        if tag in ('script','style'): self.hidden+=1
        if tag=='br' and not self.hidden: self.words.append(' ')
        if tag=='img' and d.get('src'): self.images.append(d['src'])
        if tag=='meta' and d.get('property')=='og:image' and d.get('content'): self.images.append(d['content'])
        if tag=='meta' and d.get('content'):
            key=(d.get('property') or d.get('name') or '').lower()
            if key in ('og:description','description','twitter:description'):
                self.descriptions.setdefault(key,d['content'])
        if tag=='a' and d.get('href'): self.links.append(d)
    def handle_endtag(self,tag):
        if tag in ('script','style') and self.hidden: self.hidden-=1
        if tag in ('p','div','li') and not self.hidden: self.words.append(' ')

def clean(text):
    return re.sub(r'\s+',' ',unescape(text or '')).strip()

def excerpt(raw,title):
    plain=clean(''.join(Fragment(raw or '').words))
    plain=re.sub(r'(?:^|\s)The post\s.+?\bappeared first\b.*$', '', plain, flags=re.IGNORECASE).strip()
    if not plain or plain.casefold()==title.casefold() or HIGH_RISK.search(plain): return None
    if len(plain)<=320: return plain
    return (plain[:320].rsplit(' ',1)[0] or plain[:320])+'…'

def record(title,source,link,date=None,image=None,summary=None):
    row=dict(title=title[:240],source=source,url=link,publishedAt=date or '',imageURL=image)
    if summary: row['summary']=summary
    return row

def parse_rss(data,source,hosts,israel=False):
    if b'<!DOCTYPE' in data.upper(): raise ValueError('unexpected RSS doctype')
    rows={}
    for item in ET.fromstring(data).findall('./channel/item'):
        try:
            title=clean(item.findtext('title'))
            link=web_url(item.findtext('link'),hosts)
            if not link or not title or HIGH_RISK.search(title): continue
            categories={clean(tag.text) for tag in item.findall('category')}
            if israel and not any(any(label in tag for label in DOMESTIC) for tag in categories): continue
            date=parsedate_to_datetime(item.findtext('pubDate','')).astimezone(timezone.utc).isoformat()
            img=None
            if israel:
                body=item.findtext('{http://purl.org/rss/1.0/modules/content/}encoded','')
                for url in Fragment(body).images:
                    img=web_url(url,hosts,re.compile(r'/wp-content/uploads/[^?#]+'))
                    if img: break
            summary=excerpt(item.findtext('description',''),title)
            rows.setdefault(link,record(title,source,link,date,img,summary))
        except (ValueError,TypeError,OverflowError): continue
    return sorted(rows.values(),key=lambda row:row['publishedAt'],reverse=True)

def parse_calcalist(data,section,label):
    raw=data.decode('utf-8','replace')
    articles={}
    pattern=re.compile('/'+section+r'/article/[A-Za-z0-9_-]+/?')
    for m in re.finditer(r'<a\b([^<>]*)>(.*?)</a\s*>',raw,re.S|re.I):
        anchor=Fragment('<a'+m[1]+'>')
        if not anchor.links: continue
        attrs=anchor.links[0]
        url=web_url(attrs.get('href'),{'www.calcalist.co.il','calcalist.co.il'},pattern)
        if not url: continue
        body=Fragment(m[2])
        row=articles.setdefault(url,record('',label,url))
        title=clean(attrs.get('title') or ' '.join(body.words))
        surroundings=raw[max(0,m.start()-48):m.start()]
        if 'slotSubTitle' in surroundings and not row.get('summary'):
            summary=excerpt(m[2],row['title'])
            if summary: row['summary']=summary
        if len(title)>=12 and not row['title'] and 'slotSubTitle' not in surroundings and not HIGH_RISK.search(title):
            row['title']=title[:240]
        for pic in body.images:
            image=web_url(pic,{'pic1.calcalist.co.il','pic2.calcalist.co.il','pic3.calcalist.co.il','images.calcalist.co.il','www.calcalist.co.il'})
            if image and not row['imageURL']: row['imageURL']=image
    return [row for row in articles.values() if row['title']]

def fetch(url):
    return subprocess.check_output(['/usr/bin/curl','--disable','--fail','--silent','--show-error','--proto','=https','--max-time','10','--max-filesize','4000000',url],timeout=12)

def publisher_excerpt(data,title):
    head=re.split(r'</head\s*>',data.decode('utf-8','replace'),maxsplit=1,flags=re.I)[0]
    fields=Fragment(head).descriptions
    for key in ('og:description','description','twitter:description'):
        summary=excerpt(fields.get(key),title)
        if summary: return summary
    return None

def add_summaries(rows,previous):
    cached={row['url']:row['summary'] for row in previous if row.get('summary')}
    result=[]
    for row in rows:
        summary=excerpt(row.get('summary'),row['title']) or cached.get(row['url'])
        if not summary:
            try:
                url=web_url(row['url'],PUBLISHERS.get(row['source'],set()))
                if url: summary=publisher_excerpt(fetch(url),row['title'])
            except (OSError,subprocess.SubprocessError,ValueError): pass
        if summary: row=dict(row,summary=summary)
        result.append(row)
    return result
def try_load(key,fn):
    try: return fn()
    except (OSError,subprocess.SubprocessError,ValueError,ET.ParseError) as err:
        print(f'{key}: {type(err).__name__}; keeping the last allowed source if available')
        return []
def round_up(groups,old):
    # One illustrated domestic, tech, and finance headline, in that order.
    namespace=runpy.run_path(str(Path(__file__).with_name('cache-news-images.py')))
    urls=[]
    for candidates in groups:
        urls.extend(a['imageURL'] for a in [r for r in candidates if r.get('imageURL')][:2])
    cached=namespace['cache_urls'](urls)
    selected=[]; seen=set()
    for values,source in zip(groups,('C14','כלכליסט · טק','כלכליסט · פיננסים')):
        former=[r for r in old if r.get('source')==source]
        candidates=[r for r in values if r['url'] not in seen]
        image_rows=[r for r in candidates if r.get('imageURL') in cached]
        choice=(image_rows or candidates or former)
        if choice:
            row=choice[0]
            seen.add(row['url'])
            selected.append(row)
    return selected

def main():
    root=Path(__file__).resolve().parents[1]; path=root/'general-news.json'
    previous=json.loads(path.read_text()) if path.is_file() else {'schemaVersion':1,'israel':[],'world':[]}
    groups=[
        try_load('C14',lambda:parse_rss(fetch(C14),'C14',PUBLISHERS['C14'],israel=True)),
        try_load('tech',lambda:parse_calcalist(fetch(TECH),'calcalistech','כלכליסט · טק')),
        try_load('market',lambda:parse_calcalist(fetch(MARKET),'market','כלכליסט · פיננסים'))
    ]
    israel=round_up(groups,previous['israel'])
    world=try_load('world',lambda:parse_rss(fetch(WORLD),'BBC News',PUBLISHERS['BBC News']))
    new={'schemaVersion':1,'israel':add_summaries(israel,previous['israel']),
         'world':add_summaries(world[:2] if world else previous['world'],previous['world'])}
    with publish.publication_lock(root):
        if new!=previous or not path.exists(): publish.atomic_json(path,new)
    print({'sources':[r['source'] for r in israel],'world':len(new['world']),'imageCandidates':sum(bool(r.get('imageURL')) for r in israel)})

if __name__=='__main__': main()
