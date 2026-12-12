# 合成（Synthesis）

工具：**Yosys 0.33**（WSL Ubuntu 24.04 的 apt 版本）。本機沒有 Vivado，也沒有 nextpnr 或 OpenSTA，所以這裡**只有合成，沒有 place & route，也沒有時序分析（STA）**。

## 怎麼跑

```bash
# Linux / WSL
make -C synth            # 兩個 flow 都跑
make -C synth xc7        # Xilinx 7-series 對應（LUT / FF / CARRY4 / LUTRAM）
make -C synth generic    # 與製程無關的閘級數量
```

```powershell
wsl make -C /mnt/h/axi4-lite-slave-dma/synth
```

| 腳本 | 內容 |
|---|---|
| `synth_xc7.ys` | `synth_xilinx -family xc7 -noiopad -noclkbuf`（out-of-context IP 合成，不插 I/O buffer 與 BUFG），先跑階層式取得各模組資源，再 flatten 取總數與邏輯深度 |
| `synth_generic.ys` | `synth -flatten`，Yosys 內建閘庫 |

輸出（`synth/logs/`）：`synth_xc7.log`、`stat_xc7_hier.txt`、`stat_xc7_flat.txt`、`ltp_xc7.txt`、`synth_generic.log`、`stat_generic.txt`、`ltp_generic.txt`。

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
| Fmax / WNS | **待驗證** | Yosys 沒有 STA。做法：Vivado 2023.x 以上，`synth_design -mode out_of_context -part xc7a35tcpg236-1`，加 `create_clock -period 10 [get_ports aclk]`，看 `report_timing_summary` 的 WNS |
| Vivado 的 LUT/FF 數 | **待驗證** | 上表是 Yosys 的對應結果。Vivado 的 LUT 合併與 INV 吸收不同，數字會有差異 |
| P&R 後面積 | **待驗證** | 沒有跑 place & route |
| ASIC 面積（µm²） | **待驗證** | 需要 standard cell liberty（例如 SkyWater 130 或 Nangate 45），用 `dfflibmap` + `abc -liberty` 對應後 `stat -liberty` |

不提供預估的 MHz 數字：沒有 STA 就給頻率會是猜的。
