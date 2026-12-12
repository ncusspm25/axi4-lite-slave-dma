#!/usr/bin/env python3
"""wave_svg.py -- render cycle-based waveform SVGs from the +wave VCD.

Usage:  python3 wave_svg.py logs/wave_dma.vcd ../docs/img

No third-party packages. Each row shows the value a signal has just before a
rising edge of aclk, i.e. the value the DUT samples on that edge. Bus cells
are shaded on cycles where the channel handshake fires (VALID && READY).
Scenario windows come from the TB's wave_phase marker and the DMA busy flag.
"""
import sys
from html import escape
from pathlib import Path

TB = "TOP.axi4_master_dma_tb"


# ----------------------------------------------------------------------------
# Minimal VCD reader: returns {full_name: [(time, value_str), ...]}
# ----------------------------------------------------------------------------
def read_vcd(path):
    id2names, scope, changes = {}, [], {}
    t = 0
    with open(path, encoding="ascii", errors="replace") as f:
        in_defs = True
        for line in f:
            tok = line.split()
            if not tok:
                continue
            if in_defs:
                if tok[0] == "$scope":
                    scope.append(tok[2])
                elif tok[0] == "$upscope":
                    scope.pop()
                elif tok[0] == "$var":
                    ident, name = tok[3], tok[4]
                    id2names.setdefault(ident, []).append(".".join(scope + [name]))
                elif tok[0] == "$enddefinitions":
                    in_defs = False
                continue
            c = tok[0]
            if c[0] == "#":
                t = int(c[1:])
            elif c[0] in "01xXzZ" and len(tok) == 1:
                changes.setdefault(c[1:], []).append((t, c[0]))
            elif c[0] in "bB":
                changes.setdefault(tok[1], []).append((t, c[1:]))
    sig = {}
    for ident, names in id2names.items():
        for n in names:
            sig[n] = changes.get(ident, [])
    return sig


def value_before(ch, t):
    """Last value whose change time is strictly before t (binary search)."""
    lo, hi, v = 0, len(ch) - 1, "x"
    while lo <= hi:
        mid = (lo + hi) // 2
        if ch[mid][0] < t:
            v = ch[mid][1]
            lo = mid + 1
        else:
            hi = mid - 1
    return v


def to_int(v):
    try:
        return int(v, 2)
    except ValueError:
        return None


# ----------------------------------------------------------------------------
# Rows: (label, signal, kind, fire_signals)   kind: clk | bit | hex | dec | state
# ----------------------------------------------------------------------------
STATES = {0: "IDLE", 1: "CALC", 2: "AR", 3: "R", 4: "WR", 5: "B", 6: "FIN"}
RESP = {0: "OKAY", 1: "EXOKAY", 2: "SLVERR", 3: "DECERR"}


def tb(n):
    return f"{TB}.{n}"


DMA_ROWS = [
    ("aclk", tb("aclk"), "clk", None),
    ("dma_start", tb("dut.dma_start"), "bit", None),
    ("u_dma.state_q", tb("dut.u_dma.state_q"), "state", None),
    ("m_arvalid", tb("m_arvalid"), "bit", None),
    ("m_arready", tb("m_arready"), "bit", None),
    ("m_araddr", tb("m_araddr"), "hex", ("m_arvalid", "m_arready")),
    ("m_arlen", tb("m_arlen"), "dec", ("m_arvalid", "m_arready")),
    ("m_rvalid", tb("m_rvalid"), "bit", None),
    ("m_rready", tb("m_rready"), "bit", None),
    ("m_rdata", tb("m_rdata"), "hex", ("m_rvalid", "m_rready")),
    ("m_rresp", tb("m_rresp"), "resp", ("m_rvalid", "m_rready")),
    ("m_rlast", tb("m_rlast"), "bit", None),
    ("m_awvalid", tb("m_awvalid"), "bit", None),
    ("m_awready", tb("m_awready"), "bit", None),
    ("m_awaddr", tb("m_awaddr"), "hex", ("m_awvalid", "m_awready")),
    ("m_awlen", tb("m_awlen"), "dec", ("m_awvalid", "m_awready")),
    ("m_wvalid", tb("m_wvalid"), "bit", None),
    ("m_wready", tb("m_wready"), "bit", None),
    ("m_wdata", tb("m_wdata"), "hex", ("m_wvalid", "m_wready")),
    ("m_wlast", tb("m_wlast"), "bit", None),
    ("m_bvalid", tb("m_bvalid"), "bit", None),
    ("m_bready", tb("m_bready"), "bit", None),
    ("m_bresp", tb("m_bresp"), "resp", ("m_bvalid", "m_bready")),
    ("irq", tb("irq"), "bit", None),
]

LITE_ROWS = [
    ("aclk", tb("aclk"), "clk", None),
    ("s_awvalid", tb("s_awvalid"), "bit", None),
    ("s_awready", tb("s_awready"), "bit", None),
    ("s_awaddr", tb("s_awaddr"), "hex", ("s_awvalid", "s_awready")),
    ("s_wvalid", tb("s_wvalid"), "bit", None),
    ("s_wready", tb("s_wready"), "bit", None),
    ("s_wdata", tb("s_wdata"), "hex", ("s_wvalid", "s_wready")),
    ("s_bvalid", tb("s_bvalid"), "bit", None),
    ("s_bresp", tb("s_bresp"), "resp", ("s_bvalid", "s_bready")),
    ("s_arvalid", tb("s_arvalid"), "bit", None),
    ("s_araddr", tb("s_araddr"), "hex", ("s_arvalid", "s_arready")),
    ("s_rvalid", tb("s_rvalid"), "bit", None),
    ("s_rdata", tb("s_rdata"), "hex", ("s_rvalid", "s_rready")),
    ("dma_start", tb("dut.dma_start"), "bit", None),
    ("STATUS.BUSY", tb("dut.dma_busy"), "bit", None),
    ("irq", tb("irq"), "bit", None),
]


def fmt(kind, v, width_hint):
    n = to_int(v)
    if n is None:
        return "x"
    if kind == "state":
        return STATES.get(n, str(n))
    if kind == "resp":
        return RESP.get(n, str(n))
    if kind == "dec":
        return f"{n}"
    return f"{n:0{max(1, (width_hint + 3) // 4)}X}"


# ----------------------------------------------------------------------------
# SVG
# ----------------------------------------------------------------------------
CW, RH, LW, TOP = 68, 24, 150, 54
FONT = "font-family='Consolas,Menlo,monospace'"


def render(sig, rows, posedges, c0, c1, title, subtitle, out):
    cycles = list(range(c0, c1))
    n = len(cycles)
    W = LW + n * CW + 20
    H = TOP + len(rows) * RH + 30
    o = [f"<svg xmlns='http://www.w3.org/2000/svg' width='{W}' height='{H}' "
         f"viewBox='0 0 {W} {H}'>",
         f"<rect width='{W}' height='{H}' fill='#ffffff'/>",
         f"<text x='12' y='22' {FONT} font-size='15' font-weight='bold' fill='#111'>{escape(title)}</text>",
         f"<text x='12' y='40' {FONT} font-size='11' fill='#555'>{escape(subtitle)}</text>"]
    # cycle grid + numbers
    for i, c in enumerate(cycles):
        x = LW + i * CW
        o.append(f"<line x1='{x}' y1='{TOP - 6}' x2='{x}' y2='{H - 24}' stroke='#e4e4e4'/>")
        o.append(f"<text x='{x + CW / 2}' y='{H - 10}' {FONT} font-size='9' fill='#888' "
                 f"text-anchor='middle'>{i}</text>")

    def sample(name, c):
        return value_before(sig[name], posedges[c])

    for r, (label, name, kind, fire) in enumerate(rows):
        y = TOP + r * RH
        yh, yl = y + 4, y + RH - 6
        o.append(f"<text x='{LW - 8}' y='{y + RH / 2 + 4}' {FONT} font-size='11' fill='#222' "
                 f"text-anchor='end'>{label}</text>")
        if kind == "clk":
            d = []
            for i in range(n):
                x = LW + i * CW
                d.append(f"M{x},{yl} L{x},{yh} L{x + CW / 2},{yh} L{x + CW / 2},{yl} L{x + CW},{yl}")
            o.append(f"<path d='{' '.join(d)}' fill='none' stroke='#666' stroke-width='1.2'/>")
            continue
        vals = [sample(name, c) for c in cycles]
        if kind == "bit":
            pts, prev = [], None
            for i, v in enumerate(vals):
                x = LW + i * CW
                yy = yh if v == "1" else yl
                if prev is not None and yy != prev:
                    pts.append(f"L{x},{yy}")
                pts.append(("M" if i == 0 else "L") + f"{x},{yy}")
                pts.append(f"L{x + CW},{yy}")
                prev = yy
            color = "#c0392b" if label == "irq" else "#1f5fbf"
            o.append(f"<path d='{' '.join(pts)}' fill='none' stroke='{color}' stroke-width='1.6'/>")
            continue
        width = len(vals[0]) if vals and vals[0] not in ("x", "z") else 32
        fires = None
        if fire:
            fv, fr = (tb(fire[0]), tb(fire[1]))
            fires = [sample(fv, c) == "1" and sample(fr, c) == "1" for c in cycles]
        # merge equal consecutive values into segments (split on handshake too)
        i = 0
        while i < n:
            j = i + 1
            while j < n and vals[j] == vals[i] and (fires is None or fires[j] == fires[i]) \
                    and not (fires and fires[i]):
                j += 1
            x0, x1 = LW + i * CW + 2, LW + j * CW - 2
            fired = bool(fires and fires[i])
            err = kind == "resp" and fmt(kind, vals[i], width) in ("SLVERR", "DECERR")
            fill = "#ffd9d4" if (err and (fired or fires is None)) else ("#d6ecff" if fired else "#f7f7f7")
            stroke = "#7a7a7a" if fired or fires is None else "#c8c8c8"
            o.append(f"<path d='M{x0},{(yh + yl) / 2} L{x0 + 4},{yh} L{x1 - 4},{yh} L{x1},{(yh + yl) / 2} "
                     f"L{x1 - 4},{yl} L{x0 + 4},{yl} Z' fill='{fill}' stroke='{stroke}'/>")
            txt = fmt(kind, vals[i], width)
            tcol = "#111" if (fired or fires is None) else "#aaa"
            if len(txt) * 6.2 < (x1 - x0 - 6):
                o.append(f"<text x='{(x0 + x1) / 2}' y='{(yh + yl) / 2 + 4}' {FONT} font-size='10' "
                         f"fill='{tcol}' text-anchor='middle'>{txt}</text>")
            i = j
    o.append("</svg>")
    Path(out).write_text("\n".join(o) + "\n", encoding="utf-8")


def main():
    vcd, outdir = Path(sys.argv[1]), Path(sys.argv[2])
    outdir.mkdir(parents=True, exist_ok=True)
    sig = read_vcd(vcd)
    clk = sig[tb("aclk")]
    posedges = [t for (t, v) in clk if v == "1"]

    def cycle_of(t):  # index of the first posedge at or after t
        for i, p in enumerate(posedges):
            if p >= t:
                return i
        return len(posedges) - 1

    def first_after(name, val, t0):
        for (t, v) in sig[name]:
            if t >= t0 and v == val:
                return t
        return None

    phase = [(t, to_int(v)) for (t, v) in sig[tb("wave_phase")]]
    starts = {p: t for (t, p) in phase if p}
    busy = tb("dut.dma_busy")
    irq = tb("irq")

    scen = {
        1: ("wave_w1_burst", "W1: 8 words, 4-beat INCR bursts, no backpressure",
            "SRC 0x100 -> DST 0x3000, CTRL.BURST_M1=3: two AR/R bursts and two AW/W/B bursts"),
        2: ("wave_w2_4kb_split", "W2: SRC crosses a 4 KB boundary",
            "6 words from 0x0FF8, burst limit 16: split into 2 beats (to 0x1000) + 4 beats"),
        3: ("wave_w3_backpressure", "W3: same as W1 with 50% random READY/VALID",
            "Shaded cells = handshake (VALID && READY); VALID and payload hold while READY is low"),
        4: ("wave_w4_rresp_error", "W4: RRESP = SLVERR on the read burst",
            "SRC 0xE100 is an error region: the burst is drained, no write is issued, ERR -> irq"),
    }
    made = []
    for p, (fname, title, sub) in scen.items():
        t_start = first_after(busy, "1", starts[p])
        t_irq = first_after(irq, "1", t_start)
        c0 = max(0, cycle_of(t_start) - 3)
        c1 = min(len(posedges), cycle_of(t_irq) + 4)
        render(sig, DMA_ROWS, posedges, c0, c1, title, sub, outdir / f"{fname}.svg")
        made.append((fname, c1 - c0))

    # AXI-Lite programming sequence of W1 (register writes, START, STATUS read, W1C)
    t0 = starts[1]
    t_end = starts[2]
    c0 = max(0, cycle_of(t0) - 1)
    c1 = cycle_of(t_end)
    render(sig, LITE_ROWS, posedges, c0, c1,
           "AXI4-Lite: program SRC/DST/LEN/INT_EN, START, read INT_STATUS + STATUS, W1C",
           "Shaded cells = handshake; the DMA runs between START and irq (see wave_w1_burst.svg)",
           outdir / "wave_lite_program.svg")
    made.append(("wave_lite_program", c1 - c0))
    for f, n in made:
        print(f"wave_svg: {outdir / (f + '.svg')}  ({n} cycles)")


if __name__ == "__main__":
    main()
