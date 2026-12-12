# 合成（Synthesis）

工具：**Yosys 0.33** 與 **nextpnr-ecp5 0.6**（都是 WSL Ubuntu 24.04 的 apt 版本）。本機沒有 Vivado，所以 Xilinx 這邊**只有合成**；真正跑過佈局繞線和時序分析的是 **Lattice ECP5**（LFE5U-25F，速度等級 6）。ECP5 的頻率不能換算成 Xilinx 的頻率。

## 怎麼跑

```bash
# Linux / WSL
make -C synth            # 三個 flow 都跑
make -C synth xc7        # Xilinx 7-series 對應（LUT / FF / CARRY4 / LUTRAM）
make -C synth generic    # 與製程無關的閘級數量
make -C synth ecp5       # ECP5 合成 + nextpnr 佈局繞線（seed 1–5）+ Fmax 摘要
```

```powershell
wsl make -C /mnt/h/axi4-lite-slave-dma/synth
```

| 腳本 | 內容 |
|---|---|
| `synth_xc7.ys` | `synth_xilinx -family xc7 -noiopad -noclkbuf`（out-of-context IP 合成，不插 I/O buffer 與 BUFG），先跑階層式取得各模組資源，再 flatten 取總數與邏輯深度 |
| `synth_generic.ys` | `synth -flatten`，Yosys 內建閘庫 |
| `synth_ecp5.ys` + `nextpnr-ecp5` | `synth_ecp5` 輸出 JSON，再 `nextpnr-ecp5 --25k --speed 6 --out-of-context --freq 100 --seed N`（不插 I/O buffer，只看暫存器到暫存器的路徑） |
| `fmax_summary.py` | 取每個 seed 的 log 最後一行 `Max frequency`（佈局繞線後；前一行是佈局後的估計），寫成 `logs/fmax_ecp5.txt` |

輸出（`synth/logs/`）：`synth_xc7.log`、`stat_xc7_hier.txt`、`stat_xc7_flat.txt`、`ltp_xc7.txt`、`synth_generic.log`、`stat_generic.txt`、`ltp_generic.txt`、`synth_ecp5.log`、`stat_ecp5.txt`、`pnr_ecp5_seed1..5.log/.json`、`fmax_ecp5.txt`。

## 結果（全部取自上面的 log）

### Xilinx 7-series（`synth_xilinx`，頂層 `axi_dma_top`，flatten）

| 資源 | 數量 | 說明 |
|---|---:|---|
| LUT（LUT2–LUT6） | **328** | LUT2 40 / LUT3 145 / LUT4 21 / LUT5 28 / LUT6 94 |
| FF（FDRE + FDSE） | **329** | FDRE 323 / FDSE 6 |
| CARRY4 | 39 | 位址加法器與 4KB 比較器 |
| LUTRAM（RAM32M） | 6 | 16×32-bit burst 緩衝推成分散式 RAM |
| MUXF7 / MUXF8 | 2 / 1 | |
| INV | 343 | 見下方說明，不是真正的邏輯 |
| Block RAM / DSP | 0 | |

各模組（階層式合成，`stat_xc7_hier.txt`）：

| 模組 | LUT | FF | CARRY4 | RAM32M |
|---|---:|---:|---:|---:|
| `axi4_lite_slave` | 143 | 215 | 0 | 0 |
| `axi4_master_dma` | 185 | 114 | 39 | 6 |

> 階層式加總（143 + 185 = 328 LUT、215 + 114 = 329 FF）與 flatten 結果相同；MUXF7/MUXF8 數量略有不同（階層式 4/2，flatten 2/1）。

**INV 為什麼有 343 個**：比對 netlist 後，其中 289 個都是把 `aresetn`（低態有效）反相後接到每一顆 FDRE 的 R（高態有效）腳，Yosys 0.33 對每顆 FF 各放一個反相器，沒有共用。實際 FPGA 實作通常只需要一個反相器或直接吸收進 LUT，但我沒有 Vivado 可以驗證，所以表格保留 Yosys 的原始數字，不自行扣除。

### 與製程無關（`synth`，Yosys 內建閘庫）

| 項目 | 數量 |
|---|---:|
| 總 cell 數 | 2536 |
| FF 類 cell | 841（其中 512 個 `$_DFFE_PP_` 是 16×32 burst 緩衝，generic flow 沒有 RAM 可用，只能用 FF） |
| 組合邏輯閘 | 1695 |

### Lattice ECP5：佈局繞線後的時序（`fmax_ecp5.txt`）

Yosys `synth_ecp5`（`stat_ecp5.txt`）：LUT4 659、TRELLIS_FF 329、CCU2C 88（進位鏈）、TRELLIS_DPR16X4 8（16×32 緩衝）、PFUMX 35。nextpnr 打包後報告 883/24288 LUT4（3%）、329/24288 FF（1%）。

時脈目標 100 MHz，nextpnr 0.6，`--out-of-context`：

| seed | 佈局後估計 | **佈局繞線後 Fmax** | 週期 | 邏輯延遲 | 繞線延遲 |
|---:|---:|---:|---:|---:|---:|
| 1 | 79.56 MHz | **77.81 MHz** | 12.85 ns | 5.9 ns | 7.0 ns |
| 2 | 81.61 MHz | **76.34 MHz** | 13.10 ns | 5.9 ns | 7.2 ns |
| 3 | 88.00 MHz | **78.32 MHz** | 12.77 ns | 5.7 ns | 7.1 ns |
| 4 | 73.65 MHz | **71.27 MHz** | 14.03 ns | 5.7 ns | 8.3 ns |
| 5 | 84.24 MHz | **77.43 MHz** | 12.91 ns | 5.9 ns | 7.0 ns |

5 個 seed：最低 71.27、最高 78.32、平均 76.23 MHz。**100 MHz 目標沒有達成**（log 標示 FAIL）。同一個 seed 重跑結果完全相同。

5 個 seed 的關鍵路徑都是同一條：`u_dma.bmax_q` → `c_rem`（30-bit 比較，CCU2C 進位鏈）→ `c_src` 比較 → `chunk` 比較 → `u_dma.beats_q`。也就是下面 `ltp` 找到的三段 `min()` 鏈，佈局繞線證實它就是限制頻率的路徑。

### 邏輯深度（不是時序）

用 Yosys `ltp` 算 flop 之間最長的組合 cell 路徑（把 FF 與 RAM32M 排除在選取範圍外，讓它們切斷路徑）：

| Flow | 最長路徑 | 路徑 |
|---|---|---|
| xc7 | 11 個 cell（LUT + CARRY4） | `u_dma.rem_q` → `min(rem, burst)` 比較 → `min(…, src_room)` 比較 → `min(…, dst_room)` 比較 → `beats_q` |
| generic | 35 個閘 | 同一條 chunk 長度計算路徑 |

最長路徑就是 DMA 的 `CALC` 狀態要算的三段 `min()` 比較鏈（`axi4_master_dma.sv` 第 107–109 行），跟設計預期一致。若要提高頻率，第一個要處理的就是這條，例如把 src/dst 的 4KB 剩餘量提前一拍算好存進暫存器。

## 待驗證

| 項目 | 狀態 | 原因 / 做法 |
|---|---|---|
| Xilinx Fmax / WNS | **待驗證** | 上面的 Fmax 是 ECP5，不能換算。做法：Vivado 2023.x 以上，`synth_design -mode out_of_context -part xc7a35tcpg236-1`，加 `create_clock -period 10 [get_ports aclk]`，看 `report_timing_summary` 的 WNS |
| Vivado 的 LUT/FF 數 | **待驗證** | 上表是 Yosys 的對應結果。Vivado 的 LUT 合併與 INV 吸收不同，數字會有差異 |
| Xilinx P&R 後面積 | **待驗證** | 只有 ECP5 跑過 place & route |
| ASIC 面積（µm²） | **待驗證** | 需要 standard cell liberty（例如 SkyWater 130 或 Nangate 45），用 `dfflibmap` + `abc -liberty` 對應後 `stat -liberty` |

Xilinx 不提供預估的 MHz 數字：沒有 Xilinx 的時序分析就給頻率會是猜的。
