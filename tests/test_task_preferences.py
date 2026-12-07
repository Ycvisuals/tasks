from hashlib import sha256
import json
from pathlib import Path
import sys
import tempfile
import unittest


sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import task_preferences as sync


def identifier(index):
    return f"00000000-0000-4000-8000-{index:012d}"


CONFIG = {"schemaVersion": 1, "streamID": identifier(1), "pageID": "page_demo",
          "blockID": identifier(2), "dataSource": f"collection://{identifier(3)}",
          "view": f"view://{identifier(4)}"}
LIST = identifier(5)
TASK_A = identifier(6)
TASK_B = identifier(7)


def change(index, scope, ids, base=None):
    return {"id": identifier(index), "scope": scope, "base": base, "ids": ids}


def row(value, index, sequence=None):
    return {"url": f"https://app.notion.com/p/{identifier(index).replace('-', '')}",
            "Event ID": value["id"], "Sequence": index - 20 if sequence is None else sequence,
            "Payload": sync.encode_payload({"schemaVersion": 1, **sync.references(CONFIG), **value})}


def envelope(rows):
    return {"dataSource": CONFIG["dataSource"], "view": CONFIG["view"], "properties": sync.PROPERTIES,
            "archiveStatus": "active", "pages": [{"start_cursor": None,
            "result": {"results": rows, "has_more": False, "next_cursor": None}}]}


class PreferenceLedgerTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.write(sync.CONFIG, CONFIG)
        self.write("status.json", {"taskPage": {"pageID": CONFIG["pageID"], "blockID": CONFIG["blockID"]},
                   "taskLists": [{"id": LIST, "items": [{"id": TASK_A}, {"id": TASK_B}]}]})
        self.write("layout.json", {"sharedTaskPreferences": {"config": CONFIG, "proof": [],
                   "pending": [], "conflicts": [], "heads": {}}})

    def write(self, name, value):
        (self.root / name).write_text(json.dumps(value))

    def test_concurrent_same_scope_preserves_first_and_other_scopes_merge(self):
        first = change(10, "pins", [TASK_A])
        other = change(11, "pins", [TASK_B])
        ordering = change(12, "task-lists", [LIST])
        data = [row(first, 21), row(other, 22), row(ordering, 23), row(first, 24)]
        result, known = sync.receipt(CONFIG, envelope(list(reversed(data))))
        self.assertEqual(result["heads"], {"pins": first, "task-lists": ordering})
        self.assertEqual(result["outcomes"][other["id"]], "conflict")
        self.assertEqual(len(known), 3)
        self.assertEqual(len(result["proof"]), 4)

    def test_wrong_or_truncated_read_cannot_replace_newer_receipt(self):
        first = change(10, "pins", [TASK_A])
        second = change(11, "pins", [TASK_B], first["id"])
        complete = envelope([row(first, 21), row(second, 22)])
        self.assertEqual(sync.process(self.root, "receive", complete)["received"], 2)
        path = self.root / sync.INBOX
        original = path.read_bytes()
        with self.assertRaisesRegex(ValueError, "history"):
            sync.process(self.root, "receive", envelope([row(first, 21)]))
        with self.assertRaisesRegex(ValueError, "wrong"):
            sync.process(self.root, "receive", dict(complete, view=f"view://{identifier(20)}"))
        self.assertEqual(path.read_bytes(), original)

    def test_plan_checks_head_stable_ids_and_uncertain_duplicate(self):
        first = change(10, "pins", [TASK_A])
        second = change(11, "pins", [TASK_B], first["id"])
        self.write("layout.json", {"sharedTaskPreferences": {"config": CONFIG, "proof": [],
                   "pending": [second], "heads": {"pins": first}, "conflicts": []}})
        append, = sync.process(self.root, "plan", envelope([row(first, 21)]))["append"]
        self.assertEqual((append["eventID"], append["sequence"]), (second["id"], 2))
        self.assertFalse(sync.process(self.root, "plan", envelope([row(first, 21), row(second, 22)]))["append"])
        competing = change(12, "pins", [], first["id"])
        blocked = sync.process(self.root, "plan", envelope([row(first, 21), row(competing, 22)]))
        self.assertEqual(blocked["blocked"][0]["reason"], "concurrent_preference")
        other = change(13, "pins", [identifier(33)], first["id"])
        self.write("layout.json", {"sharedTaskPreferences": {"config": CONFIG, "proof": [],
                   "pending": [other], "heads": {"pins": first}, "conflicts": []}})
        self.assertEqual(sync.process(self.root, "plan", envelope([row(first, 21)]))["blocked"][0]["reason"],
                         "unverified_task_identity")

    def test_missing_page_and_conflicting_duplicate_are_rejected(self):
        first = change(10, "pins", [TASK_A])
        broken = envelope([row(first, 21)])
        broken["pages"][0]["result"].update(has_more=True, next_cursor="missing")
        with self.assertRaisesRegex(ValueError, "pagination"):
            sync.receipt(CONFIG, broken)
        with self.assertRaisesRegex(ValueError, "conflicting payloads"):
            sync.receipt(CONFIG, envelope([row(first, 21), row(dict(first, ids=[]), 22)]))

    def test_missing_or_duplicate_sequence_fails_closed(self):
        first = change(10, "pins", [TASK_A])
        second = change(11, "task-lists", [LIST])
        for sequence in (1, 3):
            with self.assertRaisesRegex(ValueError, "missing or duplicate sequence"):
                sync.receipt(CONFIG, envelope([row(first, 21), row(second, 22, sequence)]))

    def test_plan_payload_round_trips_one_hundred_identities_and_preserves_proof(self):
        ids = [identifier(number) for number in range(100, 200)]
        first = change(10, "task-lists", [LIST])
        second = change(11, "pins", ids)
        self.write("status.json", {"taskPage": {"pageID": CONFIG["pageID"], "blockID": CONFIG["blockID"]},
                   "taskLists": [{"id": LIST, "items": [{"id": item} for item in ids]}]})
        self.write("layout.json", {"sharedTaskPreferences": {"config": CONFIG, "proof": [],
                   "pending": [second], "heads": {}, "conflicts": []}})
        append, = sync.process(self.root, "plan", envelope([row(first, 21)]))["append"]
        canonical = json.dumps({"schemaVersion": 1, **sync.references(CONFIG), **second},
                               ensure_ascii=False, sort_keys=True, separators=(",", ":"))
        self.assertEqual(append["sequence"], 2)
        self.assertGreater(len(append["payload"]), 8000)
        self.assertEqual(append["payload"], "BATSAD1" + canonical.encode("utf-8").hex())
        event = dict(row(second, 22), Payload=append["payload"])
        readback = envelope([event, row(first, 21)])
        sync.process(self.root, "receive", readback)
        accepted = json.loads((self.root / sync.INBOX).read_text())
        self.assertEqual(accepted["heads"]["pins"], second)
        decoded_proof = json.dumps([2, identifier(22), second], sort_keys=True, separators=(",", ":"))
        self.assertEqual(accepted["proof"][-1], sha256(decoded_proof.encode("utf-8")).hexdigest())
        self.assertFalse(sync.process(self.root, "plan", readback)["append"])

    def test_receipt_rejects_invalid_transport_and_schema(self):
        first = change(10, "pins", [TASK_A])
        event = row(first, 21)
        valid = event["Payload"]
        body = {"schemaVersion": 1, **sync.references(CONFIG), **first}
        raw = sync.json_text(body)
        malformed = {
            "raw": raw,
            "markdown escaped": raw.replace("{", r"\{").replace("[", r"\[").replace("_", r"\_"),
            "uppercase hex": valid.upper(),
            "odd length": valid[:-1],
            "space inside hex": valid[:9] + " " + valid[9:],
            "invalid UTF-8": "BATSAD1ff",
            "noncanonical JSON": "BATSAD1" + json.dumps(body).encode("utf-8").hex(),
            "wrong schema version": sync.encode_payload(dict(body, schemaVersion=True)),
            "extra field": sync.encode_payload(dict(body, extra="unexpected")),
        }
        for name, value in malformed.items():
            with self.subTest(name=name):
                with self.assertRaises(ValueError):
                    sync.receipt(CONFIG, envelope([dict(event, Payload=value)]))
