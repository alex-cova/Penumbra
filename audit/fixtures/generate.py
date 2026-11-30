#!/usr/bin/env python3
"""Generates the audit fixtures. Deterministic: same bytes every run."""
import os
import random

HERE = os.path.dirname(os.path.abspath(__file__))
random.seed(42)


def java_class(i: int) -> str:
    return (
        f"package com.example.audit.p{i % 97};\n\n"
        f"import java.util.*;\n\n"
        f"/** Class {i}: generated for the editor audit. */\n"
        f"public final class Generated{i} implements Comparable<Generated{i}> {{\n"
        f"    private final Map<String, List<Integer>> values = new HashMap<>();\n"
        f"    private int counter = {i};\n\n"
        f"    public int compute(int x, String label) {{\n"
        f"        // accumulate a few things\n"
        f"        int total = 0;\n"
        f"        for (int k = 0; k < x; k++) {{\n"
        f"            if (k % 3 == 0 && label != null) {{\n"
        f"                total += label.length() * k;\n"
        f"            }} else {{\n"
        f"                total -= k;\n"
        f"            }}\n"
        f"        }}\n"
        f"        values.computeIfAbsent(\"key{i}\", unused -> new ArrayList<>()).add(total);\n"
        f"        return total + counter;\n"
        f"    }}\n\n"
        f"    @Override\n"
        f"    public int compareTo(Generated{i} other) {{\n"
        f"        return Integer.compare(counter, other.counter);\n"
        f"    }}\n"
        f"}}\n\n"
    )


def write_10mb_java():
    path = os.path.join(HERE, "large_10mb.java")
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        size, i = 0, 0
        while size < 10 * 1024 * 1024:
            chunk = java_class(i)
            f.write(chunk)
            size += len(chunk.encode())
            i += 1


def write_100k_lines():
    path = os.path.join(HERE, "lines_100k.java")
    lines, i = [], 0
    while len(lines) < 100_000:
        lines.extend(java_class(i).splitlines())
        i += 1
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(lines[:100_000]) + "\n")


def write_1mb_line():
    # Minified JSON on one line, ~1 MiB, then a trailing newline.
    path = os.path.join(HERE, "one_line_1mb.json")
    parts, size, i = [], 0, 0
    while size < 1024 * 1024:
        item = '{"id":%d,"name":"item%d","tags":["a","b","c"],"v":%f}' % (i, i, random.random())
        parts.append(item)
        size += len(item) + 1
        i += 1
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write("[" + ",".join(parts) + "]\n")


def write_emoji():
    path = os.path.join(HERE, "emoji_combining.txt")
    samples = [
        "\U0001F468\u200D\U0001F469\u200D\U0001F467",  # family ZWJ
        "\U0001F1EF\U0001F1F5\U0001F1FA\U0001F1F8",  # flags JP US
        "e\u0301 a\u0308 o\u0302\u0323 Z\u0335\u0321\u0358\u0337",  # combining marks
        "\U0001F44D\U0001F3FD",  # skin tone
        "\u0645\u0631\u062D\u0628\u0627 \u0628\u0627\u0644\u0639\u0627\u0644\u0645",  # Arabic RTL
        "\u05E9\u05DC\u05D5\u05DD",  # Hebrew
        "\u65E5\u672C\u8A9E\u306E\u30C6\u30AD\u30B9\u30C8 \uD55C\uAD6D\uC5B4",  # CJK + Hangul
        "zero\u200Bwidth\u200Cjoin\u200Dnon\uFEFFbom",  # zero-width chars
        "\U0001F3F3\uFE0F\u200D\U0001F308",  # rainbow flag
        "\u0915\u094D\u0937\u093F",  # Devanagari conjunct
    ]
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        size = 0
        n = 0
        while size < 2 * 1024 * 1024:
            line = " ".join(random.choice(samples) for _ in range(12)) + "\n"
            f.write(line)
            size += len(line.encode())
            n += 1


def write_encoding_fixtures():
    d = os.path.join(HERE, "encodings")
    os.makedirs(d, exist_ok=True)
    text = "line one caf\u00e9\nline two \u00fcber\nline three\n"
    with open(os.path.join(d, "lf.txt"), "wb") as f:
        f.write(text.encode())
    with open(os.path.join(d, "crlf.txt"), "wb") as f:
        f.write(text.replace("\n", "\r\n").encode())
    with open(os.path.join(d, "cr.txt"), "wb") as f:
        f.write(text.replace("\n", "\r").encode())
    with open(os.path.join(d, "utf8_bom.txt"), "wb") as f:
        f.write(b"\xef\xbb\xbf" + text.encode())
    with open(os.path.join(d, "utf16le_bom.txt"), "wb") as f:
        f.write(b"\xff\xfe" + text.encode("utf-16-le"))
    with open(os.path.join(d, "utf16be_bom.txt"), "wb") as f:
        f.write(b"\xfe\xff" + text.encode("utf-16-be"))
    with open(os.path.join(d, "latin1.txt"), "wb") as f:
        f.write(text.encode("latin-1"))
    with open(os.path.join(d, "no_trailing_newline.txt"), "wb") as f:
        f.write(text.rstrip("\n").encode())
    with open(os.path.join(d, "binary.bin"), "wb") as f:
        f.write(bytes(range(256)) * 64)


if __name__ == "__main__":
    write_10mb_java()
    write_100k_lines()
    write_1mb_line()
    write_emoji()
    write_encoding_fixtures()
    for root, _, files in os.walk(HERE):
        for name in sorted(files):
            p = os.path.join(root, name)
            print(f"{os.path.getsize(p):>10}  {os.path.relpath(p, HERE)}")
