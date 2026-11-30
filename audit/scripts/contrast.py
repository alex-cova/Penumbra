#!/usr/bin/env python3
"""WCAG 2.x contrast of every ThemeCatalog foreground against its palette background."""
import re
import sys

SOURCE = "Sources/Penumbra/TextView/Appearance/Palette/ThemeCatalog.swift"
FOREGROUNDS = ["text", "comment", "lineNumber", "keyword", "string", "number", "type", "function",
               "property", "constant", "variableBuiltin", "punctuation", "markupQuote", "invisibleCharacters"]


def luminance(rgb):
    def channel(c):
        c /= 255
        return c / 12.92 if c <= 0.03928 else ((c + 0.055) / 1.055) ** 2.4
    r, g, b = (rgb >> 16) & 0xFF, (rgb >> 8) & 0xFF, rgb & 0xFF
    return 0.2126 * channel(r) + 0.7152 * channel(g) + 0.0722 * channel(b)


def ratio(a, b):
    la, lb = sorted((luminance(a), luminance(b)), reverse=True)
    return (la + 0.05) / (lb + 0.05)


text = open(SOURCE).read()
blocks = re.findall(r"ThemePalette\((.*?)\n\s*\)", text, re.S)
failures = 0
for block in blocks:
    ident = re.search(r'id:\s*("?[\w-]+"?)', block).group(1).strip('"')
    values = {k: int(v, 16) for k, v in re.findall(r"(\w+):\s*0x([0-9A-Fa-f]{6})", block)}
    if "background" not in values:
        print(f"{ident:16} (not literal hex; skipped)")
        continue
    bg = values["background"]
    cells = []
    for key in FOREGROUNDS:
        if key not in values:
            continue
        r = ratio(values[key], bg)
        mark = "" if r >= 4.5 else (" <AA" if r >= 3 else " <3")
        if r < 4.5 and key not in ("invisibleCharacters",):
            failures += 1
        cells.append(f"{key}={r:.2f}{mark}")
    print(f"{ident:16} " + "  ".join(cells))
print(f"\nforegrounds below 4.5:1 (excluding invisibles): {failures}", file=sys.stderr)
