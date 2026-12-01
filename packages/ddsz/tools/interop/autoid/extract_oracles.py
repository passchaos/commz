#!/usr/bin/env python3
"""Extract root TypeObjects/TypeInformation from CycloneDDS idlc C output."""
import pathlib
import re
import struct
import sys


def array(source, macro):
    body = re.search(r"#define " + macro + r" \(unsigned char \[\]\)\{(.*?)\n\}", source, re.S)
    if body is None:
        raise ValueError(f"missing {macro}")
    return bytes(int(value, 16) for value in re.findall(r"0x([0-9a-fA-F]{2})", body[1]))


def objects(mapping):
    pos = 0
    for _ in range(2):
        pos = (pos + 3) & ~3
        end = pos + 4 + struct.unpack_from("<I", mapping, pos)[0]
        pos += 4
        count = struct.unpack_from("<I", mapping, pos)[0]
        pos += 4
        for _ in range(count):
            identifier = mapping[pos:pos + 15]
            pos = (pos + 15 + 3) & ~3
            obj_end = pos + 4 + struct.unpack_from("<I", mapping, pos)[0]
            if obj_end > end:
                raise ValueError("TypeObject exceeds mapping sequence")
            yield identifier, mapping[pos:obj_end]
            pos = obj_end
        pos = end


source = pathlib.Path(sys.argv[1]).read_text()
out = pathlib.Path(sys.argv[2])
out.mkdir(parents=True, exist_ok=True)
for name in re.findall(r"#define TYPE_INFO_CDR_(\w+) \(", source):
    info = array(source, "TYPE_INFO_CDR_" + name)
    mapping = array(source, "TYPE_MAP_CDR_" + name)
    roots = dict(objects(mapping))
    # TypeInformation uses PL_CDR2 members 1 and 2, each containing the root
    # TypeIdentifierWithSize before any dependency identifiers.
    pos = 4
    for kind in ("minimal", "complete"):
        pos = (pos + 3) & ~3
        length = struct.unpack_from("<I", info, pos + 4)[0]
        identifier = info[pos + 16:pos + 31]
        (out / f"{name}.{kind}.bin").write_bytes(roots[identifier])
        pos += 8 + length
    (out / f"{name}.info.bin").write_bytes(info)
