#!/usr/bin/env python3
"""Maintain the capability matrix. CAPABILITY_MATRIX.csv is the source of truth.

  matrix.py normalize          one-time repair of the 14-value rows
  matrix.py apply FILE.json    {"ID": {"Column": "value", ...}, ...}; new IDs need every identity column
  matrix.py render             regenerate CAPABILITY_MATRIX.md
  matrix.py check              fail on malformed rows or evidence references that do not resolve
  matrix.py scores             counts, strict and weighted coverage
"""
import collections, csv, json, re, sys
from pathlib import Path

AUDIT = Path(__file__).resolve().parent.parent
REPO = AUDIT.parents[2]
CSV = AUDIT / "CAPABILITY_MATRIX.csv"
MD = AUDIT / "CAPABILITY_MATRIX.md"
COLUMNS = ["ID", "Domain", "Capability", "Priority", "Applicable languages/frameworks", "Status",
           "Evidence level", "Implementation location", "Production entry point", "Existing test coverage",
           "Verification method", "Verification result", "Evidence references", "Known limitations",
           "Recommended remediation"]
STATUSES = ["VERIFIED", "PARTIAL", "BROKEN", "MISSING", "UNVERIFIED", "NOT APPLICABLE"]
PLACEHOLDER = "Trace production entry point and verify with applicable fixture"
WEIGHT = {"P0": 5, "P1": 3, "P2": 1}
FACTOR = {"VERIFIED": 1.0, "PARTIAL": 0.5}


def load():
    with CSV.open(newline="") as f:
        rows = list(csv.reader(f))
    assert rows[0] == COLUMNS, "unexpected header"
    return rows[1:]


def save(rows):
    with CSV.open("w", newline="") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow(COLUMNS)
        w.writerows(rows)


def normalize():
    rows = load()
    for i, row in enumerate(rows):
        if len(row) == 14:
            last = row[13]
            rows[i] = row[:13] + (["", last] if last == PLACEHOLDER else [last, PLACEHOLDER])
    save(rows)


def apply(path):
    rows = load()
    index = {r[0]: r for r in rows}
    for ident, values in json.loads(Path(path).read_text()).items():
        unknown = set(values) - set(COLUMNS)
        assert not unknown, f"{ident}: unknown columns {unknown}"
        row = index.get(ident)
        if row is None:
            assert {"Domain", "Capability", "Priority"} <= set(values), f"{ident}: new row needs identity"
            row = [ident] + [""] * (len(COLUMNS) - 1)
            row[5], row[6] = "UNVERIFIED", "E0"
            after = max((n for n, r in enumerate(rows) if r[1] == values["Domain"]), default=len(rows) - 1)
            rows.insert(after + 1, row)
            index[ident] = row
        for column, value in values.items():
            row[COLUMNS.index(column)] = value
    save(rows)


def render():
    def cell(s):
        return s.replace("|", "\\|").replace("\n", " ")
    lines = ["# Capability matrix", "",
             "Generated from CAPABILITY_MATRIX.csv by tools/matrix.py; do not edit by hand. Priorities are proposed.", "",
             "| " + " | ".join(COLUMNS) + " |", "|" + " --- |" * len(COLUMNS)]
    lines += ["| " + " | ".join(cell(c) for c in row) + " |" for row in load()]
    MD.write_text("\n".join(lines) + "\n")


def check():
    problems, seen = [], set()
    for row in load():
        ident = row[0]
        if len(row) != len(COLUMNS):
            problems.append(f"{ident}: {len(row)} values")
            continue
        if ident in seen:
            problems.append(f"{ident}: duplicate")
        seen.add(ident)
        status, level, refs = row[5], row[6], row[12]
        if status not in STATUSES:
            problems.append(f"{ident}: status {status!r}")
        if level not in {"E0", "E1", "E2", "E3", "E4"}:
            problems.append(f"{ident}: level {level!r}")
        if status == "VERIFIED" and level not in {"E3", "E4"}:
            problems.append(f"{ident}: VERIFIED at {level}")
        if status != "UNVERIFIED":
            paths = [re.sub(r"(:\d[\d,\-]*)?(\s*\(.*\))?$", "", p.strip()) for p in refs.split(";") if p.strip()]
            if not paths:
                problems.append(f"{ident}: {status} without evidence")
            for p in paths:
                if not (AUDIT / p).exists() and not (REPO / p).exists():
                    problems.append(f"{ident}: missing evidence {p}")
    print("\n".join(problems) if problems else f"ok: {len(seen)} rows")
    sys.exit(1 if problems else 0)


def scores():
    rows = load()

    def table(title, key):
        groups = collections.defaultdict(list)
        for r in rows:
            groups[key(r)].append(r)
        print(f"\n| {title} | rows | " + " | ".join(STATUSES) + " | strict | weighted |")
        print("|" + " --- |" * (len(STATUSES) + 4))
        for name in sorted(groups):
            g = groups[name]
            applicable = [r for r in g if r[5] != "NOT APPLICABLE"]
            counts = collections.Counter(r[5] for r in g)
            strict = counts["VERIFIED"] / len(applicable) if applicable else 0
            total = sum(WEIGHT[r[3]] for r in applicable)
            weighted = sum(WEIGHT[r[3]] * FACTOR.get(r[5], 0) for r in applicable) / total if total else 0
            print(f"| {name} | {len(g)} | " + " | ".join(str(counts[s]) for s in STATUSES)
                  + f" | {strict:.1%} | {weighted:.1%} |")

    table("All", lambda r: "total")
    table("Priority", lambda r: r[3])
    table("Domain", lambda r: r[1])
    table("Evidence", lambda r: r[6])


if __name__ == "__main__":
    command = sys.argv[1] if len(sys.argv) > 1 else ""
    commands = {"normalize": normalize, "render": render, "check": check, "scores": scores}
    if command == "apply":
        apply(sys.argv[2])
    elif command in commands:
        commands[command]()
    else:
        sys.exit(__doc__)
