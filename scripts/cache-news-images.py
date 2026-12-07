"""Cache verified public source images without changing any article or its position."""
import argparse
import fcntl
from html.parser import HTMLParser
import hashlib
import ipaddress
import json
from pathlib import Path
import socket
import subprocess
import tempfile
import time
from urllib.parse import urljoin, urlsplit

ROOT = Path(__file__).resolve().parents[1]

def public_https(value):
    u = urlsplit(value)
    if (u.scheme != "https" or u.username or u.password or not u.hostname or u.port not in (None, 443)
            or "." not in u.hostname or u.hostname.endswith((".local", ".internal", ".test"))):
        raise ValueError("not a public HTTPS source")
    ips = {a[4][0] for a in socket.getaddrinfo(u.hostname, 443, type=socket.SOCK_STREAM)}
    if not ips or any(not ipaddress.ip_address(ip).is_global for ip in ips):
        raise ValueError("not a public source address")
    # Prefer IPv4 on a network without IPv6, and allow another advertised address to respond.
    return u.hostname, sorted(ips, key=lambda ip: (ipaddress.ip_address(ip).version, ip))

def cached_jpeg(path):
    try:
        if not 4 < path.stat().st_size < 1_000_000:
            return False
        with path.open("rb") as stream:
            if stream.read(2) != b"\xff\xd8":
                return False
            stream.seek(-2, 2)
            return stream.read(2) == b"\xff\xd9"
    except OSError:
        return False

def fetch_source(url, raw, media_type, limit):
    deadline = time.monotonic() + 22
    seen = set()
    for _ in range(4):
        if url in seen:
            break
        seen.add(url)
        host, addresses = public_https(url)
        response = None
        for address in addresses[:3]:
            remaining = deadline - time.monotonic()
            if remaining < 1:
                break
            address = f"[{address}]" if ":" in address else address
            try:
                response = subprocess.check_output(
                    ["/usr/bin/curl", "--disable", "--proto", "=https", "--silent", "--show-error",
                     "--connect-timeout", str(min(4, remaining)), "--max-time", str(min(9, remaining)),
                     "--max-filesize", str(limit), "--resolve", f"{host}:443:{address}",
                     "--header", f"Accept: {media_type}", "--output", str(raw),
                     "--write-out", "%{http_code}\n%{content_type}\n%{redirect_url}", "--", url],
                    text=True, timeout=min(10, remaining + 1), stderr=subprocess.DEVNULL)
            except (OSError, subprocess.SubprocessError):
                continue
            status, content_type, location = response.split("\n", 2)
            if status == "200" and content_type.lower().startswith(media_type.rstrip("*")):
                return url
            if status in {"301", "302", "303", "307", "308"} and location:
                url = urljoin(url, location)
                break
            raise ValueError("source returned an unexpected content type")
        else:
            break
        if response is None or not location:
            break
    raise ValueError("source did not resolve")

def cache_urls(urls, root=ROOT):
    directory = root / "news-thumbnails"
    directory.mkdir(mode=0o700, exist_ok=True)
    cached = set()
    for url in dict.fromkeys(value for value in urls if value):
        digest = hashlib.sha256(url.encode()).hexdigest()
        dest = directory / (digest + ".jpg")
        if cached_jpeg(dest):
            cached.add(url)
            continue
        try:
            with tempfile.TemporaryDirectory(prefix=".image-", dir=directory) as temp:
                raw = Path(temp) / "source"
                converted = Path(temp) / "thumbnail.jpg"
                fetch_source(url, raw, "image/*", 4_000_000)
                subprocess.run(["/usr/bin/sips", "-s", "format", "jpeg", "-Z", "512", str(raw), "--out", str(converted)],
                               check=True, timeout=12, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                if not cached_jpeg(converted):
                    raise ValueError("invalid thumbnail")
                converted.replace(dest)
                cached.add(url)
        except (ValueError, OSError, subprocess.SubprocessError):
            print("A source image was unavailable; the article stays visible.")
    return cached

class PublishedArtwork(HTMLParser):
    def __init__(self):
        super().__init__()
        self.candidates = []

    def handle_starttag(self, tag, attrs):
        if tag != "meta":
            return
        values = dict(attrs)
        if (values.get("property") or values.get("name")) in ("og:image", "og:image:secure_url", "twitter:image"):
            if values.get("content"):
                self.candidates.append(values["content"])

def source_artwork(article):
    try:
        with tempfile.TemporaryDirectory(prefix="batsad-source-artwork-") as temp:
            html = Path(temp) / "article.html"
            final_url = fetch_source(article, html, "text/html", 3_500_000)
            metadata = PublishedArtwork()
            metadata.feed(html.read_text(encoding="utf-8", errors="replace"))
            return [urljoin(final_url, value) for value in dict.fromkeys(metadata.candidates) if len(value) <= 2000][:3]
    except (ValueError, OSError, subprocess.SubprocessError):
        return []

def read_index(path):
    try:
        value = json.loads(path.read_text())
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError):
        return {}

def persist_index(root, additions):
    if not additions:
        return
    index = root / "news-source-artwork.json"
    with (root / ".news-source-artwork.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        current = read_index(index)
        for article, image in additions.items():
            current.pop(article, None)
            current[article] = image
        with tempfile.NamedTemporaryFile(dir=root, prefix=".source-artwork-", mode="w", delete=False) as tmp:
            try:
                json.dump(dict(list(current.items())[-100:]), tmp)
                tmp.flush()
                Path(tmp.name).replace(index)
            finally:
                Path(tmp.name).unlink(missing_ok=True)

def edition_story_groups(root, current_only):
    def items(filename):
        path = root / filename
        return json.loads(path.read_text()) if path.is_file() else {}
    current = items("daily-news.json").get("items", [])[:3]
    general = items("general-news.json").get("israel", [])[:3]
    archived = [] if current_only else items("news-archive.json").get("items", [])[:10]
    return current + general, archived

def cache_edition(root, current_only):
    current, archived = edition_story_groups(root, current_only)
    index = read_index(root / "news-source-artwork.json")
    cached = cache_urls((url for story in current + archived for url in
                         (story.get("imageURL"), index.get(story.get("url")))), root)
    discovered = {}
    for story in current:
        article = story.get("url")
        if not isinstance(article, str) or any(image in cached for image in (story.get("imageURL"), index.get(article))):
            continue
        for image in source_artwork(article):
            if cache_urls([image], root):
                discovered[article] = image
                cached.add(image)
                break
    persist_index(root, discovered)
    return cached

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT)
    parser.add_argument("--current-only", action="store_true")
    args = parser.parse_args()
    cached = cache_edition(args.root, args.current_only)
    print(f"Cached thumbnails: {len(cached)}")

if __name__ == "__main__":
    main()
