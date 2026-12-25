#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
"""Compare the findings of a gate with its counted baseline: known faults stay, new faults fail.

usage: counted_baseline.py BASELINE < findings       compare (exit 0 clean, 1 new/stale/wrong, 2 unreadable)
       counted_baseline.py BASELINE --emit < findings   print the baseline of the current tree

Finding on stdin:  LINE <TAB> RULE <TAB> FILE <TAB> CONTENT
Baseline row:      COUNT <TAB> RULE <TAB> FILE <TAB> CONTENT, and one line "# TOTAL=<sum of COUNT>"

The key is rule + file + content, never the line number and never only a total: an unrelated edit
does not change it, and a new fault cannot take the place of a repaired one. A row that no longer
matches fails too, so the baseline can only follow the tree.
"""
import collections
import re
import sys


def norm(s):
    return re.sub(r"\s+", " ", s).strip()


def main():
    path, emit = sys.argv[1], "--emit" in sys.argv[2:]
    now, lines = collections.Counter(), collections.defaultdict(list)
    for raw in sys.stdin.read().split("\n"):
        if not raw.strip():
            continue
        f = raw.split("\t", 3)
        if len(f) != 4:
            print(f"  [FAIL] malformed finding from the gate: {raw[:160]}")
            return 2
        key = (f[1], f[2], norm(f[3]))
        now[key] += 1
        lines[key].append(f[0])

    if emit:
        try:
            for ln in open(path, encoding="utf-8"):      # keep the explanation of the file
                if ln.startswith("#") and not ln.startswith("# TOTAL="):
                    print(ln.rstrip("\n"))
        except OSError:
            pass
        print(f"# TOTAL={sum(now.values())}")
        for key in sorted(now):
            print("\t".join((str(now[key]),) + key))
        return 0

    try:
        text = open(path, encoding="utf-8").read().split("\n")
    except OSError as e:
        print(f"  [FAIL] baseline not readable: {e}")
        return 2
    base, total, bad = {}, None, []
    for n, ln in enumerate(text, 1):
        m = re.match(r"^# TOTAL=(\d+)$", ln)
        if m:
            total = int(m.group(1))
        if not ln.strip() or ln.startswith("#"):
            continue
        f = ln.split("\t", 3)
        if len(f) != 4 or not re.match(r"^[1-9]\d*$", f[0]) or f[3] != norm(f[3]):
            bad.append(f"line {n}: not COUNT, RULE, FILE, CONTENT: {ln[:120]}")
        elif tuple(f[1:]) in base:
            bad.append(f"line {n}: the same row twice: {ln[:120]}")
        else:
            base[tuple(f[1:])] = int(f[0])
    if total != sum(base.values()):
        bad.append(f"TOTAL is {total}, the rows add up to {sum(base.values())}")

    new = [(k, now[k] - base.get(k, 0)) for k in sorted(now) if now[k] > base.get(k, 0)]
    stale = [(k, base[k] - now[k]) for k in sorted(base) if base[k] > now[k]]
    for b in bad:
        print(f"  [FAIL] WRONG BASELINE {b}")
    for (rule, file, content), n in new:
        print(f"  [FAIL] NEW {rule} {file}:{','.join(lines[(rule, file, content)])} {content}"
              + (f" ({n} more than the baseline)" if (rule, file, content) in base else ""))
    for (rule, file, content), n in stale:
        print(f"  [FAIL] STALE BASELINE {rule} {file} {content} ({n} fewer in the tree: remove or lower the row)")
    print(f"BASELINE known={sum(base.values())} found={sum(now.values())} "
          f"new={sum(n for _, n in new)} stale={sum(n for _, n in stale)} wrong={len(bad)}")
    return 1 if new or stale or bad else 0


if __name__ == "__main__":
    sys.exit(main())
