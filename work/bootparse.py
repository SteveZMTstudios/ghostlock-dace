#!/usr/bin/env python3
"""Parse an Android boot image (header v0-v4) and extract payloads."""
import struct, sys, os, hashlib

MAGIC = b"ANDROID!"

def align(x, a):
    return (x + a - 1) // a * a

def detect(data, off, size):
    head = data[off:off + 8]
    sigs = {
        b"\x1f\x8b\x08": ("gzip", "gzip"),
        b"\x02\x21\x4c\x18": ("lz4-legacy", "lz4"),
        b"\x04\x22\x4d\x18": ("lz4-frame", "lz4"),
        b"\x28\xb5\x2f\xfd": ("zstd", "zstd"),
        b"\xfd\x37\x7a\x58\x5a": ("xz", "xz"),
        b"\x42\x5a\x68": ("bzip2", "bz2"),
        b"\x5d\x00\x00": ("lzma", "lzma"),
    }
    for m, (name, kind) in sigs.items():
        if head.startswith(m):
            return name, kind
    return "raw/none", None

def main(path):
    data = open(path, "rb").read()
    print(f"file={path} size={len(data)}")
    print(f"sha256={hashlib.sha256(data).hexdigest()}")
    if not data.startswith(MAGIC):
        print("NOT a boot image (magic mismatch)")
        return
    kernel_size, ramdisk_size, os_version, header_size = struct.unpack_from("<4I", data, 8)
    header_version = struct.unpack_from("<I", data, 40)[0]
    print(f"header_version={header_version} header_size={header_size}")
    print(f"kernel_size={kernel_size} ramdisk_size={ramdisk_size} os_version={os_version:#x}")
    cmdline = b""
    if header_version <= 2:
        page_size = struct.unpack_from("<I", data, 36)[0]
        extra = data[64 + 512:64 + 512 + 1024] if header_version >= 1 else b""
        cmdline = (data[64:64 + 512] + extra).split(b"\x00")[0]
        off_k = page_size
        off_r = align(off_k + kernel_size, page_size)
    else:
        page_size = 4096
        cmdline = data[44:44 + 1536].split(b"\x00")[0]
        off_k = page_size
        off_r = align(off_k + kernel_size, page_size)
    print(f"page_size={page_size} cmdline={cmdline.decode(errors='replace')!r}")
    print(f"kernel@{off_k:#x} ramdisk@{off_r:#x}")

    for name, off, size in (("kernel", off_k, kernel_size), ("ramdisk", off_r, ramdisk_size)):
        if size == 0:
            print(f"{name}: empty")
            continue
        comp, kind = detect(data, off, size)
        out = os.path.join(os.path.dirname(path), name + ".bin")
        open(out, "wb").write(data[off:off + size])
        print(f"{name}: {size} bytes -> {out} compression={comp} sha256={hashlib.sha256(data[off:off+size]).hexdigest()[:16]}")
        if name == "kernel":
            with open(os.path.join(os.path.dirname(path), "kernel.comp"), "w") as f:
                f.write(f"{kind or 'raw'} {off} {size}")

if __name__ == "__main__":
    main(sys.argv[1])
