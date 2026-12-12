#!/usr/bin/env python3
"""mutation_test.py -- prove the testbenches can actually detect bugs.

Each mutant copies rtl/ into a scratch directory, injects ONE deliberate bug
(exact text replacement, must match exactly once), rebuilds the relevant
testbench with Verilator and runs it. A mutant is "killed" when the testbench
reports TEST FAILED (or the run times out / crashes). The original RTL is
never modified.

Usage (from sim/):  python3 mutation_test.py  [> logs/mutation.log]
"""
import os
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
WORK = os.path.join(HERE, "mut_work")

SLAVE = "axi4_lite_slave.sv"
DMA = "axi4_master_dma.sv"

# (id, file, original text, mutated text, testbench, description)
MUTANTS = [
    ("M1", DMA, "assign c_src = (src_room < 11'(c_rem))", "assign c_src = (1'b0)",
     "dma", "DMA ignores the SRC 4 KB boundary"),
    ("M2", DMA, "if (m_rresp[1]) err_q <= 1'b1;        // SLVERR / DECERR", "",
     "dma", "DMA ignores RRESP errors"),
    ("M3", DMA, "src_w_q <= src_w_q + 30'(beats_q);", "src_w_q <= src_w_q;",
     "dma", "DMA does not advance the source address"),
    ("M4", DMA, "assign m_wdata   = dbuf_q[cnt_q];", "assign m_wdata   = dbuf_q[0];",
     "dma", "DMA always writes buffer entry 0"),
    ("M5", SLAVE, "int_status_q <= (int_status_q & ~(do_write ? w1c_mask : 2'b00))\n                    | {dma_err, dma_done};",
     "int_status_q <= (int_status_q | {dma_err, dma_done})\n                    & ~(do_write ? w1c_mask : 2'b00);",
     "slave", "W1C clear wins over a simultaneous set (event lost)"),
    ("M6", SLAVE, "if (dma_busy) wr_err   = 1'b1;", "if (1'b0) wr_err   = 1'b1;",
     "slave", "START accepted while busy"),
    ("M7", SLAVE, "if (s_bvalid && s_bready) s_bvalid <= 1'b0;", "if (s_bvalid) s_bvalid <= 1'b0;",
     "slave", "BVALID dropped without BREADY"),
    ("M8", SLAVE, "apply_strb[i*8 +: 8] = strb[i] ? new_v[i*8 +: 8] : old_v[i*8 +: 8];",
     "apply_strb[i*8 +: 8] = new_v[i*8 +: 8];",
     "slave", "WSTRB ignored"),
]

TB = {
    "slave": ("axi4_lite_slave_tb", [SLAVE]),
    "dma": ("axi4_master_dma_tb", [SLAVE, DMA, "axi_dma_top.sv"]),
}


def run(cmd, cwd, timeout):
    return subprocess.run(cmd, cwd=cwd, shell=True, capture_output=True,
                          text=True, timeout=timeout)


def main():
    shutil.rmtree(WORK, ignore_errors=True)
    os.makedirs(WORK)
    results = []
    for mid, fname, old, new, tb, desc in MUTANTS:
        mdir = os.path.join(WORK, mid)
        shutil.copytree(os.path.join(ROOT, "rtl"), os.path.join(mdir, "rtl"))
        path = os.path.join(mdir, "rtl", fname)
        src = open(path).read()
        if src.count(old) != 1:
            print(f"{mid}: pattern not found exactly once -> mutant INVALID")
            results.append((mid, desc, "INVALID"))
            continue
        open(path, "w").write(src.replace(old, new))
        top, rtl = TB[tb]
        files = " ".join(f"rtl/{f}" for f in rtl)
        build = (f"verilator --cc --exe --build --timing -j 0 --timescale 1ns/1ps -Wno-fatal "
                 f"-Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-UNUSEDSIGNAL -Wno-INITIALDLY "
                 f"--top-module {top} -Mdir obj "
                 f"-CFLAGS '-DTOP_HDR=\\\"V{top}.h\\\" -DTOP_CLS=V{top}' "
                 f"{files} {ROOT}/tb/{top}.sv {HERE}/sim_main.cpp")
        b = run(build, mdir, 900)
        if b.returncode != 0:
            verdict = "KILLED (build error)"
        else:
            try:
                r = run(f"./obj/V{top}", mdir, 600)
                out = r.stdout + r.stderr
                if "TEST PASSED" in out:
                    verdict = "SURVIVED"
                else:
                    nerr = [l for l in out.splitlines() if "ERROR" in l]
                    verdict = f"KILLED ({len(nerr)} error lines; first: {nerr[0].strip() if nerr else 'no PASS line'})"
            except subprocess.TimeoutExpired:
                verdict = "KILLED (timeout)"
        print(f"{mid} [{tb:5}] {desc:<48} -> {verdict}", flush=True)
        results.append((mid, desc, verdict))
    killed = sum(1 for r in results if r[2].startswith("KILLED"))
    print(f"\nMUTATION SCORE: {killed} / {len(results)} mutants killed")
    shutil.rmtree(WORK, ignore_errors=True)
    return 0 if killed == len(results) else 1


if __name__ == "__main__":
    sys.exit(main())
