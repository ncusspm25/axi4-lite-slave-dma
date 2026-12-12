# 專案報告：AXI4-Lite Slave 暫存器檔案 + AXI4 Master DMA

> 撰寫日期 2026-12-11。報告中每個數字都來自 repo 內的 log（`sim/logs/`、`synth/logs/`），表格旁註明出處。沒有跑出來的項目一律標「待驗證」。

## 1. 專案簡介

目標是展示一個 IP 從規格到合成的完整流程：

1. **規格**（[SPEC.md](../SPEC.md)）：介面表、暫存器表、時序、錯誤回應、狀態機、假設與限制。
2. **RTL**（`rtl/`）：AXI4-Lite slave 暫存器檔案 + AXI4 master DMA，全部可合成，Verilator `-Wall` 零警告，Yosys 合成無 latch。
3. **驗證**（`tb/`、`sim/`）：兩個自我檢查 testbench、隨機 backpressure、AXI 記憶體模型、burst 序列參考模型、錯誤注入、功能覆蓋 bins、Verilator line/branch/toggle 覆蓋率，再用 mutation 檢查確認 testbench 真的抓得到 bug。
4. **波形**（`make -C sim wave`）：4 個短情境輸出 VCD，畫成 SVG 放在 `docs/img/`。
5. **合成與佈局繞線**（`synth/`）：Yosys 0.33 的 Xilinx 7-series 與製程無關兩種合成 flow；另外用 nextpnr-ecp5 0.6 在 Lattice ECP5 上跑佈局繞線，得到實際的時序數字。

## 2. 架構

```
          CPU (AXI4-Lite master)
                  │
                  ▼
 ┌────────────────────────────────────┐
 │ axi4_lite_slave                    │
 │  AW buf ─┐                         │       dma_start (pulse)
 │  W  buf ─┴─► write decode ─► regs ─┼──────► dma_src/dst/len/burst_m1
 │  AR ─► read mux ─► R reg           │◄────── dma_busy / dma_done / dma_err
 │  INT_STATUS (W1C) & INT_EN ─► irq  │
 └────────────────────────────────────┘
                                         ┌──────────────────────────────────┐
                                         │ axi4_master_dma                  │
                                         │  IDLE→CALC→AR→R→WR→B→(CALC|FIN)  │
                                         │  chunk = min(rem, burst,         │
                                         │              src 4KB, dst 4KB)   │
                                         │  16×32b buffer (LUTRAM)          │
                                         └───────────────┬──────────────────┘
                                                         │ AXI4 master
                                                         ▼
                                                    memory / interconnect
```

DMA 狀態機：

| 狀態 | 做什麼 | 離開條件 |
|---|---|---|
| IDLE | 等 `start`，鎖存 src/dst/len/burst | `start` → CALC |
| CALC | 算下一段長度；剩餘 0 就結束 | → AR 或 FIN |
| AR | `arvalid=1`，位址/長度保持不變 | `arready` → R |
| R | `rready=1`，資料寫入緩衝，記錄 RRESP | 最後一拍 → WR（有錯 → FIN） |
| WR | `awvalid`、`wvalid` 同時送，各自握手 | AW 與最後一拍 W 都完成 → B |
| B | `bready=1` | OK → CALC；錯誤 → FIN |
| FIN | `done`（與 `err`）脈衝一拍 | → IDLE |

## 3. 設計決策

| 決策 | 選擇 | 理由 | 代價 |
|---|---|---|---|
| 資料寬度 | 32 bit | 控制路徑與資料路徑一致，方便驗證 | 頻寬受限 |
| AXI4-Lite 緩衝 | AW、W 各一級 | AW/W 可任意先後到達，符合協定且邏輯小 | 連續寫入吞吐量約每 2 拍一筆 |
| READY 產生 | 只看內部 flop（`awready=!aw_full` 等） | 沒有 valid→ready 組合路徑，不會形成組合迴路 | 少一拍延遲 |
| 錯誤回應 | SLVERR：未映射、寫唯讀、忙碌時 START | slave 自己能判斷的錯誤都回報，軟體容易除錯 | — |
| 中斷 | 準位中斷，INT_STATUS W1C，同拍 set 優先 | 不會掉事件 | 軟體必須清除 |
| Burst 長度 | 1–16 可設定，INCR | 緩衝 16×32 bit 可放進 6 個 LUTRAM | 沒用到 AXI4 的 256 拍上限 |
| 4KB 邊界 | 每段取 min(剩餘, burst, src 餘量, dst 餘量) | src 與 dst 對齊不同時兩邊都安全 | 最長組合路徑就在這（見 §7） |
| 傳輸方式 | store-and-forward，讀寫不重疊 | 一次只有一筆交易在匯流排上，錯誤處理單純 | 吞吐量約理論值一半（§5.5 實測） |
| 錯誤處理 | RRESP 錯誤仍收完整段（協定要求），跳過寫出 | 不會留下未完成的 burst | 不會部分寫入錯誤段 |
| 對齊 | 位址/長度低 2 位元硬接 0 | 去掉窄傳輸與 byte lane 對齊邏輯 | 不支援非對齊搬運 |
| 狀態編碼 | `localparam` 而非 `enum` | Yosys 0.33 等舊版工具相容性 | 可讀性略差 |
| 重置 | 同步、低態有效；資料緩衝不重置 | 緩衝不重置才能推成 LUTRAM | — |

## 4. 遇到的問題和解法

| # | 問題 | 怎麼發現 | 解法 |
|---|---|---|---|
| 1 | Verilator 5.020 `--binary` 產生的 `main()` 不寫 `coverage.dat`，`+verilator+coverage+file+` 這個 runtime 參數也還不存在 | 第一次跑完找不到 coverage 檔，搜尋產生的 main | 自己寫 `sim/sim_main.cpp`（`--timing` 事件迴圈 + `coveragep()->write()`），Makefile 改用 `--cc --exe --build` |
| 2 | Testbench 在 `initial` 區塊內寫 `int x = expr;`，SystemVerilog 視為 static 變數，只在時間 0 初始化一次 | 寫完 review 時發現，跑之前就修掉 | 宣告與賦值分開；另外 `before` 是 SV 保留字，改名 |
| 3 | Slave TB 的協定檢查器回報「BVALID dropped before BREADY」 | 第一次跑 slave TB 出現 1 個錯誤 | 原因在 TB 不在 RTL：檢查器在 negedge 取樣 `bready`，BFM 也在同一個 negedge 改 `bready`，兩個 process 順序不定。改成 negedge+2ns 取樣。之後用 mutation M7（真的讓 BVALID 提早掉）確認檢查器仍抓得到 |
| 4 | Verilator 報 DMA chunk 計算的三個 `if` 分支 0 次命中，但參考模型證明每個 AR/AW 長度都對，「被 4KB 切割」的 bin 也有命中 | 看 `cov_report.py` 列出的未覆蓋點 | 這是 Verilator 5.020 對 `always_comb` 內連續覆寫的 if 計數問題；把三段 min 改寫成明確的 mux 鏈（`c_rem`→`c_src`→`chunk`），硬體相同、更直白。branch 覆蓋率因此到 100%，但要說清楚：這三個點改成了 toggle 點，不是突然「被測到」 |
| 5 | Yosys 0.33 不支援 function 內的 `return` | 合成第一行就 syntax error | 改用 Verilog-2001 寫法（對 function 名稱賦值） |
| 6 | Yosys `ltp -noff` 印出大量「Detected loop」 | 合成 log | `-noff` 不認得 Xilinx `FDRE` 和 `$_SDFF*`，路徑穿過 FF。改成明確選取（排除 FD* 與 RAM32M）。另外 `check -assert` 通過、Verilator lint 也沒有 UNOPTFLAT，確認不是真的組合迴路 |
| 7 | xc7 合成有 343 個 INV | 看 stat 覺得太多 | 解析 netlist：289 個是 `aresetn` 反相後各自接到每顆 FF 的 R/S 腳（Yosys 沒共用）。報告保留原始數字並說明 |

## 5. 驗證結果

### 5.1 Testbench 結果（seed = 1）

| Testbench | 檢查數 | 錯誤 | 結果 | log |
|---|---:|---:|---|---|
| `axi4_lite_slave_tb` | 2,458 | 0 | PASS | `sim/logs/slave_tb.log` |
| `axi4_master_dma_tb` | 58,289 | 0 | PASS | `sim/logs/dma_tb.log` |

「檢查數」是 testbench 內每次呼叫 `check()` 的次數（讀值比對、回應碼、協定規則、資料記分板等）。

### 5.2 功能覆蓋率

Verilator 不支援 `covergroup`，所以功能覆蓋用 testbench 內具名的計數器 bins 實作，結束時印出每個 bin 的命中次數。

| Testbench | Bins | 命中 | 代表性 bins |
|---|---:|---:|---|
| Slave | 30 | 30（100%） | 每個暫存器讀/寫、三種 SLVERR、部分 WSTRB、AW/W 三種先後、B/R backpressure、AW 被擋、irq DONE/ERR、W1C、set/clear 同拍 |
| DMA | 55 | 55（100%） | AR、AW 各 16 種 burst 長度、長度 0、單段/多段、src/dst 4KB 切割、剛好結束在 4KB、四個通道各自 stall、R 中途空拍、AW/W 三種先後、RRESP/BRESP 錯誤、忙碌時 START、背靠背、無/重度 backpressure、高位址位元 |

這 85 個 bins 是我自己定義的覆蓋目標，100% 只代表這些情境都發生過，不代表沒有其他沒想到的情境。

### 5.3 RTL 程式碼覆蓋率（Verilator `--coverage-line --coverage-toggle`）

兩個 testbench 的結果合併；testbench 本身用 `verilator coverage_off` 排除，只算 RTL。暫存器檔案在兩個 TB 都有實例，`cov_report.py` 以原始碼位置合併（任一實例命中即算）。

| 檔案 | Line | Branch | Toggle |
|---|---|---|---|
| `axi4_lite_slave.sv` | 29/29（100%） | 28/28（100%） | 443/464（95.5%） |
| `axi4_master_dma.sv` | 9/10（90.0%） | 28/28（100%） | 367/450（81.6%） |
| `axi_dma_top.sv` | — | — | 291/409（71.1%） |
| **全部 RTL** | **38/39（97.4%）** | **56/56（100%）** | **1101/1323（83.2%）** |

出處：`sim/logs/coverage_summary.txt`。同一個檔案第一行還有 `verilator_coverage --annotate` 自己印的「Total coverage (251/303) 82.00%」。那是 `verilator_coverage` 對標註結果的整體統計，計算口徑和上表（分檔案、分類型、跨實例合併）不同，所以數字不一樣。兩個數字都保留在 log 裡，報告以上表的分類數字為準。

沒覆蓋到的部分，以及原因：

| 未覆蓋 | 原因 | 判斷 |
|---|---|---|
| `axi4_master_dma.sv` 的 `default: state_q <= S_IDLE` | 3-bit 狀態只用 7 個值，`default` 是防呆，正常操作到不了 | 刻意保留，不為了覆蓋率移除 |
| `m_arid/m_awid/m_rid/m_bid`、`*prot`、`*size` 等固定值訊號 | 設計上接常數或忽略，不會翻轉 | 結構性，無法也不需要覆蓋 |
| `len`/`dma_len`/`rem_q` 高位元 | 測試最長 300 words（1200 bytes）；要翻轉 bit 31 得搬 2 GB | 結構性限制，已記錄 |
| top 層 `s_rdata` 部分位元 | DMA TB 只讀 STATUS / INT_STATUS，高位元恆為 0（slave TB 有完整覆蓋這些位元） | 可接受 |

### 5.4 Mutation 檢查（testbench 抓不抓得到 bug）

`sim/mutation_test.py` 把 RTL 複製到暫存目錄，每次植入一個 bug、重編、重跑對應 testbench。testbench 回報 FAIL 才算「抓到」。

| # | 植入的 bug | Testbench | 結果 | 第一個報錯 |
|---|---|---|---|---|
| M1 | DMA 忽略 SRC 的 4KB 邊界 | dma | 抓到 | `AR: burst crosses 4KB (addr=00000ff0 beats=16)` |
| M2 | DMA 忽略 RRESP 錯誤 | dma | 抓到 | `INT_STATUS.ERR=0 expected 1` |
| M3 | DMA 不前進來源位址 | dma | 抓到 | `data mismatch: 36 of 37 words` |
| M4 | DMA 永遠寫出緩衝第 0 筆 | dma | 抓到 | `data mismatch: 1 of 2 words` |
| M5 | W1C 清除壓過同拍的 set（事件遺失） | slave | 抓到 | `read 0x018 data=00000000 exp=00000001` |
| M6 | 忙碌時仍接受 START | slave | 抓到 | `write 0x000 resp=0 exp=2` |
| M7 | 沒等 BREADY 就放掉 BVALID | slave | 抓到 | `BVALID dropped before BREADY` |
| M8 | 忽略 WSTRB | slave | 抓到 | `read 0x01c data=77fc0f08 exp=65d5e308` |

**MUTATION SCORE：8 / 8**（出處：`sim/logs/mutation.log`）。M5 只有 1 個檢查失敗，代表 set/clear 同拍這個情境只靠一個定向測試撐著，是之後值得加強隨機化的地方。

### 5.5 DMA 效能（實測，無 backpressure）

| 傳輸 | Burst | 從 START 寫入完成到 irq | 平均 |
|---|---|---:|---:|
| 1 KB（256 words） | 16 beats | 562 cycles | 1.82 bytes/cycle |
| 1 KB（256 words） | 4 beats | 706 cycles | 1.45 bytes/cycle |

出處：`sim/logs/dma_tb.log`（D5）。32-bit AXI 單方向上限是 4 bytes/cycle；因為讀寫不重疊，理論上限約 2 bytes/cycle，16-beat 實測 1.82 bytes/cycle 符合這個預期。要更快就得讓讀下一段與寫上一段重疊（需要兩個緩衝，或 ping-pong）。

### 5.6 波形

`make -C sim wave` 用 `--trace` 另外編一份 DMA testbench（不影響上面的覆蓋率結果），只跑 4 個短情境，輸出 `sim/logs/wave_dma.vcd`，再由 `sim/wave_svg.py` 畫成 SVG。這次執行 191 個檢查、0 錯誤（`sim/logs/wave_dma.log`）。

| 情境 | 圖 | 從 START 寫入完成到 irq |
|---|---|---:|
| AXI4-Lite 設定暫存器、START、讀狀態、W1C | [wave_lite_program.svg](img/wave_lite_program.svg) | — |
| W1：8 words、4-beat burst、無 backpressure | [wave_w1_burst.svg](img/wave_w1_burst.svg) | 24 cycles |
| W2：SRC 0x0FF8 起 6 words，跨 4 KB 切成 2 + 4 beats | [wave_w2_4kb_split.svg](img/wave_w2_4kb_split.svg) | 20 cycles |
| W3：同 W1，每個通道 50% READY/VALID | [wave_w3_backpressure.svg](img/wave_w3_backpressure.svg) | 38 cycles |
| W4：RRESP = SLVERR，收完 burst、不寫、ERR | [wave_w4_rresp_error.svg](img/wave_w4_rresp_error.svg) | 7 cycles |

從 W1 可以直接看到 store-and-forward 的代價：R 的 4 拍收完才進 WR 送 AW/W，再等 B，下一段才開始讀，所以讀寫通道不會同時忙。W3 裡 READY 拉低時，VALID 與資料都保持不變。

## 6. 合成結果（Yosys 0.33 + nextpnr-ecp5 0.6）

細節與做法見 [synth/README.md](../synth/README.md)。

| 項目 | Xilinx 7-series（`synth_xilinx`，OOC） | Generic（`synth`） |
|---|---:|---:|
| LUT | 328 | — |
| FF | 329 | 841（含 512 個緩衝用 FF） |
| CARRY4 | 39 | — |
| LUTRAM（RAM32M） | 6 | — |
| 組合閘 | — | 1,695 |
| Latch | 0 | 0 |
| 最長組合路徑 | 11 cells | 35 gates |
| Fmax | **待驗證**（沒有 Vivado） | 不適用 |

各模組（xc7，階層式）：`axi4_lite_slave` 143 LUT / 215 FF；`axi4_master_dma` 185 LUT / 114 FF / 39 CARRY4 / 6 RAM32M。

**Lattice ECP5 佈局繞線**（LFE5U-25F，速度等級 6，`--out-of-context`，目標 100 MHz，出處 `synth/logs/fmax_ecp5.txt`）：

| 項目 | 結果 |
|---|---|
| 資源（nextpnr 打包後） | 883 LUT4（3%）、329 FF（1%）；Yosys 對應為 659 LUT4、88 CCU2C、8 DPR16X4 |
| 佈局繞線後 Fmax，seed 1–5 | 77.81 / 76.34 / 78.32 / 71.27 / 77.43 MHz |
| 最低 / 平均 | 71.27 / 76.23 MHz，**100 MHz 目標未達成** |
| 關鍵路徑延遲組成（seed 1） | 12.85 ns：邏輯 5.9 ns、繞線 7.0 ns |

ECP5 是本機能用免費工具跑完佈局繞線的 FPGA，這個頻率不能換算成 Xilinx 的頻率。

## 7. 關鍵路徑與改進方向

`ltp` 找到的最長路徑：`rem_q` → `min(rem, burst)` → `min(…, src_room)` → `min(…, dst_room)` → `beats_q`，也就是 CALC 狀態的三段比較鏈。ECP5 佈局繞線的 5 個 seed 也都把關鍵路徑報在這裡（`bmax_q` → `c_rem` 的 30-bit 比較進位鏈 → `c_src` → `chunk` → `beats_q`），所以這條路徑限制了目前的 71–78 MHz。可行的改法：

1. 在 B 狀態更新位址時，同時把下一段的 `src_room`/`dst_room` 算好存進暫存器，CALC 只剩一段比較。
2. 讀寫重疊（ping-pong 緩衝）提高吞吐量。
3. 支援多筆 outstanding 讀取（不同 ID）以隱藏記憶體延遲。

## 8. 如何重現

```bash
make -C sim                      # lint + slave_tb + dma_tb + coverage
python3 sim/mutation_test.py     # mutation 檢查
make -C sim wave                 # 波形 VCD + docs/img/*.svg
make -C synth                    # Yosys 合成 + ECP5 佈局繞線
```

Windows：在前面加 `wsl`，路徑用 `/mnt/h/axi4-lite-slave-dma/...`。

測試環境：WSL2 Ubuntu 24.04、Verilator 5.020、Yosys 0.33、nextpnr-ecp5 0.6、g++、Python 3。

## 9. 待驗證清單

| 項目 | 現況 | 下一步 |
|---|---|---|
| Xilinx Fmax / WNS | 待驗證（ECP5 已有佈局繞線數字，見 §6） | Vivado OOC 合成 + `create_clock` |
| Vivado LUT/FF 數 | 待驗證 | 同上；Yosys 數字僅供參考 |
| Xilinx place & route | 沒有做（只有 ECP5） | Vivado |
| 100 MHz 時序收斂 | 未達成（ECP5 最高 78.32 MHz） | 依 §7 第 1 點把 4KB 剩餘量提前算好 |
| ASIC 面積 | 待驗證 | 需要 standard cell liberty |
| 形式驗證（SVA / SBY） | 沒有做 | 用 SymbiYosys 證明 AXI 握手規則與 4KB 性質 |
| 其他 seed | 只記錄 seed = 1 | `make -C sim SEED=<n>` 多跑幾個 |
| 第三方 AXI VIP 交叉驗證 | 沒有做 | 本專案的記憶體模型與檢查器是自己寫的，可能和 RTL 有相同的理解錯誤 |

## 10. 履歷三行（英文）

> Designed an AXI4-Lite register file and an AXI4 burst DMA engine in SystemVerilog (4 KB-boundary-safe INCR bursts up to 16 beats, full ready/valid backpressure, SLVERR/irq handling), from a one-page spec to synthesizable RTL.
> Built self-checking Verilator testbenches with an AXI memory model, randomized backpressure, a burst-sequence reference model and error injection; 85/85 functional bins hit, 100% RTL branch coverage, and 8/8 injected RTL bugs detected.
> Synthesized with Yosys (Xilinx 7-series: 328 LUTs, 329 FFs, 6 LUTRAMs, no latches) and placed-and-routed on Lattice ECP5 with nextpnr (71–78 MHz post-route over 5 seeds), tracing the critical path to the chunk-length min() chain.
