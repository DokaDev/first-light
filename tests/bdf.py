# SPDX-License-Identifier: GPL-2.0-or-later
"""Draw text from the BDF font. Deliberately shares no code with the probe's own drawing."""
import pathlib

FONT = pathlib.Path(__file__).resolve().parent.parent / "assets/font/spleen-8x16.bdf"
CELL_W, CELL_H = 8, 16


def load(path=FONT):
    glyphs, code, rows = {}, None, None
    for line in pathlib.Path(path).read_text(encoding="utf-8").splitlines():
        word, _, rest = line.strip().partition(" ")
        if word == "ENCODING":
            code = int(rest)
        elif word == "BBX" and rest != "8 16 0 -4":
            raise ValueError(f"unexpected glyph box {rest!r}")
        elif word == "BITMAP":
            rows = []
        elif word == "ENDCHAR":
            glyphs[code], rows = rows, None
        elif rows is not None:
            rows.append(int(word, 16))
    return glyphs


def ascii_art(text, glyphs):
    """One string of # and . per pixel row."""
    return ["".join(f"{glyphs[ord(c)][y]:08b}" for c in text).replace("0", ".").replace("1", "#")
            for y in range(CELL_H)]


def render(width, height, background, texts, glyphs):
    """RGB bytes of a screen; texts are (x, y, scale, colour, string)."""
    rows = [bytearray(background * width) for _ in range(height)]
    for x, y, scale, colour, text in texts:
        if x + len(text) * CELL_W * scale > width or y + CELL_H * scale > height:
            raise ValueError(f"text {text!r} does not fit on a {width}x{height} screen")
        for row, art in enumerate(ascii_art(text, glyphs)):
            line = b"".join((colour if cell == "#" else background) * scale for cell in art)
            for copy in range(scale):
                target = rows[y + row * scale + copy]
                target[x * 3:x * 3 + len(line)] = line
    return b"".join(rows)
