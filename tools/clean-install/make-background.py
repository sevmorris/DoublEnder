#!/usr/bin/env python3
"""Draw the clean installer's disk image background, at 1x and 2x.

The same gradient and ink as tools/dmg/make-background.py, with one line of
instruction under the installer's icon instead of an arrow. Like that file, it
keeps everything in the top ~300 pt of the window, since Finder's status and
path bars, when a Mac has them on, take the bottom ~70.

Eurostile is used when it is installed, as in the release images; without it,
Helvetica Neue, so the build never depends on a licensed font.

Usage:
    python3 tools/clean-install/make-background.py --out <dir>
writes <dir>/background.png and <dir>/background@2x.png.
"""
import argparse
import os
from PIL import Image, ImageDraw, ImageFont

W, H = 540, 380
GRAD_TOP = (244, 246, 249)
GRAD_BOTTOM = (210, 215, 225)
INK = (40, 45, 55)

# The icon is at (270, 140) in dmg-settings.py, 128 pt, with its label below.
CAPTION_XY = (270, 262)
CAPTION_SIZE = 19
CAPTION = "Double-click to install"

FONT_CANDIDATES = [
    ("~/Library/Fonts/Eurostile.otf", 0),
    ("/Library/Fonts/Eurostile.otf", 0),
    ("/System/Library/Fonts/HelveticaNeue.ttc", 0),
    ("/System/Library/Fonts/Helvetica.ttc", 0),
]


def font(px):
    for path, index in FONT_CANDIDATES:
        path = os.path.expanduser(path)
        if os.path.exists(path):
            return ImageFont.truetype(path, px, index=index)
    return ImageFont.load_default()


def build(scale):
    img = Image.new("RGB", (W * scale, H * scale))
    d = ImageDraw.Draw(img)
    span = H * scale - 1
    for y in range(H * scale):
        t = y / span
        d.line([(0, y), (W * scale, y)],
               fill=tuple(round(GRAD_TOP[i] + (GRAD_BOTTOM[i] - GRAD_TOP[i]) * t) for i in range(3)))
    f = font(CAPTION_SIZE * scale)
    tw = d.textlength(CAPTION, font=f)
    bbox = d.textbbox((0, 0), CAPTION, font=f)
    d.text((CAPTION_XY[0] * scale - tw / 2, CAPTION_XY[1] * scale - (bbox[1] + bbox[3]) / 2),
           CAPTION, font=f, fill=INK)
    return img


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)
    for scale, suffix in ((1, ""), (2, "@2x")):
        build(scale).save(os.path.join(a.out, f"background{suffix}.png"), optimize=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
