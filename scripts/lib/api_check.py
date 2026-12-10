#!/usr/bin/env python3
"""Checks dam's machine output against schemas/api (docs/automation.md).

Usage: api_check.py SCHEMA_DIR [--result-last] < output

Every line of stdin must be a JSON object that validates against
event.schema.json (schema "dam.event/v1") or result.schema.json (schema
"dam.result/v1"). With --result-last, the last line must be the one result and
every other line an event, with seq 1, 2, 3, ... Exit 0 when all is well, 1
otherwise (each problem on stderr).

A small validator for the keywords the schemas use (type, required,
properties, additionalProperties, items, enum, const, minimum, pattern, allOf,
if/then, $ref to #/$defs), so the check needs nothing beyond Python 3.9.
"""
import json
import re
import sys

TYPES = {
    "object": dict,
    "array": list,
    "string": str,
    "boolean": bool,
    "null": type(None),
}


def is_type(v, t):
    if t == "integer":
        return isinstance(v, int) and not isinstance(v, bool)
    if t == "number":
        return isinstance(v, (int, float)) and not isinstance(v, bool)
    return isinstance(v, TYPES[t])


def check(v, s, root, path, errs):
    if s is True or s == {}:
        return
    if "$ref" in s:
        ref = s["$ref"]
        assert ref.startswith("#/$defs/"), ref
        check(v, root["$defs"][ref[len("#/$defs/"):]], root, path, errs)
    if "type" in s and not is_type(v, s["type"]):
        errs.append(f"{path}: want {s['type']}, got {json.dumps(v)[:80]}")
        return
    if "const" in s and v != s["const"]:
        errs.append(f"{path}: want {s['const']!r}, got {v!r}")
    if "enum" in s and v not in s["enum"]:
        errs.append(f"{path}: {v!r} not in {s['enum']}")
    if "minimum" in s and is_type(v, "number") and v < s["minimum"]:
        errs.append(f"{path}: {v} < {s['minimum']}")
    if "pattern" in s and isinstance(v, str) and not re.search(s["pattern"], v):
        errs.append(f"{path}: {v!r} does not match {s['pattern']}")
    if isinstance(v, dict):
        for k in s.get("required", []):
            if k not in v:
                errs.append(f"{path}: missing {k!r}")
        props = s.get("properties", {})
        for k, sub in props.items():
            if k in v:
                check(v[k], sub, root, f"{path}.{k}", errs)
        if s.get("additionalProperties") is False:
            for k in v:
                if k not in props:
                    errs.append(f"{path}: unexpected {k!r}")
    if isinstance(v, list) and "items" in s:
        for i, x in enumerate(v):
            check(x, s["items"], root, f"{path}[{i}]", errs)
    for sub in s.get("allOf", []):
        check(v, sub, root, path, errs)
    if "if" in s:
        probe = []
        check(v, s["if"], root, path, probe)
        if not probe and "then" in s:
            check(v, s["then"], root, path, errs)


def main():
    schema_dir = sys.argv[1]
    result_last = "--result-last" in sys.argv[2:]
    schemas = {}
    for name in ("result", "event"):
        with open(f"{schema_dir}/{name}.schema.json") as f:
            schemas[f"dam.{name}/v1"] = json.load(f)
    lines = [ln for ln in sys.stdin.read().split("\n") if ln.strip()]
    errs = []
    if not lines:
        errs.append("no output")
    seq = 0
    for n, ln in enumerate(lines, 1):
        try:
            v = json.loads(ln)
        except ValueError as e:
            errs.append(f"line {n}: not JSON ({e}): {ln[:120]}")
            continue
        sch = schemas.get(v.get("schema") if isinstance(v, dict) else None)
        if sch is None:
            errs.append(f"line {n}: no known schema: {ln[:120]}")
            continue
        line_errs = []
        check(v, sch, sch, "$", line_errs)
        errs += [f"line {n}: {e}" for e in line_errs]
        if result_last:
            last = n == len(lines)
            if last != (v["schema"] == "dam.result/v1"):
                errs.append(f"line {n}: the result must be the last line, and only it")
            if v["schema"] == "dam.event/v1":
                seq += 1
                if v.get("seq") != seq:
                    errs.append(f"line {n}: seq {v.get('seq')}, want {seq}")
    for e in errs:
        print(e, file=sys.stderr)
    sys.exit(1 if errs else 0)


if __name__ == "__main__":
    main()
