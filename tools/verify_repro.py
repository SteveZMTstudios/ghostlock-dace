#!/usr/bin/env python3
"""Compare two APKs by ZIP entry contents, ignoring the APK Signature Block.

F-Droid's reproducible-build checks do the same thing: the signature block
(v2/v3 signing block plus META-INF/*.SF, *.RSA, MANIFEST.MF from v1 signing)
differs between builds because it is produced by whatever key signs the APK,
and the salt in the v2 verity digest is random per signing.  Everything else
in the APK is expected to be identical.

Usage:
    python3 verify_repro.py <apk-a> <apk-b>

Exit code 0 if all entry names and contents match; 1 otherwise.
"""

import hashlib
import sys
import zipfile

SIG_PREFIXES = (
    "META-INF/MANIFEST.MF",
    "META-INF/CERT.",
    "META-INF/*.SF",
    "META-INF/*.RSA",
    "META-INF/*.DSA",
    "META-INF/*.EC",
)


def is_signature_entry(name):
    if name == "META-INF/MANIFEST.MF":
        return True
    if name.startswith("META-INF/") and name.rsplit(".", 1)[-1] in ("SF", "RSA", "DSA", "EC"):
        return True
    return False


def digest_entries(path):
    with zipfile.ZipFile(path) as z:
        out = {}
        for info in z.infolist():
            if is_signature_entry(info.filename):
                continue
            out[info.filename] = hashlib.sha256(z.read(info.filename)).hexdigest()
        return out


def main():
    if len(sys.argv) != 3:
        print(__doc__)
        return 2
    a, b = digest_entries(sys.argv[1]), digest_entries(sys.argv[2])
    only_a = sorted(set(a) - set(b))
    only_b = sorted(set(b) - set(a))
    diff = sorted(k for k in set(a) & set(b) if a[k] != b[k])
    print(f"{sys.argv[1]}: {len(a)} entries")
    print(f"{sys.argv[2]}: {len(b)} entries")
    if only_a:
        print(f"  only in first:  {only_a[:20]}")
    if only_b:
        print(f"  only in second: {only_b[:20]}")
    for k in diff:
        print(f"  differs: {k}")
    if only_a or only_b or diff:
        print("APK entry contents differ")
        return 1
    print("OK: all entry names and contents match (signature block ignored)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
