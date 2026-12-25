#!/usr/bin/env python3
"""Print the load-command / signature / plist structure of an IPA for launch-crash triage.

Usage: python3 scripts/diagnose_ipa.py path/to/PC-on-iPhone.ipa
"""

import plistlib
import struct
import sys
import zipfile

LC_LOAD_DYLIB = 0xC
LC_ID_DYLIB = 0xD
LC_LOAD_WEAK_DYLIB = 0x80000018
LC_RPATH = 0x8000001C
LC_CODE_SIGNATURE = 0x1D
LC_BUILD_VERSION = 0x32

CMD_NAMES = {
    LC_LOAD_DYLIB: "LC_LOAD_DYLIB",
    LC_ID_DYLIB: "LC_ID_DYLIB",
    LC_LOAD_WEAK_DYLIB: "LC_LOAD_WEAK_DYLIB",
    LC_RPATH: "LC_RPATH",
    LC_CODE_SIGNATURE: "LC_CODE_SIGNATURE",
    LC_BUILD_VERSION: "LC_BUILD_VERSION",
}


def lc_str(data, off, rel):
    start = off + rel
    end = data.find(b"\0", start)
    return data[start:end].decode("utf-8", "replace")


def macho_info(data):
    magic, cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags, reserved = struct.unpack_from("<8I", data, 0)
    if magic != 0xFEEDFACF:
        return {"error": f"not arm64 Mach-O (magic={magic:#x})"}
    out = {"filetype": filetype, "flags": flags, "dylibs": [], "rpaths": [], "signature": None, "id": None}
    off = 32
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd in (LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_ID_DYLIB):
            name = lc_str(data, off, 24)
            target = out["dylibs"] if cmd != LC_ID_DYLIB else None
            if target is not None:
                target.append(name)
            else:
                out["id"] = name
        elif cmd == LC_RPATH:
            out["rpaths"].append(lc_str(data, off, 12))
        elif cmd == LC_CODE_SIGNATURE:
            dataoff, datasize = struct.unpack_from("<II", data, off + 8)
            out["signature"] = (dataoff, datasize)
        elif cmd == LC_BUILD_VERSION:
            platform, minos, sdk, ntools = struct.unpack_from("<IIII", data, off + 8)
            out["build_version"] = (platform, minos >> 16, sdk >> 16)
        off += cmdsize
    return out


def main(path):
    with zipfile.ZipFile(path) as z:
        names = set(z.namelist())
        app = "Payload/UTM.app"
        for label, rel in [
            ("APP binary", f"{app}/UTM"),
            ("StikJIT", f"{app}/Frameworks/StikJIT.framework/StikJIT"),
            ("JITHelper", f"{app}/PlugIns/JITHelper.appex/JITHelper"),
        ]:
            if rel not in names:
                print(f"[{label}] MISSING: {rel}")
                continue
            with z.open(rel) as f:
                data = f.read(256 * 1024)
            info = macho_info(data)
            print(f"[{label}] {rel}")
            print(f"  id={info.get('id')} filetype={info.get('filetype')} flags={info.get('flags'):#x}" if "id" in info else f"  {info}")
            print(f"  code_signature={info.get('signature')} build_version={info.get('build_version')}")
            print(f"  rpaths={info.get('rpaths')}")
            for d in info.get("dylibs", []):
                note = ""
                if d.startswith(("/Users/", "/home/", "/private/")):
                    note = " ABSOLUTE-BUILD-PATH-BUG"
                elif d.startswith("@rpath/"):
                    tail = d[len("@rpath/"):]
                    note = " OK" if f"{app}/Frameworks/{tail}" in names else " NOT-IN-FRAMEWORKS"
                print(f"    dylib: {d}{note}")

        iconv = f"{app}/Frameworks/iconv.2.framework/iconv.2"
        if iconv in names:
            with z.open(iconv) as f:
                print(f"[iconv.2 LC_ID_DYLIB] {macho_info(f.read(64 * 1024)).get('id')}")

        for label, rel in [
            ("APP Info.plist", f"{app}/Info.plist"),
            ("StikJIT Info.plist", f"{app}/Frameworks/StikJIT.framework/Info.plist"),
            ("JITHelper Info.plist", f"{app}/PlugIns/JITHelper.appex/Info.plist"),
        ]:
            if rel not in names:
                print(f"[{label}] MISSING")
                continue
            p = plistlib.loads(z.read(rel))
            keys = ["CFBundleIdentifier", "CFBundleExecutable", "CFBundlePackageType", "MinimumOSVersion",
                    "BGTaskSchedulerPermittedIdentifiers", "NSBonjourServices", "NSExtension"]
            print(f"[{label}] " + ", ".join(f"{k}={p[k]}" for k in keys if k in p))

        for label, rel in [
            ("APP CodeResources", f"{app}/_CodeSignature/CodeResources"),
            ("StikJIT CodeResources", f"{app}/Frameworks/StikJIT.framework/_CodeSignature/CodeResources"),
            ("JITHelper CodeResources", f"{app}/PlugIns/JITHelper.appex/_CodeSignature/CodeResources"),
        ]:
            if rel not in names:
                print(f"[{label}] MISSING")
                continue
            cr = plistlib.loads(z.read(rel))
            print(f"[{label}] files={len(cr.get('files', {}))} rules2={len(cr.get('rules2', {}))}")
            print(f"  files keys: {sorted(cr.get('files', {}))[:12]}")


if __name__ == "__main__":
    main(sys.argv[1])
