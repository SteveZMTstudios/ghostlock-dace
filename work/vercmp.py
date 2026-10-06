#!/usr/bin/env python3
import hashlib, sys

img = open(sys.argv[1], "rb").read()
i = img.find(b"Linux version 5.")
a = img[i:img.find(b"\x00", i)]
b = open(sys.argv[2], "rb").read().strip()
print("image  len=%d sha256=%s" % (len(a), hashlib.sha256(a).hexdigest()))
print("device len=%d sha256=%s" % (len(b), hashlib.sha256(b).hexdigest()))
print("equal =", a == b)
if a != b:
    for n, (x, y) in enumerate(zip(a, b)):
        if x != y:
            print("first diff at %d: image=%r device=%r" % (n, a[n-8:n+8], b[n-8:n+8]))
            break
    else:
        print("common prefix identical; tail image=%r device=%r" % (a[len(b):], b[len(a):]))
print("image_tail=%r" % a[-40:])
print("device_tail=%r" % b[-40:])
