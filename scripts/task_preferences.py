#!/usr/bin/env python3
"""Prepare and receive append-only Notion task preferences. Performs no network writes."""

import argparse
import hashlib
import json
from pathlib import Path
import re
from urllib.parse import urlsplit
import uuid

import publish


CONFIG = "task-preferences-config.json"
INBOX = "task-preferences-inbox.json"
PROPERTIES = ["Event ID", "Sequence", "Payload"]
PAYLOAD_PREFIX = "BATSAD1"


def read_json(path):
    return json.loads(path.read_bytes())


def uuid_text(value):
    if not isinstance(value, str):
        raise ValueError("missing stable UUID")
    return str(uuid.UUID(value))


def canonical_uuid(value):
    if uuid_text(value) != value:
        raise ValueError("UUID must use its canonical form")
    return value


def configuration(root):
    config = read_json(root / CONFIG)
    expected = {"schemaVersion", "streamID", "dataSource", "view", "pageID", "blockID"}
    if set(config) != expected or config["schemaVersion"] != 1:
        raise ValueError("invalid preference configuration")
    canonical_uuid(config["streamID"])
    uuid_text(config["blockID"])
    if not config["pageID"].startswith("page_"):
        raise ValueError("invalid Tasks Page identity")
    for key, prefix in (("dataSource", "collection://"), ("view", "view://")):
        if not config[key].startswith(prefix):
            raise ValueError("wrong Notion reference type")
        uuid_text(config[key][len(prefix):])
    return config


def references(config):
    return {key: config[key] for key in ("streamID", "pageID", "blockID")}


def scope_name(scope):
    if scope in ("pins", "task-lists"):
        return scope
    parts = scope.split(":")
    if len(parts) != 3 or parts[0] != "task-rows":
        raise ValueError("unsupported preference scope")
    canonical_uuid(parts[1])
    if parts[2] != "root":
        canonical_uuid(parts[2])
    return scope


def change_record(record):
    if not isinstance(record, dict) or not set(record) <= {"id", "scope", "base", "ids"}:
        raise ValueError("invalid preference change")
    ids = record["ids"]
    if not isinstance(ids, list) or len(set(ids)) != len(ids):
        raise ValueError("expected ordered unique identities")
    base = record.get("base")
    return {"id": canonical_uuid(record["id"]), "scope": scope_name(record["scope"]),
            "base": None if base is None else canonical_uuid(base),
            "ids": [canonical_uuid(item) for item in ids]}


def query_rows(config, envelope):
    if any(envelope.get(key) != config[key] for key in ("dataSource", "view")):
        raise ValueError("wrong preference data source or view")
    if envelope.get("properties") != PROPERTIES or envelope.get("archiveStatus") != "active":
        raise ValueError("incomplete preference query")
    pages = envelope.get("pages")
    if not isinstance(pages, list) or not pages:
        raise ValueError("missing preference query pages")
    rows, cursors, cursor = [], set(), None
    for index, page in enumerate(pages):
        if "start_cursor" not in page or page["start_cursor"] != cursor:
            raise ValueError("missing or misordered query page")
        result = page["result"]
        more = index < len(pages) - 1
        if result.get("has_more") is not more or not isinstance(result.get("results"), list):
            raise ValueError("incomplete preference query pagination")
        cursor = result.get("next_cursor")
        if (more and (not isinstance(cursor, str) or not cursor or cursor in cursors)) or (not more and cursor):
            raise ValueError("invalid query cursor")
        cursors.add(cursor)
        rows.extend(result["results"])
    return rows


def page_identity(url):
    parts = urlsplit(url)
    if (parts.scheme, parts.netloc, parts.query, parts.fragment) != ("https", "app.notion.com", "", "") or not parts.path.startswith("/p/"):
        raise ValueError("unexpected preference event URL")
    return uuid_text(parts.path[3:])


def json_text(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False)


def encode_payload(value):
    return PAYLOAD_PREFIX + json_text(value).encode("utf-8").hex()


def decode_payload(value):
    if not isinstance(value, str) or not value.startswith(PAYLOAD_PREFIX):
        raise ValueError("expected a BATSAD1 preference payload")
    encoded = value[len(PAYLOAD_PREFIX):]
    if len(encoded) % 2 or re.fullmatch(r"[0-9a-f]+", encoded) is None:
        raise ValueError("preference payload must use lowercase hexadecimal")
    raw = bytes.fromhex(encoded).decode("utf-8")
    decoded = json.loads(raw)
    if not isinstance(decoded, dict) or json_text(decoded) != raw:
        raise ValueError("preference payload must be a canonical JSON object")
    return decoded


def receipt(config, envelope):
    rows = []
    page_ids = set()
    identity = references(config)
    for row in query_rows(config, envelope):
        page_id = page_identity(row["url"])
        if page_id in page_ids:
            raise ValueError("a preference event page appears twice")
        page_ids.add(page_id)
        payload = decode_payload(row["Payload"])
        version = payload.pop("schemaVersion", None)
        if (type(version) is not int or version != 1
                or any(payload.pop(key, None) != expected for key, expected in identity.items())):
            raise ValueError("preference event belongs to a different stream")
        if set(payload) != {"id", "scope", "base", "ids"}:
            raise ValueError("invalid preference event fields")
        change = change_record(payload)
        if change["id"] != row["Event ID"]:
            raise ValueError("event identity does not match its title")
        sequence = row["Sequence"]
        if type(sequence) is not int or sequence < 1:
            raise ValueError("invalid preference event sequence")
        rows.append((sequence, page_id, change))

    proof, outcomes, known, heads = [], {}, {}, {}
    for expected, (sequence, page_id, change) in enumerate(sorted(rows, key=lambda row: row[0]), 1):
        if sequence != expected:
            raise ValueError("preference history has a missing or duplicate sequence")
        proof.append(hashlib.sha256(json_text([sequence, page_id, change]).encode()).hexdigest())
        identifier, scope = change["id"], change["scope"]
        if identifier in known:
            if known[identifier] != change:
                raise ValueError("one event identity has conflicting payloads")
            continue
        known[identifier] = change
        applied = change["base"] == heads.get(scope, {}).get("id")
        outcomes[identifier] = "applied" if applied else "conflict"
        if applied:
            heads[scope] = change
    return {"schemaVersion": 1, "config": config, "proof": proof, "heads": heads, "outcomes": outcomes}, known


def stable_scopes(snapshot, config):
    origin = snapshot["taskPage"]
    if any(origin.get(key) != config[key] for key in ("pageID", "blockID")):
        raise ValueError("wrong local Tasks Page for this preference stream")
    scopes = {"task-lists": set(), "pins": set()}
    known = set()
    for task_list in snapshot["taskLists"]:
        list_id = uuid_text(task_list["id"])
        if list_id in scopes["task-lists"]:
            raise ValueError("ambiguous list identity")
        scopes["task-lists"].add(list_id)
        scopes[f"task-rows:{list_id}:root"] = set()
        for task in task_list["items"]:
            task_id = uuid_text(task["id"])
            if task_id in known:
                raise ValueError("ambiguous task identity")
            known.add(task_id)
            if task.get("checkable") is not False:
                scopes["pins"].add(task_id)
            scope = f"task-rows:{list_id}:{uuid_text(task['parentID']) if task.get('parentID') else 'root'}"
            scopes.setdefault(scope, set()).add(task_id)
            scopes.setdefault(f"task-rows:{list_id}:{task_id}", set())
    return scopes


def require_prefix(current, previous, config):
    if previous.get("config") != config:
        raise ValueError("preference stream binding changed")
    proof = previous["proof"]
    if not isinstance(proof, list) or current["proof"][:len(proof)] != proof:
        raise ValueError("preference history changed or is incomplete")


def plan(current, known, state, scopes):
    pending, considered, blocked = [], set(state["conflicts"]), []
    for value in state["pending"]:
        change = change_record(value)
        scope, identifier = change["scope"], change["id"]
        if identifier in known:
            if known[identifier] != change:
                raise ValueError("remote event and local event differ")
            continue
        if scope in considered:
            continue
        considered.add(scope)
        if change["base"] != current["heads"].get(scope, {}).get("id"):
            blocked.append({"scope": scope, "reason": "concurrent_preference"})
        elif scope not in scopes or not set(change["ids"]).issubset(scopes[scope]):
            blocked.append({"scope": scope, "reason": "unverified_task_identity"})
        elif not pending:
            payload = {"schemaVersion": 1, **references(current["config"]), **change}
            pending.append({"eventID": identifier, "sequence": len(current["proof"]) + 1,
                            "payload": encode_payload(payload)})
    return {"append": pending, "blocked": blocked}


def process(root, command, envelope):
    with publish.publication_lock(root):
        config = configuration(root)
        scopes = stable_scopes(read_json(root / "status.json"), config)
        layout = read_json(root / "layout.json")
        state = layout.get("sharedTaskPreferences")
        current, known = receipt(config, envelope)
        if state is not None:
            require_prefix(current, state, config)
        path = root / INBOX
        if path.is_file():
            require_prefix(current, read_json(path), config)
        if command == "receive":
            publish.atomic_json(path, current)
            return {"received": len(current["proof"]), "scopes": len(current["heads"])}
        if state is None:
            return {"append": [], "blocked": [], "reason": "waiting_for_app_to_accept_initial_preferences"}
        return plan(current, known, state, scopes)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=publish.ROOT)
    parser.add_argument("command", choices=("config", "receive", "plan"))
    parser.add_argument("read", type=Path, nargs="?")
    args = parser.parse_args()
    try:
        if args.command == "config":
            result = {**configuration(args.root), "properties": PROPERTIES}
        elif args.read is not None:
            result = process(args.root, args.command, read_json(args.read))
        else:
            parser.error("provide a complete fresh Notion query envelope")
        print(json_text(result))
    except (KeyError, AttributeError, TypeError, ValueError, OSError) as exc:
        parser.exit(1, f"{exc}\n")


if __name__ == "__main__":
    main()
