#!/usr/bin/env python3
"""Replace build-machine absolute dylib paths in a Mach-O with @rpath equivalents.

libpoi_rppairing.a's linker flags (-liconv) can make ld64 record the absolute
sysroot path of libiconv.2.dylib in LC_LOAD_DYLIB, e.g.
  /Users/runner/work/.../sysroot-iOS-arm64/lib/libiconv.2.dylib
which of course does not exist on a device. This rewrites those load commands
in place (the replacement is always shorter than the absolute path) to the
embedded framework already shipped in Payload/UTM.app/Frameworks.
"""

import os
import struct
import sys

LC_LOAD_DYLIB = 0xC
LC_LOAD_WEAK_DYLIB = 0x80000018


def embedded_frameworks(frameworks_dir):
    """Map basename (e.g. 'iconv.2') to '@rpath/iconv.2.framework/iconv.2'."""
    out = {}
    if not os.path.isdir(frameworks_dir):
        return out
    for entry in os.listdir(frameworks_dir):
        if not entry.endswith(".framework"):
            continue
        stem = entry[: -len(".framework")]
        exe = os.path.join(frameworks_dir, entry, stem)
        if os.path.isfile(exe):
            out[stem] = f"@rpath/{entry}/{stem}"
    return out


def main(binary, frameworks_dir):
    data = bytearray(open(binary, "rb").read())
    magic = struct.unpack_from("<I", data, 0)[0]
    if magic != 0xFEEDFACF:
        print(f"fix_dylib_paths: {binary} is not arm64 Mach-O; skipping")
        return 0
    ncmds = struct.unpack_from("<I", data, 16)[0]
    frameworks = embedded_frameworks(frameworks_dir)
    off = 32
    changed = 0
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd in (LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB):
            rel = struct.unpack_from("<I", data, off + 8)[0]
            start = off + rel
            end = data.find(b"\0", start)
            old = data[start:end].decode("utf-8", "replace")
            if old.startswith(("/Users/", "/home/", "/private/")):
                base = os.path.basename(old)
                stem = base
                if stem.startswith("lib"):
                    stem = stem[3:]
                if stem.endswith(".dylib"):
                    stem = stem[: -len(".dylib")]
                replacement = frameworks.get(stem)
                if replacement is None:
                    print(f"error: no embedded framework for absolute dylib {old}", file=sys.stderr)
                    return 1
                if len(replacement) > len(old):
                    print(f"error: replacement too long for {old}", file=sys.stderr)
                    return 1
                buf = replacement.encode("utf-8") + b"\0" * (len(old) - len(replacement))
                data[start : start + len(old)] = buf
                print(f"  fix dylib: {old} -> {replacement}")
                changed += 1
        off += cmdsize
    if changed:
        with open(binary, "wb") as f:
            f.write(data)
    print(f"fix_dylib_paths: {changed} path(s) rewritten")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], sys.argv[2]))
