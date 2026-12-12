// =============================================================================
// axi4_lite_slave.sv
// -----------------------------------------------------------------------------
// AXI4-Lite slave register file that controls axi4_master_dma.
//
//   * 32-bit data, ADDR_W-bit byte address (default 12 bits = 4 KB window)
//   * AW and W are buffered independently (one entry each), so they may arrive
//     in any order or in the same cycle.
//   * One outstanding write and one outstanding read (AXI4-Lite does not need
//     more for a control-register block).
//   * Ready signals depend only on internal flops: no combinational
//     valid->ready path, so there is no risk of a combinational loop.
//   * SLVERR for: unmapped address, write to a read-only register, and
//     START while the DMA is busy.
//
// Register map (word offsets; addr[1:0] are ignored):
//   0x00 CTRL       [0] START (W1, self-clearing, reads 0), [11:8] BURST_M1
//   0x04 STATUS     [0] BUSY                                   (RO)
//   0x08 SRC_ADDR   [31:2]                                     (RW)
//   0x0C DST_ADDR   [31:2]                                     (RW)
//   0x10 XFER_LEN   [31:2] bytes                               (RW)
//   0x14 INT_EN     [0] DONE_EN, [1] ERR_EN                    (RW)
//   0x18 INT_STATUS [0] DONE,    [1] ERR                       (W1C)
//   0x1C SCRATCH    [31:0]                                     (RW)
//   0x20 VERSION    [31:0]                                     (RO)
//
// Reset: synchronous, active-low (aresetn), single clock domain (aclk).
// =============================================================================
module axi4_lite_slave #(
  parameter int          ADDR_W  = 12,
  parameter logic [31:0] VERSION = 32'h0001_0000
) (
  input  logic              aclk,
  input  logic              aresetn,

  // ---------------- AXI4-Lite write address channel ----------------
  input  logic [ADDR_W-1:0] s_awaddr,
  input  logic [2:0]        s_awprot,   // accepted, not used
  input  logic              s_awvalid,
  output logic              s_awready,
  // ---------------- AXI4-Lite write data channel -------------------
  input  logic [31:0]       s_wdata,
  input  logic [3:0]        s_wstrb,
  input  logic              s_wvalid,
  output logic              s_wready,
  // ---------------- AXI4-Lite write response channel ---------------
  output logic [1:0]        s_bresp,
  output logic              s_bvalid,
  input  logic              s_bready,
  // ---------------- AXI4-Lite read address channel -----------------
  input  logic [ADDR_W-1:0] s_araddr,
  input  logic [2:0]        s_arprot,   // accepted, not used
  input  logic              s_arvalid,
  output logic              s_arready,
  // ---------------- AXI4-Lite read data channel --------------------
  output logic [31:0]       s_rdata,
  output logic [1:0]        s_rresp,
  output logic              s_rvalid,
  input  logic              s_rready,

  // ---------------- DMA control / status ---------------------------
  output logic              dma_start,     // 1-cycle pulse
  output logic [31:0]       dma_src,
  output logic [31:0]       dma_dst,
  output logic [31:0]       dma_len,       // bytes, multiple of 4
  output logic [3:0]        dma_burst_m1,  // burst length - 1 (0..15)
  input  logic              dma_busy,
  input  logic              dma_done,      // 1-cycle pulse at end of transfer
  input  logic              dma_err,       // 1-cycle pulse with dma_done on error

  output logic              irq            // level interrupt
);

  // ---------------------------------------------------------------------------
  // Constants
  // ---------------------------------------------------------------------------
  localparam logic [1:0] RESP_OKAY   = 2'b00;
  localparam logic [1:0] RESP_SLVERR = 2'b10;

  localparam int IDX_W = ADDR_W - 2;          // word index width
  localparam logic [IDX_W-1:0] IDX_CTRL       = IDX_W'(0);
  localparam logic [IDX_W-1:0] IDX_STATUS     = IDX_W'(1);
  localparam logic [IDX_W-1:0] IDX_SRC        = IDX_W'(2);
  localparam logic [IDX_W-1:0] IDX_DST        = IDX_W'(3);
  localparam logic [IDX_W-1:0] IDX_LEN        = IDX_W'(4);
  localparam logic [IDX_W-1:0] IDX_INT_EN     = IDX_W'(5);
  localparam logic [IDX_W-1:0] IDX_INT_STATUS = IDX_W'(6);
  localparam logic [IDX_W-1:0] IDX_SCRATCH    = IDX_W'(7);
  localparam logic [IDX_W-1:0] IDX_VERSION    = IDX_W'(8);

  // Byte-strobe merge: replace only the enabled byte lanes.
  // (Function-name assignment instead of "return": Yosys 0.33 compatibility.)
  function automatic logic [31:0] apply_strb(input logic [31:0] old_v,
                                             input logic [31:0] new_v,
                                             input logic [3:0]  strb);
    for (int i = 0; i < 4; i++) begin
      apply_strb[i*8 +: 8] = strb[i] ? new_v[i*8 +: 8] : old_v[i*8 +: 8];
    end
  endfunction

  // ---------------------------------------------------------------------------
  // Architectural registers
  // ---------------------------------------------------------------------------
  logic [3:0]  burst_m1_q;
  logic [31:0] src_q, dst_q, len_q, scratch_q;
  logic [1:0]  int_en_q, int_status_q;

  // ---------------------------------------------------------------------------
  // Write path: one-entry AW buffer + one-entry W buffer
  // ---------------------------------------------------------------------------
  logic              aw_full_q, w_full_q;
  logic [ADDR_W-1:0] aw_addr_q;
  logic [31:0]       w_data_q;
  logic [3:0]        w_strb_q;

  assign s_awready = !aw_full_q;
  assign s_wready  = !w_full_q;

  // A write executes when both halves are present and the B channel is free.
  logic             do_write;
  logic [IDX_W-1:0] w_idx;
  assign do_write = aw_full_q && w_full_q && !s_bvalid;
  assign w_idx    = aw_addr_q[ADDR_W-1:2];

  // Decode of the pending write (combinational, used only when do_write).
  logic       wr_err;        // response is SLVERR
  logic       wr_start;      // START requested and allowed
  logic [1:0] w1c_mask;      // INT_STATUS bits to clear
  always_comb begin
    wr_err   = 1'b0;
    wr_start = 1'b0;
    w1c_mask = 2'b00;
    unique case (w_idx)
      IDX_CTRL: begin
        if (w_strb_q[0] && w_data_q[0]) begin
          if (dma_busy) wr_err   = 1'b1;   // START while busy -> rejected
          else          wr_start = 1'b1;
        end
      end
      IDX_INT_STATUS: begin
        if (w_strb_q[0]) w1c_mask = w_data_q[1:0];
      end
      IDX_SRC, IDX_DST, IDX_LEN, IDX_INT_EN, IDX_SCRATCH: ;  // plain RW
      default: wr_err = 1'b1;   // STATUS / VERSION (RO) and unmapped
    endcase
  end

  always_ff @(posedge aclk) begin
    if (!aresetn) begin
      aw_full_q    <= 1'b0;
      w_full_q     <= 1'b0;
      aw_addr_q    <= '0;
      w_data_q     <= '0;
      w_strb_q     <= '0;
      s_bvalid     <= 1'b0;
      s_bresp      <= RESP_OKAY;
      burst_m1_q   <= 4'hF;          // default: 16-beat bursts
      src_q        <= '0;
      dst_q        <= '0;
      len_q        <= '0;
      scratch_q    <= '0;
      int_en_q     <= '0;
      dma_start    <= 1'b0;
    end else begin
      dma_start <= 1'b0;             // default: pulse lasts one cycle

      // Capture AW / W independently.
      if (s_awvalid && s_awready) begin
        aw_full_q <= 1'b1;
        aw_addr_q <= s_awaddr;
      end
      if (s_wvalid && s_wready) begin
        w_full_q <= 1'b1;
        w_data_q <= s_wdata;
        w_strb_q <= s_wstrb;
      end

      // Release the B response once accepted.
      if (s_bvalid && s_bready) s_bvalid <= 1'b0;

      // Execute the buffered write.
      if (do_write) begin
        aw_full_q <= 1'b0;
        w_full_q  <= 1'b0;
        s_bvalid  <= 1'b1;
        s_bresp   <= wr_err ? RESP_SLVERR : RESP_OKAY;

        if (!wr_err) begin
          unique case (w_idx)
            IDX_CTRL: begin
              if (w_strb_q[1]) burst_m1_q <= w_data_q[11:8];
              dma_start <= wr_start;
            end
            // Address/length registers: bits [1:0] are hard-wired to zero.
            IDX_SRC:     src_q     <= apply_strb(src_q, w_data_q, w_strb_q) & ~32'h3;
            IDX_DST:     dst_q     <= apply_strb(dst_q, w_data_q, w_strb_q) & ~32'h3;
            IDX_LEN:     len_q     <= apply_strb(len_q, w_data_q, w_strb_q) & ~32'h3;
            IDX_INT_EN:  if (w_strb_q[0]) int_en_q <= w_data_q[1:0];
            IDX_SCRATCH: scratch_q <= apply_strb(scratch_q, w_data_q, w_strb_q);
            default: ;               // INT_STATUS handled below
          endcase
        end
      end
    end
  end

  // INT_STATUS: set by DMA events, cleared by W1C. Set wins over clear when
  // both happen in the same cycle, so no event is ever lost.
  always_ff @(posedge aclk) begin
    if (!aresetn) begin
      int_status_q <= 2'b00;
    end else begin
      int_status_q <= (int_status_q & ~(do_write ? w1c_mask : 2'b00))
                    | {dma_err, dma_done};
    end
  end

  assign irq = |(int_status_q & int_en_q);

  // ---------------------------------------------------------------------------
  // Read path: AR accepted only when the R channel is empty.
  // ---------------------------------------------------------------------------
  logic [IDX_W-1:0] r_idx;
  logic [31:0]      rd_data;
  logic             rd_err;
  assign r_idx     = s_araddr[ADDR_W-1:2];
  assign s_arready = !s_rvalid;

  always_comb begin
    rd_data = 32'h0;
    rd_err  = 1'b0;
    unique case (r_idx)
      IDX_CTRL:       rd_data = {20'h0, burst_m1_q, 8'h0};   // START reads 0
      IDX_STATUS:     rd_data = {31'h0, dma_busy};
      IDX_SRC:        rd_data = src_q;
      IDX_DST:        rd_data = dst_q;
      IDX_LEN:        rd_data = len_q;
      IDX_INT_EN:     rd_data = {30'h0, int_en_q};
      IDX_INT_STATUS: rd_data = {30'h0, int_status_q};
      IDX_SCRATCH:    rd_data = scratch_q;
      IDX_VERSION:    rd_data = VERSION;
      default:        rd_err  = 1'b1;                        // unmapped
    endcase
  end

  always_ff @(posedge aclk) begin
    if (!aresetn) begin
      s_rvalid <= 1'b0;
      s_rdata  <= '0;
      s_rresp  <= RESP_OKAY;
    end else begin
      if (s_arvalid && s_arready) begin
        s_rvalid <= 1'b1;
        s_rdata  <= rd_data;
        s_rresp  <= rd_err ? RESP_SLVERR : RESP_OKAY;
      end else if (s_rvalid && s_rready) begin
        s_rvalid <= 1'b0;
      end
    end
  end

  // ---------------------------------------------------------------------------
  // Outputs to the DMA engine
  // ---------------------------------------------------------------------------
  assign dma_src      = src_q;
  assign dma_dst      = dst_q;
  assign dma_len      = len_q;
  assign dma_burst_m1 = burst_m1_q;

  // Unused inputs (kept for AXI4-Lite port completeness).
  logic unused_ok;
  assign unused_ok = &{1'b0, s_awprot, s_arprot, aw_addr_q[1:0], s_araddr[1:0]};

endmodule
