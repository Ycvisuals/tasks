"""Plan Notion writes for explicit stars and confirm them from exact readbacks."""

import argparse
from datetime import datetime
import fcntl
import hashlib
import json
from pathlib import Path
import re
from urllib.parse import urlsplit
from uuid import UUID

from publish import atomic_json

ARTICLE_ID = "מזהה כתבה"
LINK = "קישור"
SAVED = "שמורה"
DATE_START = "date:מועד שמירה:start"
DATE_TIME = "date:מועד שמירה:is_datetime"
READ_PROPERTIES = [ARTICLE_ID, LINK, SAVED]
CONFIG = "saved-news-notion.json"
JOURNAL = "saved-news.json"
RECEIPT = "saved-news-receipt.json"
CLAIMS = "saved-news-notion-claims.json"


def read_json(path, default=None):
    if default is not None and not path.exists():
        return default
    with path.open(encoding="utf-8") as handle:
        return json.load(handle)


def config(root):
    value = read_json(root / CONFIG)
    if value.get("schemaVersion") != 1:
        raise ValueError("Unexpected saved news configuration version")
    for field, prefix in (("dataSource", "collection://"), ("view", "view://")):
        if not value[field].startswith(prefix):
            raise ValueError("Unexpected Notion source or view")
        UUID(value[field].removeprefix(prefix))
    return {**value, "properties": READ_PROPERTIES}


def article_id(url):
    parts = urlsplit(url)
    if (parts.scheme != "https" or not parts.hostname or parts.username is not None
            or parts.password is not None or parts.fragment or len(url.encode("utf-8")) > 1800):
        raise ValueError("Expected a public HTTPS article link")
    return hashlib.sha256(url.encode("utf-8")).hexdigest()


def load_entries(root):
    journal = read_json(root / JOURNAL, {"schemaVersion": 1, "entries": {}})
    if journal.get("schemaVersion") != 1 or not isinstance(journal.get("entries"), dict):
        raise ValueError("Invalid saved news journal")
    for key, entry in journal["entries"].items():
        if (key != entry["id"] or key != article_id(entry["url"]) or type(entry["active"]) is not bool
                or not isinstance(entry["title"], str) or not 0 < len(entry["title"]) <= 640
                or not isinstance(entry["source"], str) or len(entry["source"]) > 360
                or entry["section"] not in ("AI", "ישראל והעולם")):
            raise ValueError("Invalid saved article")
        if datetime.fromisoformat(entry["savedAt"].replace("Z", "+00:00")).tzinfo is None:
            raise ValueError("Saved article lacks a time zone")
        UUID(entry["changeID"])
    return journal["entries"]


def notion_rows(settings, envelope):
    if any(envelope.get(key) != settings[key] for key in ("dataSource", "view", "properties")):
        raise ValueError("Readback has the wrong database, view or fields")
    pages = envelope.get("pages")
    if not isinstance(pages, list) or not pages:
        raise ValueError("A complete Notion readback is required")
    out, seen, cursor = {}, set(), None
    for index, page in enumerate(pages):
        if page["start_cursor"] != cursor:
            raise ValueError("Unexpected cursor in Notion readback")
        result = page["result"]
        if type(result["has_more"]) is not bool:
            raise ValueError("Invalid pagination result")
        has_more = result["has_more"]
        cursor = result.get("next_cursor")
        if has_more != (index + 1 < len(pages)) or (has_more and (not cursor or cursor in seen)):
            raise ValueError("Incomplete or repeated Notion page")
        seen.add(cursor)
        for row in result["results"]:
            fields = row.get("properties", row)
            key = fields.get(ARTICLE_ID)
            if not key:
                continue
            if not isinstance(key, str) or not re.fullmatch(r"[0-9a-f]{64}", key) or key in out:
                raise ValueError("Invalid or duplicate saved article identity in Notion")
            page_url = urlsplit(row["url"])
            match = re.fullmatch(r"/p/([a-fA-F0-9-]{32,36})", page_url.path)
            if page_url.scheme != "https" or page_url.netloc != "app.notion.com" or match is None:
                raise ValueError("Unexpected Notion page URL")
            checked = fields.get(SAVED)
            if checked not in (True, False, None, "__YES__", "__NO__"):
                raise ValueError("Unexpected saved checkbox value")
            out[key] = {
                "id": str(UUID(match[1])), "link": fields.get(LINK),
                "active": checked is True or checked == "__YES__",
            }
    return out


def requested_state(entry):
    return {"changeID": entry["changeID"], "active": entry["active"]}


def create_properties(entry):
    return {
        ARTICLE_ID: entry["id"], LINK: entry["url"], SAVED: "__YES__",
        "כתבה": entry["title"], "מקור": entry["source"], "מדור": entry["section"],
        DATE_START: entry["savedAt"], DATE_TIME: 1,
    }


def plan(root, settings, envelope):
    entries = load_entries(root)
    rows = notion_rows(settings, envelope)
    claims = read_json(root / CLAIMS, {})
    confirmations, operations, review = {}, [], []
    for key, entry in entries.items():
        row = rows.get(key)
        if row is not None and row["link"] == entry["url"]:
            claims.pop(key, None)
            if row["active"] == entry["active"]:
                confirmations[key] = requested_state(entry)
                continue
            properties = {SAVED: "__YES__" if entry["active"] else "__NO__"}
            if entry["active"]:
                properties.update({DATE_START: entry["savedAt"], DATE_TIME: 1})
            operations.append({"operation": "update", "id": key, "changeID": entry["changeID"],
                               "page_id": row["id"], "expected": {"link": row["link"], "active": row["active"]},
                               "properties": properties})
        elif row is not None or key in claims:
            review.append(key)
        elif not entry["active"]:
            confirmations[key] = requested_state(entry)
        else:
            operations.append({"operation": "create", "id": key, "changeID": entry["changeID"],
                               "properties": create_properties(entry)})
    receipt = {"schemaVersion": 1, "confirmations": confirmations}
    if receipt != read_json(root / RECEIPT, {"schemaVersion": 1, "confirmations": {}}):
        atomic_json(root / RECEIPT, receipt)
    if claims != read_json(root / CLAIMS, {}):
        atomic_json(root / CLAIMS, claims)
    return {"dataSource": settings["dataSource"], "operations": operations[:20], "review": review}


def ready(root):
    entries = load_entries(root)
    confirmations = read_json(root / RECEIPT, {}).get("confirmations", {})
    return sum(confirmations.get(key) != requested_state(entry) for key, entry in entries.items())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("command", choices=("status", "plan", "claim"))
    parser.add_argument("--read", type=Path)
    parser.add_argument("--id")
    parser.add_argument("--change-id")
    args = parser.parse_args()
    settings = config(args.root)
    if args.command == "status":
        print(json.dumps({**settings, "pending": ready(args.root)}, ensure_ascii=False))
        return
    if args.read is None:
        parser.error("--read is required")
    with (args.root / ".saved-news-notion.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        result = plan(args.root, settings, read_json(args.read))
        if args.command == "claim":
            operation = next((item for item in result["operations"] if item["operation"] == "create"
                              and item["id"] == args.id and item["changeID"] == args.change_id), None)
            if operation is None:
                result = {"status": "not-eligible"}
            else:
                claims_path = args.root / CLAIMS
                claims = read_json(claims_path, {})
                claims[args.id] = args.change_id
                atomic_json(claims_path, claims)
                result = {**operation, "status": "claimed", "dataSource": settings["dataSource"]}
        print(json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    main()
