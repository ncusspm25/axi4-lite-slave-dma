// =============================================================================
// axi4_master_dma.sv
// -----------------------------------------------------------------------------
// Simple memory-to-memory DMA engine with an AXI4 master port.
//
//   * 32-bit data, 32-bit address, INCR bursts of 4-byte beats.
//   * Store-and-forward: read one burst (<= 16 beats) into an internal buffer,
//     then write the same burst to the destination. Reads and writes never
//     overlap, so there is at most one outstanding transaction on the bus.
//   * Burst length per chunk = min(remaining words, programmed burst length,
//     words to the next 4 KB boundary of SRC, words to the next 4 KB boundary
//     of DST). Therefore no burst ever crosses a 4 KB boundary (AXI rule).
//   * Every VALID is held with stable payload until its READY (AXI rule), so
//     any amount of slave backpressure is tolerated.
//   * Error handling: RRESP != OKAY -> the burst is still fully drained (AXI
//     requires it), the write is skipped, and the transfer ends with err.
//     BRESP != OKAY -> the transfer ends with err.
//   * done pulses for one cycle at the end of every transfer (also on error);
//     err pulses in the same cycle when the transfer failed.
//   * Length 0 -> done immediately, no bus traffic.
//
// Reset: synchronous, active-low (aresetn), single clock domain (aclk).
// =============================================================================
module axi4_master_dma #(
  parameter int ID_W = 4
) (
  input  logic            aclk,
  input  logic            aresetn,

  // ---------------- control (from register file) ----------------
  input  logic            start,       // 1-cycle pulse, ignored when busy
  input  logic [31:0]     src,         // byte address, [1:0] ignored
  input  logic [31:0]     dst,         // byte address, [1:0] ignored
  input  logic [31:0]     len,         // bytes, [1:0] ignored
  input  logic [3:0]      burst_m1,    // max burst length - 1
  output logic            busy,
  output logic            done,        // 1-cycle pulse
  output logic            err,         // 1-cycle pulse together with done

  // ---------------- AXI4 read address channel ----------------
  output logic [ID_W-1:0] m_arid,
  output logic [31:0]     m_araddr,
  output logic [7:0]      m_arlen,
  output logic [2:0]      m_arsize,
  output logic [1:0]      m_arburst,
  output logic            m_arvalid,
  input  logic            m_arready,
  // ---------------- AXI4 read data channel ----------------
  input  logic [ID_W-1:0] m_rid,
  input  logic [31:0]     m_rdata,
  input  logic [1:0]      m_rresp,
  input  logic            m_rlast,
  input  logic            m_rvalid,
  output logic            m_rready,
  // ---------------- AXI4 write address channel ----------------
  output logic [ID_W-1:0] m_awid,
  output logic [31:0]     m_awaddr,
  output logic [7:0]      m_awlen,
  output logic [2:0]      m_awsize,
  output logic [1:0]      m_awburst,
  output logic            m_awvalid,
  input  logic            m_awready,
  // ---------------- AXI4 write data channel ----------------
  output logic [31:0]     m_wdata,
  output logic [3:0]      m_wstrb,
  output logic            m_wlast,
  output logic            m_wvalid,
  input  logic            m_wready,
  // ---------------- AXI4 write response channel ----------------
  input  logic [ID_W-1:0] m_bid,
  input  logic [1:0]      m_bresp,
  input  logic            m_bvalid,
  output logic            m_bready
);

  // ---------------------------------------------------------------------------
  // State encoding (localparam instead of enum for broad tool support)
  // ---------------------------------------------------------------------------
  localparam logic [2:0] S_IDLE = 3'd0;   // wait for start
  localparam logic [2:0] S_CALC = 3'd1;   // compute next chunk length
  localparam logic [2:0] S_AR   = 3'd2;   // issue read burst address
  localparam logic [2:0] S_R    = 3'd3;   // receive read beats into buffer
  localparam logic [2:0] S_WR   = 3'd4;   // issue AW and stream W beats
  localparam logic [2:0] S_B    = 3'd5;   // wait for write response
  localparam logic [2:0] S_FIN  = 3'd6;   // signal completion

  localparam int MAX_BEATS = 16;          // buffer depth = max burst length

  logic [2:0]  state_q;
  logic [29:0] src_w_q, dst_w_q;          // word addresses
  logic [29:0] rem_q;                     // remaining words
  logic [4:0]  bmax_q;                    // programmed burst length (1..16)
  logic [4:0]  beats_q;                   // beats in the current chunk (1..16)
  logic [3:0]  cnt_q;                     // beat index inside the chunk
  logic        aw_done_q, w_done_q;       // AW / last W accepted
  logic        err_q;                     // error seen in this transfer
  logic [31:0] dbuf_q [MAX_BEATS];        // burst buffer

  // ---------------------------------------------------------------------------
  // Chunk length: min(rem, bmax, src room to 4 KB, dst room to 4 KB)
  // ---------------------------------------------------------------------------
  logic [10:0] src_room, dst_room;        // 1..1024 words to the 4 KB boundary
  logic [4:0]  c_rem, c_src, chunk;       // three-stage min() mux chain
  assign src_room = 11'd1024 - {1'b0, src_w_q[9:0]};
  assign dst_room = 11'd1024 - {1'b0, dst_w_q[9:0]};

  assign c_rem = (rem_q    < 30'(bmax_q)) ? rem_q[4:0]    : bmax_q;
  assign c_src = (src_room < 11'(c_rem))  ? src_room[4:0] : c_rem;
  assign chunk = (dst_room < 11'(c_src))  ? dst_room[4:0] : c_src;

  // ---------------------------------------------------------------------------
  // Handshakes
  // ---------------------------------------------------------------------------
  logic ar_hs, r_hs, aw_hs, w_hs, b_hs, last_beat;
  assign ar_hs     = m_arvalid && m_arready;
  assign r_hs      = m_rvalid  && m_rready;
  assign aw_hs     = m_awvalid && m_awready;
  assign w_hs      = m_wvalid  && m_wready;
  assign b_hs      = m_bvalid  && m_bready;
  assign last_beat = ({1'b0, cnt_q} == beats_q - 5'd1);

  // ---------------------------------------------------------------------------
  // Main FSM
  // ---------------------------------------------------------------------------
  always_ff @(posedge aclk) begin
    if (!aresetn) begin
      state_q   <= S_IDLE;
      src_w_q   <= '0;
      dst_w_q   <= '0;
      rem_q     <= '0;
      bmax_q    <= 5'd16;
      beats_q   <= 5'd1;
      cnt_q     <= '0;
      aw_done_q <= 1'b0;
      w_done_q  <= 1'b0;
      err_q     <= 1'b0;
    end else begin
      unique case (state_q)
        S_IDLE: begin
          if (start) begin
            src_w_q <= src[31:2];
            dst_w_q <= dst[31:2];
            rem_q   <= len[31:2];
            bmax_q  <= {1'b0, burst_m1} + 5'd1;
            err_q   <= 1'b0;
            state_q <= S_CALC;
          end
        end

        S_CALC: begin
          if (rem_q == '0) begin
            state_q <= S_FIN;
          end else begin
            beats_q <= chunk;
            cnt_q   <= '0;
            state_q <= S_AR;
          end
        end

        S_AR: begin
          if (ar_hs) state_q <= S_R;
        end

        S_R: begin
          if (r_hs) begin
            if (m_rresp[1]) err_q <= 1'b1;        // SLVERR / DECERR
            cnt_q <= cnt_q + 4'd1;
            if (last_beat) begin
              cnt_q     <= '0;
              aw_done_q <= 1'b0;
              w_done_q  <= 1'b0;
              // Skip the write if any read beat failed.
              state_q   <= (err_q || m_rresp[1]) ? S_FIN : S_WR;
            end
          end
        end

        S_WR: begin
          if (aw_hs) aw_done_q <= 1'b1;
          if (w_hs) begin
            cnt_q <= cnt_q + 4'd1;
            if (last_beat) w_done_q <= 1'b1;
          end
          // Both the address and the last data beat have been accepted.
          if ((aw_done_q || aw_hs) && (w_done_q || (w_hs && last_beat)))
            state_q <= S_B;
        end

        S_B: begin
          if (b_hs) begin
            if (m_bresp[1]) begin
              err_q   <= 1'b1;
              state_q <= S_FIN;
            end else begin
              src_w_q <= src_w_q + 30'(beats_q);
              dst_w_q <= dst_w_q + 30'(beats_q);
              rem_q   <= rem_q   - 30'(beats_q);
              state_q <= S_CALC;
            end
          end
        end

        S_FIN: begin
          state_q <= S_IDLE;
        end

        default: state_q <= S_IDLE;            // unreachable, safe recovery
      endcase
    end
  end

  // Burst buffer write port (data path, no reset needed).
  always_ff @(posedge aclk) begin
    if (state_q == S_R && r_hs) dbuf_q[cnt_q] <= m_rdata;
  end

  // ---------------------------------------------------------------------------
  // Outputs
  // ---------------------------------------------------------------------------
  assign busy = (state_q != S_IDLE);
  assign done = (state_q == S_FIN);
  assign err  = (state_q == S_FIN) && err_q;

  // AR
  assign m_arid    = '0;
  assign m_araddr  = {src_w_q, 2'b00};
  assign m_arlen   = {3'b000, beats_q - 5'd1};
  assign m_arsize  = 3'b010;                   // 4 bytes per beat
  assign m_arburst = 2'b01;                    // INCR
  assign m_arvalid = (state_q == S_AR);
  // R
  assign m_rready  = (state_q == S_R);
  // AW
  assign m_awid    = '0;
  assign m_awaddr  = {dst_w_q, 2'b00};
  assign m_awlen   = {3'b000, beats_q - 5'd1};
  assign m_awsize  = 3'b010;
  assign m_awburst = 2'b01;
  assign m_awvalid = (state_q == S_WR) && !aw_done_q;
  // W
  assign m_wdata   = dbuf_q[cnt_q];
  assign m_wstrb   = 4'hF;
  assign m_wlast   = last_beat;
  assign m_wvalid  = (state_q == S_WR) && !w_done_q;
  // B
  assign m_bready  = (state_q == S_B);

  // Unused inputs: RID/BID (single ID), RLAST (beat counter is used instead;
  // the testbench checks that RLAST matches), RRESP[0]/BRESP[0] (EXOKAY n/a).
  logic unused_ok;
  assign unused_ok = &{1'b0, m_rid, m_bid, m_rlast, m_rresp[0], m_bresp[0],
                       src[1:0], dst[1:0], len[1:0]};

endmodule
