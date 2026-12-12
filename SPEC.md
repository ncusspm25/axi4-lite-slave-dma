# AXI4-Lite Slave Register File + AXI4 Master DMA — 設計規格（SPEC）

> 版本 v0.1（2026-12-11）。本文件是 RTL 與驗證的唯一依據；所有設計決策都列在第 5 節「假設條件與限制」。

## 1. 系統架構

```
            CPU / AXI4-Lite master
                    │  (AXI4-Lite, 32-bit data, 12-bit addr)
                    ▼
   ┌──────────────────────────────┐   start / src / dst / len / burst_len
   │ axi4_lite_slave (暫存器檔案) │ ──────────────────────────────┐
   │  CTRL STATUS SRC DST LEN ... │ ◄──── busy / done / err ──────┤
   └──────────────┬───────────────┘                               ▼
                  │ irq (level)                     ┌──────────────────────────┐
                  ▼                                 │ axi4_master_dma (DMA引擎)│
              中斷控制器                             │  FSM + 16×32b burst 緩衝 │
                                                    └────────────┬─────────────┘
                                                                 │ AXI4 (AR/R/AW/W/B)
                                                                 ▼
                                                          系統記憶體 / 互連
```

- 單一時脈域 `aclk`，同步低態重置 `aresetn`（兩個模組相同）。
- 頂層 `axi_dma_top`（rtl/axi_dma_top.sv）只負責把兩個模組接起來，供整合模擬與合成使用。

## 2. AXI4-Lite Slave（`axi4_lite_slave.sv`）

### 2.1 介面

| 訊號 | 方向 | 寬度 | 說明 |
|---|---|---|---|
| aclk / aresetn | in | 1 | 時脈 / 同步低態重置 |
| s_awaddr, s_awvalid, s_awready | in/in/out | 12/1/1 | 寫位址通道（s_awprot 接受但忽略） |
| s_wdata, s_wstrb, s_wvalid, s_wready | in/in/in/out | 32/4/1/1 | 寫資料通道，支援 byte strobe |
| s_bresp, s_bvalid, s_bready | out/out/in | 2/1/1 | 寫回應 |
| s_araddr, s_arvalid, s_arready | in/in/out | 12/1/1 | 讀位址通道 |
| s_rdata, s_rresp, s_rvalid, s_rready | out/out/out/in | 32/2/1/1 | 讀資料 / 回應 |
| dma_start（pulse）, dma_src, dma_dst, dma_len, dma_burst_m1 | out | 1/32/32/32/4 | 給 DMA 的控制 |
| dma_busy, dma_done（pulse）, dma_err（pulse） | in | 1 | DMA 回報 |
| irq | out | 1 | 準位中斷 = \|(INT_STATUS & INT_EN) |

### 2.2 暫存器表（位址解碼：`addr[11:2]`，`addr[1:0]` 忽略）

| Offset | 名稱 | 屬性 | 位元 | 重置值 | 說明 |
|---|---|---|---|---|---|
| 0x00 | CTRL | RW/W1 | [0] START（寫 1 觸發，自動清除，讀回 0）；[11:8] BURST_M1（burst 長度 −1，1–16 beats） | 0x0000_0F00 | BUSY 時寫 START → SLVERR，不啟動 |
| 0x04 | STATUS | RO | [0] BUSY | 0 | 寫入 → SLVERR |
| 0x08 | SRC_ADDR | RW | [31:2]，[1:0] 固定 0 | 0 | 來源位址（word 對齊） |
| 0x0C | DST_ADDR | RW | [31:2]，[1:0] 固定 0 | 0 | 目的位址 |
| 0x10 | XFER_LEN | RW | [31:2]，[1:0] 固定 0 | 0 | 搬運長度（byte，4 的倍數）；0 → 立即 DONE |
| 0x14 | INT_EN | RW | [0] DONE_EN、[1] ERR_EN | 0 | 中斷致能 |
| 0x18 | INT_STATUS | W1C | [0] DONE、[1] ERR | 0 | sticky，寫 1 清除 |
| 0x1C | SCRATCH | RW | [31:0] | 0 | 一般讀寫測試用 |
| 0x20 | VERSION | RO | [31:0] | 0x0001_0000 | 版本號，寫入 → SLVERR |

### 2.3 讀寫時序與錯誤回應

- AW 與 W 各有一級暫存，可任意先後到達；兩者都到齊且 B 通道空時才執行寫入，下一拍拉起 `bvalid`。
- `awready = !aw_full`、`wready = !w_full`、`arready = !rvalid`：ready 不組合依賴 valid，沒有組合迴路。
- 讀取：AR 握手後下一拍給出 `rdata/rresp`，`rvalid` 維持到 `rready`。
- 每個方向同時最多一筆未完成交易（outstanding = 1）。
- 回應：OKAY = 2'b00；未映射位址、寫唯讀暫存器、BUSY 時寫 START → SLVERR = 2'b10（寫入不生效；未映射讀回 0）。

## 3. AXI4 Master DMA（`axi4_master_dma.sv`）

### 3.1 介面

| 通道 | 訊號 | 說明 |
|---|---|---|
| AR | m_arid(0), m_araddr[31:0], m_arlen[7:0], m_arsize=3'b010, m_arburst=INCR, m_arvalid, m_arready | 讀位址 |
| R | m_rdata[31:0], m_rresp, m_rlast, m_rvalid, m_rready | 讀資料，rready 在收資料狀態恆為 1 |
| AW | m_awid(0), m_awaddr, m_awlen, m_awsize, m_awburst, m_awvalid, m_awready | 寫位址 |
| W | m_wdata, m_wstrb=4'hF, m_wlast, m_wvalid, m_wready | 寫資料 |
| B | m_bresp, m_bvalid, m_bready | 寫回應 |

### 3.2 Burst 傳輸

- 每段長度 `beats = min(剩餘 words, BURST_M1+1, 來源到 4KB 邊界的 words, 目的到 4KB 邊界的 words)`，保證任何 burst 都不跨 4KB。
- 存轉（store-and-forward）：先讀一段 burst 進 16×32-bit 緩衝，再把同一段寫出；讀寫不重疊。

### 3.3 Backpressure

- 所有 valid 一經拉起，維持到對應 ready（AXI 規則），資料與位址不變。
- 容忍 arready/awready/wready 任意延遲、rvalid 任意間隔、bvalid 任意延遲。

### 3.4 狀態機

```
IDLE ──start──► CALC ──► AR ──arready──► R ──rlast──► AW_W ──aw&w完成──► B ──bvalid──┐
  ▲               ▲  len==0                        │ rresp≠OKAY                       │
  │               └──────────── 還有剩餘 ◄──────────┼──────────────────────────────────┤
  └──────────── DONE（done/err pulse）◄─────────────┴──── 全部完成或 bresp≠OKAY ◄─────┘
```

- `rresp` 錯誤：先收完整段 burst（AXI 要求），跳過寫出，結束並回報 ERR。
- `bresp` 錯誤：結束並回報 ERR。

## 4. 驗證計畫（摘要）

- Slave TB：每個暫存器讀寫、byte strobe、未映射/唯讀 SLVERR、AW/W 先後順序、B/R backpressure、W1C 與 irq。
- DMA TB：經 AXI-Lite 程式化頂層，AXI 記憶體模型隨機 ready/valid 延遲；長度 0、1–16 beats、多段、4KB 切割、rresp/bresp 錯誤注入；記分板比對記憶體內容。
- 覆蓋率：Verilator `--coverage`（line/toggle，只算 RTL）＋TB 內功能覆蓋計數器。

## 5. 假設條件與限制（設計決策）

1. 資料寬度 32 bit；DMA 位址 32 bit；AXI4-Lite 位址 12 bit（4KB 視窗）。
2. 只支援 word 對齊位址與 4 倍數長度（低 2 bit 硬接 0），不支援非對齊或窄傳輸。
3. 最大 burst 16 beats（AXI4 允許到 256，這裡為了緩衝面積取 16），只用 INCR。
4. Outstanding：DMA 讀寫各 1 筆，且讀寫不重疊，吞吐量約為匯流排頻寬一半；這是用面積與簡潔換效能。
5. 中斷為準位型，INT_STATUS W1C 清除。
6. 單一時脈域，無 CDC；固定 ID = 0，不支援 AXI exclusive/lock/cache/prot 語意（訊號接固定值）。
7. DMA 搬運中途不可中止（無 abort）；錯誤後停止並回報。
