#!/usr/bin/env python3
"""Draws the placeholder app icon (finding 111) into Apple/App/Assets.xcassets/AppIcon.appiconset.

Pure Python (zlib only), so it runs anywhere. The design follows the macOS icon grid: a 1024 px canvas
with an 824 px rounded-square body (corner radius 185) centred on it, leaving the grid's margin for the
system shadow. It shows a drive connected to a line below it, like the menu bar glyph: original artwork,
resembling neither Seafile's logo nor Apple's. Placeholder until final art (an Icon Composer .icon with
light, dark, clear and tinted variants) replaces it.

Usage: scripts/make-placeholder-icon.py [OUTPUT_DIR]
"""
import json, os, struct, sys, zlib

S = 1024
SS = 2  # supersampling per axis


def rrect(x, y, x0, y0, x1, y1, r):
    """Inside a rounded rectangle?"""
    if x < x0 or x > x1 or y < y0 or y > y1:
        return False
    cx = min(max(x, x0 + r), x1 - r)
    cy = min(max(y, y0 + r), y1 - r)
    return (x - cx) ** 2 + (y - cy) ** 2 <= r * r


def lerp(a, b, t):
    return tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3))


TOP, BOTTOM = (22, 132, 140), (24, 70, 150)   # teal to blue
FG = (255, 255, 255)
DOT = (94, 214, 160)


def pixel(x, y):
    """RGBA at canvas point (x, y), y down."""
    if not rrect(x, y, 100, 100, 924, 924, 185):
        return (0, 0, 0, 0)
    c = lerp(TOP, BOTTOM, (y - 100) / 824)
    # the drive: a rounded slab
    if rrect(x, y, 262, 330, 762, 560, 70):
        if (x - 680) ** 2 + (y - 445) ** 2 <= 30 ** 2:
            return DOT + (255,)
        if rrect(x, y, 312, 430, 560, 460, 15):  # a slot
            return lerp(c, FG, 0.35) + (255,)
        return FG + (255,)
    # the connector and the line below
    if 492 <= x <= 532 and 560 <= y <= 700:
        return FG + (255,)
    if rrect(x, y, 232, 690, 792, 730, 20):
        return FG + (255,)
    if (x - 512) ** 2 + (y - 710) ** 2 <= 44 ** 2:
        return FG + (255,)
    return c + (255,)


def render():
    img = [[(0, 0, 0, 0)] * S for _ in range(S)]
    for py in range(S):
        row = img[py]
        for px in range(S):
            acc = [0, 0, 0, 0]
            for sy in range(SS):
                for sx in range(SS):
                    p = pixel(px + (sx + 0.5) / SS, py + (sy + 0.5) / SS)
                    a = p[3]
                    acc[0] += p[0] * a; acc[1] += p[1] * a; acc[2] += p[2] * a; acc[3] += a
            n = SS * SS
            a = acc[3]
            row[px] = (acc[0] // a, acc[1] // a, acc[2] // a, a // n) if a else (0, 0, 0, 0)
    return img


def downsample(img, size):
    f = S // size
    out = []
    for y in range(size):
        row = []
        for x in range(size):
            acc = [0, 0, 0, 0]
            for yy in range(y * f, y * f + f):
                for xx in range(x * f, x * f + f):
                    p = img[yy][xx]
                    acc[0] += p[0] * p[3]; acc[1] += p[1] * p[3]; acc[2] += p[2] * p[3]; acc[3] += p[3]
            a = acc[3]
            row.append((acc[0] // a, acc[1] // a, acc[2] // a, a // (f * f)) if a else (0, 0, 0, 0))
        out.append(row)
    return out


def png(img, path):
    h, w = len(img), len(img[0])
    raw = b"".join(b"\x00" + bytes(c for p in row for c in p) for row in img)
    def chunk(t, d):
        return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xFFFFFFFF)
    data = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)) \
        + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(data)


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    out = sys.argv[1] if len(sys.argv) > 1 else os.path.join(here, "..", "Apple", "App", "Assets.xcassets", "AppIcon.appiconset")
    os.makedirs(out, exist_ok=True)
    big = render()
    images = []
    for pt in (16, 32, 128, 256, 512):
        for scale in (1, 2):
            px = pt * scale
            name = f"icon_{pt}x{pt}{'@2x' if scale == 2 else ''}.png"
            png(big if px == S else downsample(big, px), os.path.join(out, name))
            images.append({"idiom": "mac", "size": f"{pt}x{pt}", "scale": f"{scale}x", "filename": name})
    with open(os.path.join(out, "Contents.json"), "w") as f:
        json.dump({"images": images, "info": {"author": "xcode", "version": 1}}, f, indent=2)
        f.write("\n")
    with open(os.path.join(out, "..", "Contents.json"), "w") as f:
        json.dump({"info": {"author": "xcode", "version": 1}}, f, indent=2)
        f.write("\n")


if __name__ == "__main__":
    main()
