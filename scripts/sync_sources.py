"""Load connector target identities from the local board data directory."""

import json
import re


UUID = r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"
CONFIG = "sync-sources.json"


def load(root):
    try:
        settings = json.loads((root / CONFIG).read_text(encoding="utf-8"))
    except FileNotFoundError:
        raise ValueError(f"Configure {CONFIG} in the local data directory to enable this bridge") from None
    if not isinstance(settings, dict) or type(settings.get("schemaVersion")) is not int or settings["schemaVersion"] != 1:
        raise ValueError(f"Invalid {CONFIG} schema")
    return settings


def values(settings, section, patterns):
    targets = settings.get(section)
    if not isinstance(targets, dict):
        raise ValueError(f"Missing {section} targets in {CONFIG}")
    result = []
    for field, pattern in patterns:
        value = targets.get(field)
        if not isinstance(value, str) or re.fullmatch(pattern, value) is None:
            raise ValueError(f"Invalid {section}.{field} in {CONFIG}")
        result.append(value)
    return result


def page(settings):
    return values(settings, "page", (("pageID", r"page_[0-9a-fA-F]{32}"), ("blockID", UUID)))


def notion(settings, section):
    return values(settings, section, (
        ("database", r"https://app\.notion\.com/p/(?:[0-9a-fA-F]{32}|" + UUID + r")"),
        ("dataSource", "collection://" + UUID),
        ("view", "view://" + UUID),
    ))
