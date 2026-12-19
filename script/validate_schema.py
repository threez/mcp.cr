#!/usr/bin/env python3.11
"""Validate recorded server messages against the official MCP JSON schemas.

usage: validate_schema.py RECORDING.jsonl SCHEMA_DIR

Each line of the recording is {"version", "kind", "def", "message"}; kind is
result, error, notification or request. Results are checked against the named
result definition, everything else against the envelope definitions of that
revision.
"""
import json
import sys
from pathlib import Path

from jsonschema import Draft7Validator, Draft202012Validator
from referencing import Registry, Resource


def load(schema_dir: Path, version: str):
    doc = json.loads((schema_dir / version / "schema.json").read_text())
    defs_key = "$defs" if "$defs" in doc else "definitions"
    cls = Draft202012Validator if defs_key == "$defs" else Draft7Validator
    uri = f"urn:mcp:{version}"
    doc = dict(doc, **{"$id": uri})
    registry = Registry().with_resource(uri, Resource.from_contents(doc))

    def validator(name: str):
        if name not in doc[defs_key]:
            raise KeyError(f"{version}: no definition {name}")
        return cls({"$ref": f"{uri}#/{defs_key}/{name}"}, registry=registry)

    return doc[defs_key], validator


def first(defs, *names):
    for n in names:
        if n in defs:
            return n
    raise KeyError(names)


def main() -> int:
    recording, schema_dir = Path(sys.argv[1]), Path(sys.argv[2])
    cache = {}
    failures = 0
    counts = {}
    for lineno, line in enumerate(recording.read_text().splitlines(), 1):
        entry = json.loads(line)
        version = entry["version"]
        if version not in cache:
            cache[version] = load(schema_dir, version)
        defs, validator = cache[version]
        msg = entry["message"]
        kind = entry["kind"]
        if kind == "result":
            name, instance = entry["def"], msg["result"]
            if name == "InputRequiredResult" and name not in defs:
                raise SystemExit(f"line {lineno}: {version} has no MRTR but server sent input_required")
        elif kind == "error":
            name, instance = first(defs, "JSONRPCErrorResponse", "JSONRPCError"), msg
        elif kind == "notification":
            name, instance = "ServerNotification", msg
        else:
            name, instance = "ServerRequest", msg
        errors = sorted(validator(name).iter_errors(instance), key=lambda e: list(e.path))
        counts[(version, kind)] = counts.get((version, kind), 0) + 1
        if errors:
            failures += 1
            print(f"line {lineno}: {version} {name} INVALID")
            for e in errors[:5]:
                print(f"   at {'/'.join(map(str, e.path)) or '<root>'}: {e.message[:300]}")
            print(f"   message: {json.dumps(msg)[:400]}")
    for (version, kind), n in sorted(counts.items()):
        print(f"{version:<12} {kind:<13} {n:>3} checked")
    print("FAIL" if failures else "OK", f"({failures} invalid)")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
