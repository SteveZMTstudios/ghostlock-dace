#!/usr/bin/env python3
"""Locate the one-tap chip on the watch SCREENSHOT and print "x y" to tap.

WHY THIS EXISTS
---------------
The uiautomator route is unreliable here: the device has ~1.8 GB RAM and the app
itself is ~200 MB, so `uiautomator dump` is routinely OOM-killed ("Killed").
A screenshot is far lighter and deterministic, and the primary CTA is painted
with a KNOWN, UNIQUE colour:

    MainActivity.kt line 753:  ChipDefaults.chipColors(backgroundColor = Color(0xFF1976D2))
      -> the one-tap chip is BLUE #1976D2, full width.
    "打开 Magisk"      = #388E3C green
    "运行中… 点此看日志" = #F57C00 orange
    "取消武装"          = #D32F2F red
    "武装 + 重启"       = secondary (grey)
So a horizontal band of #1976D2, ~60 px tall and >=300 px wide, is THE chip and
nothing else.  We return the centre of the largest such band.

Input: a raw screencap on fd 0 (adb exec-out screencap), RGBA_8888, 12- or
16-byte header (w,h,format[,colorspace]).
"""
import sys

TARGET = (0x19, 0x76, 0xD2)
TOL = 26

def main():
    d = sys.stdin.buffer.read()
    if len(d) < 16:
        print("ERR short %d" % len(d)); return 2
    w = int.from_bytes(d[0:4], "little")
    h = int.from_bytes(d[4:8], "little")
    if not (100 <= w <= 2000 and 100 <= h <= 2000):
        print("ERR bad w,h=%d,%d" % (w, h)); return 2
    # 12-byte header (w,h,format) or 16-byte (…,colorspace)
    off = 12 if len(d) >= 12 + w * h * 4 else 16
    if len(d) < off + w * h * 4:
        off = 12
    if len(d) < off + w * h * 4:
        print("ERR size %d != %d" % (len(d), off + w * h * 4)); return 2
    px = d[off:off + w * h * 4]

    # row -> count of target-coloured pixels, and sum of x for those pixels.
    # SAMPLED every 2nd pixel in x and y: the chip is a >=300px-wide solid band,
    # so half resolution still finds it, and this is called several times per
    # attempt (a full 466x466 Python scan cost seconds and throttled the loop).
    tr, tg, tb = TARGET
    rows = []
    for y in range(0, h, 2):
        base = y * w * 4
        cnt = 0; sx = 0
        for x in range(0, w, 2):
            i = base + x * 4
            r = px[i]; g = px[i + 1]; b = px[i + 2]
            if tr - TOL <= r <= tr + TOL and tg - TOL <= g <= tg + TOL and tb - TOL <= b <= tb + TOL:
                cnt += 1; sx += x
        rows.append((y, cnt, sx))

    # the chip band = longest run of rows with a wide blue presence.
    # Sampling halves the width, so a full-width chip now shows ~116 hits/row.
    best = None; cur = None
    for y, cnt, sx in rows:
        if cnt >= 100:
            if cur is None: cur = [y, y, 0, 0]      # y0,y1,sumcnt,sumsx
            cur[1] = y; cur[2] += cnt; cur[3] += sx
        else:
            if cur is not None:
                hgt = cur[1] - cur[0] + 1
                if best is None or hgt > best[0]:
                    best = (hgt, cur[:])
                cur = None
    if cur is not None:
        hgt = cur[1] - cur[0] + 1
        if best is None or hgt > best[0]:
            best = (hgt, cur[:])

    if best is None:
        print("NONE %dx%d" % (w, h)); return 1
    hgt, (y0, y1, sc, ssx) = best
    cy = (y0 + y1) // 2
    cx = ssx // sc if sc else w // 2
    print("%d %d  band=[%d..%d] h=%d cx=%d" % (cx, cy, y0, y1, hgt, cx))
    return 0

if __name__ == "__main__":
    sys.exit(main())
