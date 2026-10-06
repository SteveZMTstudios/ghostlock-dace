#!/usr/bin/env python3
"""Extract the exact Linux version string from a raw arm64 Image and compare
against a reference string (e.g. captured from /proc/version)."""
import sys, hashlib

img = sys.argv[1]
data = open(img, "rb").read()
i = data.find(b"Linux version 5.")
if i < 0:
    print("no version string found")
    sys.exit(1)
s = data[i:data.find(b"\x00", i)].decode(errors="replace")
print("IMAGE_VERSION: " + s)
print("image_sha256: " + hashlib.sha256(data).hexdigest())
print("image_size:   " + str(len(data)))

try:
    ref = open(sys.argv[2], encoding="utf-8", errors="replace").read().strip()
    print("DEVICE_VERSION: " + ref)
    print("IDENTICAL: " + str(s == ref))
except (IndexError, OSError):
    pass

# Also report the arm64 Image header fields (text_offset, image_size, flags)
import struct
magic = data[0x38:0x3c]
code0 = struct.unpack_from("<I", data, 0)[0]
text_off, image_size, flags = struct.unpack_from("<3Q", data, 8)
print(f"image_magic={magic!r} code0={code0:#x} text_offset={text_off:#x} image_size={image_size:#x} flags={flags:#x}")
print("pe_header_at_0x40: " + str(data[0x40:0x42] == b"PE"))
