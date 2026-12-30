#!/usr/bin/env python3
"""High quality sixel encoder: up to 1024 colours instead of the usual 256.

    sixel_encode.py [--upscale] [--center] IMAGE COLUMNS ROWS    (needs a tty)

The image is cut into four strips, each with its own 256-colour palette in its
own registers. 1024 registers is the most tmux keeps. Needs Pillow and numpy.
"""
import fcntl
import json
import os
import re
import struct
import sys
import termios

import numpy as np
from PIL import Image, ImageOps

STRIPS = 4


def cell_size():
    """Width and height of a character cell in pixels, or None."""
    for fd in (1, 0, 2):
        try:
            rows, cols, xpix, ypix = struct.unpack(
                "HHHH", fcntl.ioctl(fd, termios.TIOCGWINSZ, b"\0" * 8))
        except OSError:
            continue
        if rows and cols and xpix and ypix:
            return xpix // cols, ypix // rows
    return None


# Shorter runs would compress a little too, but cost more time than they save.
_RUN = re.compile(rb"\?{9,}|([^?])\1{15,}")


def _run_length(match):
    return b"!%d%c" % (len(match[0]), match[0][0])


def _strip(image, index):
    """Sixel rows for one strip, using registers index * 256 and up."""
    palette = image.quantize(256, method=Image.Quantize.FASTOCTREE)
    pixels = np.asarray(image.quantize(palette=palette, dither=Image.Dither.FLOYDSTEINBERG))
    rgb = palette.getpalette()
    first = index * 256
    out = [b"#%d;2;%d;%d;%d" % (first + n, *(round(v * 100 / 255) for v in rgb[n * 3:n * 3 + 3]))
           for n in range(len(rgb) // 3)]
    width = pixels.shape[1]
    columns = np.arange(width)
    for top in range(0, pixels.shape[0], 6):
        # masks[colour, column]: which of the six pixels have that colour
        masks = np.zeros((256, width), np.uint8)
        for bit, row in enumerate(pixels[top:top + 6]):
            masks[row, columns] |= 1 << bit
        lines = []
        for colour in np.flatnonzero(masks.any(axis=1)):
            line = (masks[colour] + 63).tobytes().rstrip(b"?")
            lines.append(b"#%d" % (first + colour) + _RUN.sub(_run_length, line))
        out.append(b"$".join(lines) + b"-")
    return b"".join(out)


def encode(path, max_width, max_height, upscale=False):
    """Return (sixel data, width, height) for the image fitted into the given pixels."""
    with Image.open(path) as image:
        image.draft("RGB", (max_width * 5 // 4, max_height * 5 // 4))  # fast JPEG decoding
        image = ImageOps.exif_transpose(image)
        if image.mode != "RGB":
            image = image.convert("RGBA")
            flat = Image.new("RGBA", image.size, "black")
            image = Image.alpha_composite(flat, image).convert("RGB")
    scale = min(max_width / image.width, max_height / image.height)
    if scale < 1 or upscale:
        size = max(1, round(image.width * scale)), max(1, round(image.height * scale))
        image = image.resize(size, Image.Resampling.LANCZOS, reducing_gap=3)
    width, height = image.size
    step = max(6, -(-height // (STRIPS * 6)) * 6)  # sixel rows are 6 pixels high
    parts = [image.crop((0, top, width, min(top + step, height)))
             for top in range(0, height, step)]
    bodies = [_strip(part, index) for index, part in enumerate(parts)]
    data = b'\x1bP0;1;0q"1;1;%d;%d' % (width, height) + b"".join(bodies) + b"\x1b\\"
    return data, width, height


def worker():
    """Serve requests on stdin (JSON lines: path, width, height in pixels). Each
    answer is a line with the data's length, 0 for failure, then the data."""
    os.nice(5)
    for line in sys.stdin:
        try:
            data = encode(*json.loads(line))[0]
        except Exception:  # pylint: disable=broad-except
            data = b""
        sys.stdout.buffer.write(b"%d\n" % len(data) + data)
        sys.stdout.buffer.flush()


def main():
    if sys.argv[1:] == ["--worker"]:
        worker()
        return
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    cell = cell_size()
    if len(args) != 3 or not cell:
        sys.exit(__doc__ if len(args) != 3 else "terminal does not report its pixel size")
    cols, rows = int(args[1]), int(args[2])
    data, width, height = encode(args[0], cols * cell[0], rows * cell[1],
                                 "--upscale" in sys.argv)
    if "--center" in sys.argv:
        top = (rows - -(-height // cell[1])) // 2
        left = (cols - -(-width // cell[0])) // 2
        data = b"\x1b[%d;%dH" % (top + 1, left + 1) + data
    sys.stdout.buffer.write(data)


if __name__ == "__main__":
    main()
