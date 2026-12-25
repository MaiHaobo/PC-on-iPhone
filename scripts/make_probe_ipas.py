#!/usr/bin/env python3
"""Build launch-crash bisection IPAs by stripping embedded JIT components.

Usage: python3 scripts/make_probe_ipas.py path/to/PC-on-iPhone.ipa out_dir

Produces:
  PC-on-iPhone-probe-noappex.ipa  - standard IPA without PlugIns/JITHelper.appex
  PC-on-iPhone-probe-nojit.ipa    - standard IPA without the helper or StikJIT.framework

The main app's signature is a bare ldid CodeDirectory over its own Mach-O
(no _CodeSignature/CodeResources in the app bundle), so removing nested
bundles does not invalidate it.
"""

import os
import sys
import zipfile

APPEX = "Payload/UTM.app/PlugIns/JITHelper.appex/"
STIKJIT = "Payload/UTM.app/Frameworks/StikJIT.framework/"

VARIANTS = {
    "PC-on-iPhone-probe-noappex.ipa": (APPEX,),
    "PC-on-iPhone-probe-nojit.ipa": (APPEX, STIKJIT),
}


def derive(src, dst, prefixes):
    removed = 0
    with zipfile.ZipFile(src, "r") as zin, zipfile.ZipFile(dst, "w") as zout:
        for item in zin.infolist():
            if any(item.filename.startswith(p) for p in prefixes):
                removed += 1
                continue
            data = zin.read(item.filename)
            out_item = zipfile.ZipInfo(item.filename, date_time=item.date_time)
            out_item.compress_type = item.compress_type
            out_item.external_attr = item.external_attr
            out_item.create_system = item.create_system
            zout.writestr(out_item, data)
    print(f"{os.path.basename(dst)}: removed {removed} entries")


def main(src, out_dir):
    os.makedirs(out_dir, exist_ok=True)
    for name, prefixes in VARIANTS.items():
        derive(src, os.path.join(out_dir, name), prefixes)


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
