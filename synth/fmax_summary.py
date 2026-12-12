#!/usr/bin/env python3
"""fmax_summary.py -- summarise nextpnr-ecp5 post-route timing over seeds.

Usage: python3 fmax_summary.py logs/pnr_ecp5_seed*.log > logs/fmax_ecp5.txt
Takes the LAST "Max frequency for clock" line of each log (post-route; the
earlier one is nextpnr's post-placement estimate) and the critical path of
the worst seed (start flop, end flop, logic/routing split).
"""
import re
import sys

rows = []
for path in sys.argv[1:]:
    txt = open(path, encoding="utf-8", errors="replace").read()
    seed = re.search(r"seed(\d+)", path).group(1)
    fmax = [float(m) for m in re.findall(r"Max frequency for clock 'aclk': ([\d.]+) MHz", txt)]
    crit = txt[txt.rfind("Critical path report for clock 'aclk'"):]
    src = re.search(r"Source (\S+)", crit).group(1)
    sinks = re.findall(r"Setup (\S+)", crit)
    split = re.search(r"([\d.]+) ns logic, ([\d.]+) ns routing", crit)
    lut = re.search(r"Total LUT4s:\s+(\d+)/(\d+)", txt)
    ff = re.search(r"TRELLIS_FF:\s+(\d+)/(\d+)", txt)
    rows.append(dict(seed=int(seed), est=fmax[0], fmax=fmax[-1], src=src,
                     dst=sinks[-1] if sinks else "?", logic=split.group(1),
                     route=split.group(2), lut=lut.group(1), ff=ff.group(1)))

rows.sort(key=lambda r: r["seed"])
print("nextpnr-ecp5 0.6, LFE5U-25F speed 6, --out-of-context, target 100 MHz")
print(f"{'seed':>4} {'post-place est':>15} {'post-route Fmax':>16} {'period':>8} {'logic':>6} {'route':>6}  LUT4  FF")
for r in rows:
    print(f"{r['seed']:>4} {r['est']:>11.2f} MHz {r['fmax']:>12.2f} MHz {1000 / r['fmax']:>6.2f}ns "
          f"{r['logic']:>5}ns {r['route']:>5}ns  {r['lut']}  {r['ff']}")
f = [r["fmax"] for r in rows]
print(f"post-route Fmax: min {min(f):.2f}  max {max(f):.2f}  mean {sum(f) / len(f):.2f} MHz over {len(f)} seeds")
w = min(rows, key=lambda r: r["fmax"])
print(f"worst seed {w['seed']} critical path: {w['src']} -> {w['dst']}")
