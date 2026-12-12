# AXI4-Lite Slave Register File + AXI4 Master DMA

用 SystemVerilog 從頭做的 AXI IP：一個 **AXI4-Lite slave 暫存器檔案**控制一個 **AXI4 master DMA 引擎**。從規格、RTL、自我檢查的 testbench、覆蓋率、mutation 檢查、波形，一路做到 Yosys 合成與 nextpnr 佈局繞線，每個數字都附產生它的指令和 log。

| 項目 | 結果 | 證據 |
|---|---|---|
| RTL lint | `verilator --lint-only -Wall` 零警告 | `sim/logs/lint.log` |
| Slave testbench | **PASS**，2,458 個檢查、0 錯誤 | `sim/logs/slave_tb.log` |
| DMA 系統 testbench | **PASS**，58,289 個檢查、0 錯誤 | `sim/logs/dma_tb.log` |
| 功能覆蓋率 | Slave 30/30 bins、DMA 55/55 bins | 同上 |
| RTL 程式碼覆蓋率 | line 38/39、branch 56/56、toggle 1101/1323（83.2%） | `sim/logs/coverage_summary.txt` |
| Mutation 檢查 | 8 個刻意植入的 bug 全部被抓到 | `sim/logs/mutation.log` |
| 合成（Yosys 0.33, xc7） | 328 LUT、329 FF、39 CARRY4、6 RAM32M，無 latch | `synth/logs/` |
| 佈局繞線後 Fmax（Lattice ECP5, nextpnr） | 5 個 seed：71.27–78.32 MHz（平均 76.23） | `synth/logs/fmax_ecp5.txt` |
| Xilinx Fmax | **待驗證**（本機沒有 Vivado） | `synth/README.md` |
| 波形 | 5 張 SVG（下方），VCD 可用 GTKWave 開 | `docs/img/`、`sim/logs/wave_dma.vcd` |

## 架構

```
          CPU (AXI4-Lite master)
                  │ 32-bit, 12-bit addr
                  ▼
 ┌───────────────────────────────┐  start/src/dst/len/burst
 │ axi4_lite_slave               │ ───────────────────────┐
 │  9 個暫存器、SLVERR、W1C 中斷 │ ◄── busy/done/err ─────┤
 └──────────────┬────────────────┘                        ▼
                │ irq                     ┌───────────────────────────────┐
                ▼                         │ axi4_master_dma               │
                                          │  7 狀態 FSM + 16×32b 緩衝     │
                                          │  INCR burst ≤16，不跨 4KB     │
                                          └──────────────┬────────────────┘
                                                         │ AXI4 (AR/R/AW/W/B)
                                                         ▼
                                                       記憶體
```

- `rtl/axi4_lite_slave.sv`：AW/W 各一級緩衝（可任意先後到達）、byte strobe、未映射位址 / 寫唯讀 / 忙碌中 START 回 SLVERR、W1C 中斷狀態（同拍 set 優先）。
- `rtl/axi4_master_dma.sv`：store-and-forward DMA，每段長度 = min(剩餘、burst 設定、src 到 4KB 邊界、dst 到 4KB 邊界)；所有 VALID 保持到 READY；RRESP/BRESP 錯誤回報。
- `rtl/axi_dma_top.sv`：把兩者接起來，供系統模擬與合成用。

完整規格（暫存器表、時序、狀態機、假設）見 [SPEC.md](SPEC.md)，設計決策與除錯紀錄見 [docs/report.md](docs/report.md)。

## 目錄

```
axi4-lite-slave-dma/
├── README.md            本檔
├── SPEC.md              一頁規格
├── rtl/                 axi4_lite_slave.sv, axi4_master_dma.sv, axi_dma_top.sv
├── tb/                  axi4_lite_slave_tb.sv, axi4_master_dma_tb.sv
├── sim/                 Makefile, sim_main.cpp, cov_report.py, mutation_test.py,
│                        wave_svg.py, wave_dma.gtkw, logs/
├── synth/               Makefile, synth_xc7.ys, synth_generic.ys, synth_ecp5.ys,
│                        fmax_summary.py, README.md, logs/
└── docs/                report.md 專案報告、img/ 波形圖
```

## 怎麼跑

需要 Verilator ≥ 5.0（用到 `--timing`，測過 5.020）、Yosys（測過 0.33）、Python 3、make；ECP5 佈局繞線另需 nextpnr-ecp5（測過 0.6）。

```bash
make -C sim              # lint + 兩個 testbench + 覆蓋率報告
make -C sim SEED=7       # 換亂數種子
python3 sim/mutation_test.py   # 植入 8 個 bug，確認 testbench 抓得到（約數分鐘）
make -C sim wave         # 短波形情境 -> sim/logs/wave_dma.vcd + docs/img/*.svg
make -C synth            # Yosys xc7 + generic + ECP5（nextpnr 5 個 seed）
```

Windows 用 WSL（Ubuntu 24.04：`sudo apt install verilator yosys nextpnr-ecp5 make python3`）：

```powershell
wsl make -C /mnt/h/axi4-lite-slave-dma/sim
```

## 驗證方法摘要

| Testbench | 測什麼 | 怎麼檢查 |
|---|---|---|
| `axi4_lite_slave_tb` | 重置值、每個暫存器讀寫、15 種 WSTRB、唯讀/未映射 SLVERR、忙碌時 START、W1C 與 irq、set/clear 同拍、AW/W 三種先後、B/R backpressure、管線化寫入時 AW/W 被擋、600 筆隨機存取 | 黃金暫存器模型比對每次讀值與回應碼；VALID/payload 穩定性檢查 |
| `axi4_master_dma_tb` | 長度 0、1–16 words、burst 設定 1–16、4KB 切割（src/dst/兩者/剛好落在邊界）、1KB 長傳輸、重度 backpressure、RRESP/BRESP 錯誤注入、錯誤後恢復、忙碌時 START、60 筆隨機傳輸 | 資料記分板 + 守衛字；**burst 序列參考模型**比對每個 AR/AW 長度；AXI 規則檢查（4KB、SIZE、INCR、WSTRB、WLAST、VALID 穩定、讀寫不重疊） |

## 波形

`make -C sim wave` 會用 `--trace` 另外編一份 DMA testbench，只跑 4 個短情境並輸出 VCD，再由 `sim/wave_svg.py`（純 Python）畫成 SVG。每格是時脈上升緣前的值，也就是 DUT 在那個邊緣取樣到的值；藍底格代表該通道握手成功（VALID && READY）。完整 VCD 可用 `gtkwave sim/logs/wave_dma.vcd sim/wave_dma.gtkw` 開。

**CPU 經 AXI4-Lite 設定暫存器、START、讀狀態、W1C 清中斷**
![AXI4-Lite programming](docs/img/wave_lite_program.svg)

**W1：8 words、4-beat burst、無 backpressure**（讀一段、寫一段，store-and-forward）
![W1 burst](docs/img/wave_w1_burst.svg)

**W2：SRC 從 0x0FF8 開始，跨 4 KB 邊界被切成 2 + 4 beats**
![W2 4KB split](docs/img/wave_w2_4kb_split.svg)

**W3：同 W1，但每個通道 READY/VALID 只有 50% 機率**（VALID 和資料在 READY 前保持不變）
![W3 backpressure](docs/img/wave_w3_backpressure.svg)

**W4：讀回 RRESP = SLVERR**：把該 burst 收完、不發寫入、以 ERR 結束並拉 irq
![W4 read error](docs/img/wave_w4_rresp_error.svg)

## 履歷可用的英文摘要

> Designed an AXI4-Lite register file and an AXI4 burst DMA engine in SystemVerilog (4 KB-boundary-safe INCR bursts up to 16 beats, full ready/valid backpressure, SLVERR/irq handling), from a one-page spec to synthesizable RTL.
> Built self-checking Verilator testbenches with an AXI memory model, randomized backpressure, a burst-sequence reference model and error injection; 85/85 functional bins hit, 100% RTL branch coverage, and 8/8 injected RTL bugs detected.
> Synthesized with Yosys (Xilinx 7-series: 328 LUTs, 329 FFs, 6 LUTRAMs, no latches) and placed-and-routed on Lattice ECP5 with nextpnr (71–78 MHz post-route over 5 seeds), tracing the critical path to the chunk-length min() chain.

## 限制

讀寫不重疊（吞吐量約為匯流排頻寬的一半）、只支援 word 對齊、burst 最多 16 beats、沒有 abort。時序只有 ECP5 的 out-of-context 佈局繞線結果，100 MHz 目標沒有達成；Xilinx 的 Fmax 仍待驗證。細節見 [SPEC.md §5](SPEC.md) 與 [docs/report.md](docs/report.md)。
