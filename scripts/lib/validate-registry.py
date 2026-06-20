#!/usr/bin/env python3
"""Validate ~/.claude/orchestrator-models.json against the registry schema.

Usage:
    validate-registry.py <registry_path> [--id MODEL_ID]

Checks:
    - file is valid JSON
    - top-level has a "models" array
    - "version", if present, is the recognized integer 1
    - every model has non-empty string: id, command, args_template, last_file
    - model ids are unique
    - with --id, that model id exists

Exit codes: 0 ok · 2 usage · 3 invalid (errors printed to stderr).
"""

import json
import sys

REQUIRED_FIELDS = ("id", "command", "args_template", "last_file")
KNOWN_VERSIONS = (1,)


def main(argv):
    if len(argv) < 2:
        sys.stderr.write("usage: validate-registry.py <registry_path> [--id MODEL_ID]\n")
        return 2
    path = argv[1]
    want_id = None
    if "--id" in argv:
        i = argv.index("--id")
        if i + 1 < len(argv):
            want_id = argv[i + 1]

    try:
        with open(path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
    except FileNotFoundError:
        sys.stderr.write("error: registry not found: %s\n" % path)
        return 3
    except (json.JSONDecodeError, OSError) as exc:
        sys.stderr.write("error: registry is not valid JSON: %s\n" % exc)
        return 3

    errors = []

    if not isinstance(data, dict):
        sys.stderr.write("error: registry root must be a JSON object\n")
        return 3

    version = data.get("version")
    if version is not None and version not in KNOWN_VERSIONS:
        errors.append("unrecognized version: %r (known: %s)" % (version, KNOWN_VERSIONS))

    models = data.get("models")
    if not isinstance(models, list):
        sys.stderr.write("error: registry must have a 'models' array\n")
        return 3

    seen_ids = set()
    for idx, m in enumerate(models):
        if not isinstance(m, dict):
            errors.append("models[%d] is not an object" % idx)
            continue
        label = m.get("id", "<index %d>" % idx)
        for field in REQUIRED_FIELDS:
            val = m.get(field)
            if not isinstance(val, str) or not val.strip():
                errors.append("model '%s' missing/empty required field: %s" % (label, field))
        mid = m.get("id")
        if isinstance(mid, str) and mid:
            if mid in seen_ids:
                errors.append("duplicate model id: %s" % mid)
            seen_ids.add(mid)

    if want_id is not None and want_id not in seen_ids:
        errors.append("model id not found: %s" % want_id)

    if errors:
        for e in errors:
            sys.stderr.write("error: %s\n" % e)
        return 3

    sys.stdout.write("ok: %d model(s)\n" % len(models))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
