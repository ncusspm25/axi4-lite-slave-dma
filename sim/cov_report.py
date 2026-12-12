#!/usr/bin/env python3
"""cov_report.py -- summarize a Verilator coverage.dat per RTL file and type.

Verilator records one coverage point per instance. The register file is
instantiated in both testbenches (different hierarchy), so points are merged
by (file, line, column, type, comment) ignoring hierarchy: a point counts as
covered if it was hit in ANY instance. Only files under rtl/ are reported.

Usage: python3 cov_report.py logs/cov_merged.dat [--uncovered]
"""
import re
import sys
from collections import defaultdict

FIELD_RE = re.compile(r"\x01([^\x02]+)\x02([^\x01]*)")


def parse(path):
    points = {}
    with open(path, encoding="latin-1") as fh:
        for raw in fh:
            if not raw.startswith("C '"):
                continue
            key, count = raw.rstrip("\n").rsplit(" ", 1)
            fields = dict(FIELD_RE.findall(key[3:-1]))
            fname = fields.get("f", "")
            if "/rtl/" not in fname and not fname.startswith("rtl/"):
                continue
            page = fields.get("page", "")
            ctype = page.split("/")[0]  # v_line, v_branch, v_toggle, v_expr ...
            ident = (fname, fields.get("l", "0"), fields.get("n", "0"),
                     ctype, fields.get("o", ""))
            points[ident] = points.get(ident, 0) + int(count)
    return points


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 1
    pts = parse(sys.argv[1])
    show_unc = "--uncovered" in sys.argv
    agg = defaultdict(lambda: [0, 0])
    total = defaultdict(lambda: [0, 0])
    for (f, _l, _n, t, _o), c in pts.items():
        short = f.split("/")[-1]
        agg[(short, t)][1] += 1
        total[t][1] += 1
        if c > 0:
            agg[(short, t)][0] += 1
            total[t][0] += 1

    print("")
    print("RTL code coverage (merged slave_tb + dma_tb, per point across instances)")
    print(f"{'file':<22} {'type':<10} {'covered':>8} {'total':>6} {'pct':>7}")
    for (f, t) in sorted(agg):
        hit, tot = agg[(f, t)]
        print(f"{f:<22} {t:<10} {hit:>8} {tot:>6} {100.0 * hit / tot:>6.1f}%")
    for t in sorted(total):
        hit, tot = total[t]
        print(f"{'ALL RTL':<22} {t:<10} {hit:>8} {tot:>6} {100.0 * hit / tot:>6.1f}%")

    unc = sorted(k for k, c in pts.items() if c == 0)
    print(f"\nUncovered points: {len(unc)}")
    if show_unc or len(unc) <= 80:
        for f, l, _n, t, o in unc:
            print(f"  {f.split('/')[-1]}:{l:<4} {t:<9} {o}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
