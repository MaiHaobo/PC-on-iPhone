#!/usr/bin/env python3
"""Minimal PlistBuddy-compatible helper for package.sh on Linux.

Supports the small subset package.sh uses:
    plist_helper.py print <plist> <key[:index]>
    plist_helper.py set   <plist> <key[:index]> <value>
    plist_helper.py add   <plist> <key[:index]> <value>

On macOS package.sh still prefers /usr/libexec/PlistBuddy; this script lets the
same packaging code run on ubuntu-latest when macOS runners are unavailable.
"""

import plistlib
import sys


def resolve(doc, path, create=False):
    parts = path.split(":")
    cur = doc
    for i, part in enumerate(parts):
        last = i == len(parts) - 1
        if part.isdigit():
            idx = int(part)
            if not isinstance(cur, list):
                raise KeyError(f"not an array: {path}")
            if idx >= len(cur):
                if not create or not last:
                    raise KeyError(f"index out of range: {path}")
                cur.append("")
            if last:
                return cur, idx
            cur = cur[idx]
        else:
            if not isinstance(cur, dict):
                raise KeyError(f"not a dictionary: {path}")
            if last:
                return cur, part
            if part not in cur and create:
                cur[part] = []
            cur = cur[part]
    raise KeyError(path)


def main():
    if len(sys.argv) < 4:
        print("usage: plist_helper.py print|set|add <plist> <key> [value]", file=sys.stderr)
        return 2
    op, filename, path = sys.argv[1], sys.argv[2], sys.argv[3]
    with open(filename, "rb") as f:
        doc = plistlib.load(f)
    container, key = resolve(doc, path, create=(op == "add"))
    if op == "print":
        value = container[key]
        if isinstance(value, bool):
            print("true" if value else "false")
        else:
            print(value)
        return 0
    if op in ("set", "add"):
        if op == "add" and key in container:
            return 0
        if len(sys.argv) < 5:
            print("missing value", file=sys.stderr)
            return 2
        container[key] = sys.argv[4]
        with open(filename, "wb") as f:
            plistlib.dump(doc, f, fmt=plistlib.FMT_XML)
        return 0
    print(f"unknown operation: {op}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
