// =============================================================================
// axi4_lite_slave_tb.sv  --  self-checking testbench for axi4_lite_slave
// -----------------------------------------------------------------------------
// * The TB is the AXI4-Lite master; the DMA side (busy/done/err) is driven by
//   the TB as well, so the register file is tested in isolation.
// * Timing discipline (race-free with Verilator --timing): the TB changes
//   inputs only right after a falling edge, waits #1 for combinational
//   settling, and samples VALID&&READY there. That value is exactly what the
//   DUT will see at the next rising edge.
// * A golden register model checks every read; every response code is checked.
// * Functional coverage = explicit named bins, printed at the end.
// =============================================================================
`timescale 1ns/1ps
// verilator coverage_off
module axi4_lite_slave_tb;

  // ---------------------------------------------------------------------------
  // Clock / reset
  // ---------------------------------------------------------------------------
  logic aclk = 1'b0;
  logic aresetn = 1'b0;
  always #5 aclk = ~aclk;

  int unsigned cyc = 0;
  always @(posedge aclk) cyc <= cyc + 1;

  // ---------------------------------------------------------------------------
  // DUT
  // ---------------------------------------------------------------------------
  logic [11:0] awaddr = '0;  logic awvalid = 0; logic awready;
  logic [31:0] wdata  = '0;  logic [3:0] wstrb = '0; logic wvalid = 0; logic wready;
  logic [1:0]  bresp;        logic bvalid; logic bready = 0;
  logic [11:0] araddr = '0;  logic arvalid = 0; logic arready;
  logic [31:0] rdata;        logic [1:0] rresp; logic rvalid; logic rready = 0;
  logic        dma_start;    logic [31:0] dma_src, dma_dst, dma_len; logic [3:0] dma_burst_m1;
  logic        dma_busy = 0, dma_done = 0, dma_err = 0;
  logic        irq;

  axi4_lite_slave dut (
    .aclk, .aresetn,
    .s_awaddr(awaddr), .s_awprot(3'b000), .s_awvalid(awvalid), .s_awready(awready),
    .s_wdata(wdata), .s_wstrb(wstrb), .s_wvalid(wvalid), .s_wready(wready),
    .s_bresp(bresp), .s_bvalid(bvalid), .s_bready(bready),
    .s_araddr(araddr), .s_arprot(3'b000), .s_arvalid(arvalid), .s_arready(arready),
    .s_rdata(rdata), .s_rresp(rresp), .s_rvalid(rvalid), .s_rready(rready),
    .dma_start, .dma_src, .dma_dst, .dma_len, .dma_burst_m1,
    .dma_busy, .dma_done, .dma_err, .irq
  );

  // ---------------------------------------------------------------------------
  // Scoreboard state
  // ---------------------------------------------------------------------------
  localparam logic [1:0] OKAY = 2'b00, SLVERR = 2'b10;
  localparam logic [11:0] A_CTRL = 12'h000, A_STATUS = 12'h004, A_SRC = 12'h008,
                          A_DST = 12'h00C, A_LEN = 12'h010, A_INT_EN = 12'h014,
                          A_INT_ST = 12'h018, A_SCRATCH = 12'h01C, A_VERSION = 12'h020;

  int errors = 0;
  int checks = 0;
  int start_pulses = 0;
  always @(posedge aclk) if (aresetn && dma_start) start_pulses <= start_pulses + 1;

  // Golden model of the readable registers.
  logic [31:0] m_ctrl, m_src, m_dst, m_len, m_int_en, m_int_st, m_scratch;

  function automatic logic [31:0] merge(input logic [31:0] o, input logic [31:0] n,
                                        input logic [3:0] s);
    logic [31:0] r;
    for (int i = 0; i < 4; i++) r[i*8 +: 8] = s[i] ? n[i*8 +: 8] : o[i*8 +: 8];
    return r;
  endfunction

  task automatic check(input bit cond, input string msg);
    checks++;
    if (!cond) begin
      errors++;
      $display("[%0t] ERROR: %s", $time, msg);
    end
  endtask

  // ---------------------------------------------------------------------------
  // Functional coverage bins
  // ---------------------------------------------------------------------------
  localparam int NB = 30;
  int    cov [NB];
  string cov_name [NB];
  initial begin
    cov_name[0]  = "wr CTRL";          cov_name[1]  = "wr SRC";
    cov_name[2]  = "wr DST";           cov_name[3]  = "wr LEN";
    cov_name[4]  = "wr INT_EN";        cov_name[5]  = "wr INT_STATUS (W1C)";
    cov_name[6]  = "wr SCRATCH";       cov_name[7]  = "rd CTRL";
    cov_name[8]  = "rd STATUS";        cov_name[9]  = "rd SRC/DST/LEN";
    cov_name[10] = "rd INT_EN";        cov_name[11] = "rd INT_STATUS";
    cov_name[12] = "rd SCRATCH";       cov_name[13] = "rd VERSION";
    cov_name[14] = "SLVERR wr RO reg"; cov_name[15] = "SLVERR wr unmapped";
    cov_name[16] = "SLVERR rd unmapped"; cov_name[17] = "SLVERR START while busy";
    cov_name[18] = "partial WSTRB";    cov_name[19] = "AW before W";
    cov_name[20] = "W before AW";      cov_name[21] = "AW and W same cycle";
    cov_name[22] = "B backpressure (bvalid&&!bready)";
    cov_name[23] = "R backpressure (rvalid&&!rready)";
    cov_name[24] = "irq from DONE";    cov_name[25] = "irq from ERR";
    cov_name[26] = "irq cleared by W1C"; cov_name[27] = "set+clear same cycle";
    cov_name[28] = "START pulse";      cov_name[29] = "AW stalled (awvalid&&!awready)";
    for (int i = 0; i < NB; i++) cov[i] = 0;
  end

  // Passive monitors for bins that are properties of the bus over time.
  // Sampled at negedge+2ns: after the BFM has driven this cycle's inputs, so
  // the values are exactly those the DUT sees at the next rising edge.
  always @(negedge aclk) begin
    #2;
    if (aresetn) begin
      if (bvalid && !bready)   cov[22]++;
      if (rvalid && !rready)   cov[23]++;
      if (awvalid && !awready) cov[29]++;
    end
  end

  // ---------------------------------------------------------------------------
  // Protocol checks on the DUT outputs (sampled at negedge = stable values)
  // ---------------------------------------------------------------------------
  logic        bvalid_d = 0, rvalid_d = 0, bready_d = 0, rready_d = 0;
  logic [1:0]  bresp_d;
  logic [31:0] rdata_d;
  logic [1:0]  rresp_d;
  always @(negedge aclk) begin
    #2;                                        // see note above
    if (aresetn) begin
      // Once VALID is high it must stay high (with stable payload) until READY.
      if (bvalid_d && !bready_d) begin
        check(bvalid, "BVALID dropped before BREADY");
        check(bresp == bresp_d, "BRESP changed while waiting");
      end
      if (rvalid_d && !rready_d) begin
        check(rvalid, "RVALID dropped before RREADY");
        check(rdata == rdata_d && rresp == rresp_d, "RDATA/RRESP changed while waiting");
      end
    end
    bvalid_d = bvalid; bready_d = bready; bresp_d = bresp;
    rvalid_d = rvalid; rready_d = rready; rdata_d = rdata; rresp_d = rresp;
  end

  // ---------------------------------------------------------------------------
  // AXI4-Lite master BFM
  // ---------------------------------------------------------------------------
  int unsigned aw_hs_cyc, w_hs_cyc;

  task automatic send_aw(input logic [11:0] addr, input int dly);
    bit hs;
    repeat (dly) @(negedge aclk);
    awaddr = addr; awvalid = 1'b1;
    do begin #1; hs = awready; @(negedge aclk); end while (!hs);
    aw_hs_cyc = cyc;
    awvalid = 1'b0; awaddr = 12'($urandom);    // garbage when not valid
  endtask

  task automatic send_w(input logic [31:0] data, input logic [3:0] strb, input int dly);
    bit hs;
    repeat (dly) @(negedge aclk);
    wdata = data; wstrb = strb; wvalid = 1'b1;
    do begin #1; hs = wready; @(negedge aclk); end while (!hs);
    w_hs_cyc = cyc;
    wvalid = 1'b0; wdata = $urandom; wstrb = 4'($urandom);
  endtask

  task automatic get_b(input int dly, output logic [1:0] resp);
    bit hs;
    repeat (dly) @(negedge aclk);
    bready = 1'b1;
    do begin #1; hs = bvalid; resp = bresp; @(negedge aclk); end while (!hs);
    bready = 1'b0;
  endtask

  task automatic axil_write(input logic [11:0] addr, input logic [31:0] data,
                            input logic [3:0] strb, input int aw_dly, input int w_dly,
                            input int b_dly, output logic [1:0] resp);
    fork
      send_aw(addr, aw_dly);
      send_w(data, strb, w_dly);
    join
    if (aw_hs_cyc < w_hs_cyc)      cov[19]++;
    else if (w_hs_cyc < aw_hs_cyc) cov[20]++;
    else                           cov[21]++;
    get_b(b_dly, resp);
  endtask

  task automatic axil_read(input logic [11:0] addr, input int ar_dly, input int r_dly,
                           output logic [31:0] data, output logic [1:0] resp);
    bit hs;
    repeat (ar_dly) @(negedge aclk);
    araddr = addr; arvalid = 1'b1;
    do begin #1; hs = arready; @(negedge aclk); end while (!hs);
    arvalid = 1'b0; araddr = $urandom;
    repeat (r_dly) @(negedge aclk);
    rready = 1'b1;
    do begin #1; hs = rvalid; data = rdata; resp = rresp; @(negedge aclk); end while (!hs);
    rready = 1'b0;
  endtask

  // Random delays: mostly 0, sometimes a few cycles.
  function automatic int rdly();
    return ($urandom_range(0, 3) == 0) ? $urandom_range(1, 4) : 0;
  endfunction

  task automatic wr(input logic [11:0] a, input logic [31:0] d, input logic [3:0] s,
                    input logic [1:0] exp_resp);
    logic [1:0] r;
    axil_write(a, d, s, rdly(), rdly(), rdly(), r);
    check(r == exp_resp, $sformatf("write 0x%03h resp=%0d exp=%0d", a, r, exp_resp));
  endtask

  task automatic rd_check(input logic [11:0] a, input logic [31:0] exp_d,
                          input logic [1:0] exp_resp);
    logic [31:0] d; logic [1:0] r;
    axil_read(a, rdly(), rdly(), d, r);
    check(r == exp_resp, $sformatf("read 0x%03h resp=%0d exp=%0d", a, r, exp_resp));
    check(d == exp_d, $sformatf("read 0x%03h data=%08h exp=%08h", a, d, exp_d));
  endtask

  // Expected value of a read, from the golden model.
  task automatic expect_rd(input logic [11:0] a, output logic [31:0] d, output logic [1:0] r);
    r = OKAY;
    case (a[11:2])
      10'd0: d = m_ctrl;
      10'd1: d = {31'b0, dma_busy};
      10'd2: d = m_src;
      10'd3: d = m_dst;
      10'd4: d = m_len;
      10'd5: d = m_int_en;
      10'd6: d = m_int_st;
      10'd7: d = m_scratch;
      10'd8: d = 32'h0001_0000;
      default: begin d = 32'h0; r = SLVERR; end
    endcase
  endtask

  // Apply a write to the golden model and return the expected response.
  task automatic model_wr(input logic [11:0] a, input logic [31:0] d, input logic [3:0] s,
                          output logic [1:0] r);
    r = OKAY;
    case (a[11:2])
      10'd0: begin
        if (s[0] && d[0] && dma_busy) r = SLVERR;
        else if (s[1]) m_ctrl = {20'b0, d[11:8], 8'b0};
      end
      10'd2: m_src     = merge(m_src, d, s) & ~32'h3;
      10'd3: m_dst     = merge(m_dst, d, s) & ~32'h3;
      10'd4: m_len     = merge(m_len, d, s) & ~32'h3;
      10'd5: if (s[0]) m_int_en = {30'b0, d[1:0]};
      10'd6: if (s[0]) m_int_st = m_int_st & ~{30'b0, d[1:0]};
      10'd7: m_scratch = merge(m_scratch, d, s);
      default: r = SLVERR;                     // STATUS, VERSION, unmapped
    endcase
  endtask

  // Pulse dma_done / dma_err for one cycle (driven at negedge).
  task automatic pulse_dma(input bit d, input bit e);
    @(negedge aclk);
    dma_done = d; dma_err = e;
    @(negedge aclk);
    dma_done = 0; dma_err = 0;
    if (d) m_int_st[0] = 1'b1;
    if (e) m_int_st[1] = 1'b1;
  endtask

  // ---------------------------------------------------------------------------
  // Tests
  // ---------------------------------------------------------------------------
  logic [11:0] regs_rw [5] = '{A_SRC, A_DST, A_LEN, A_SCRATCH, A_INT_EN};

  initial begin
    logic [31:0] d, ed;
    logic [1:0]  r, er;

    $display("=== axi4_lite_slave_tb start ===");
    repeat (5) @(negedge aclk);
    aresetn = 1'b1;
    @(negedge aclk);

    // ---- T1: reset values -------------------------------------------------
    m_ctrl = 32'h0000_0F00; m_src = 0; m_dst = 0; m_len = 0;
    m_int_en = 0; m_int_st = 0; m_scratch = 0;
    for (int a = 0; a <= 8; a++) begin
      expect_rd(12'(a*4), ed, er);
      rd_check(12'(a*4), ed, er);
    end
    cov[7]++; cov[8]++; cov[9]++; cov[10]++; cov[11]++; cov[12]++; cov[13]++;
    $display("T1 reset values done");

    // ---- T2: RW registers, full strobe, random data ----------------------
    for (int i = 0; i < 40; i++) begin
      logic [11:0] a;
      a = regs_rw[$urandom_range(0, 4)];
      d = $urandom;
      model_wr(a, d, 4'hF, er);
      wr(a, d, 4'hF, er);
      expect_rd(a, ed, er);
      rd_check(a, ed, er);
      case (a)
        A_SRC: cov[1]++;  A_DST: cov[2]++;  A_LEN: cov[3]++;
        A_INT_EN: cov[4]++; A_SCRATCH: cov[6]++; default: ;
      endcase
    end
    $display("T2 RW registers done");

    // ---- T3: partial byte strobes ------------------------------------------
    for (int s = 1; s < 16; s++) begin
      d = $urandom;
      model_wr(A_SCRATCH, d, 4'(s), er);
      wr(A_SCRATCH, d, 4'(s), er);
      expect_rd(A_SCRATCH, ed, er);
      rd_check(A_SCRATCH, ed, er);
      if (s != 15) cov[18]++;
      d = $urandom;
      model_wr(A_SRC, d, 4'(s), er);
      wr(A_SRC, d, 4'(s), er);
      expect_rd(A_SRC, ed, er);
      rd_check(A_SRC, ed, er);
    end
    $display("T3 byte strobes done");

    // ---- T4: CTRL burst field + START pulse -------------------------------
    for (int b = 0; b < 16; b++) begin
      int n_start0;
      n_start0 = start_pulses;
      d = {20'b0, 4'(b), 7'b0, 1'b1};          // BURST_M1=b, START=1
      model_wr(A_CTRL, d, 4'hF, er);
      wr(A_CTRL, d, 4'hF, er);
      repeat (2) @(negedge aclk);
      check(start_pulses == n_start0 + 1, "START did not produce exactly one pulse");
      check(dma_burst_m1 == 4'(b), "dma_burst_m1 mismatch");
      check(dma_src == m_src && dma_dst == m_dst && dma_len == m_len, "DMA outputs mismatch");
      expect_rd(A_CTRL, ed, er);
      rd_check(A_CTRL, ed, er);                // START must read back 0
      cov[0]++; cov[28]++;
    end
    // CTRL write without START must not pulse.
    begin
      int n_start0;
      n_start0 = start_pulses;
      model_wr(A_CTRL, 32'h0000_0300, 4'hF, er);
      wr(A_CTRL, 32'h0000_0300, 4'hF, er);
      repeat (2) @(negedge aclk);
      check(start_pulses == n_start0, "unexpected START pulse");
    end
    $display("T4 CTRL/START done");

    // ---- T5: START while busy -> SLVERR, no pulse ---------------------------
    begin
      int n_start0;
      n_start0 = start_pulses;
      dma_busy = 1'b1;
      expect_rd(A_STATUS, ed, er);
      rd_check(A_STATUS, ed, er);              // STATUS.BUSY = 1
      model_wr(A_CTRL, 32'h0000_0001, 4'hF, er);
      check(er == SLVERR, "model: START while busy should be SLVERR");
      wr(A_CTRL, 32'h0000_0001, 4'hF, er);
      repeat (2) @(negedge aclk);
      check(start_pulses == n_start0, "START accepted while busy");
      dma_busy = 1'b0;
      cov[17]++; cov[8]++;
    end
    $display("T5 START while busy done");

    // ---- T6: read-only and unmapped addresses ------------------------------
    begin
      logic [11:0] bad [6];
      bad = '{12'h024, 12'h028, 12'h100, 12'h800, 12'hFFC, 12'h040};
      // Writes to RO registers.
      model_wr(A_STATUS, 32'hFFFF_FFFF, 4'hF, er);  wr(A_STATUS, 32'hFFFF_FFFF, 4'hF, er);
      model_wr(A_VERSION, 32'h1234_5678, 4'hF, er); wr(A_VERSION, 32'h1234_5678, 4'hF, er);
      rd_check(A_VERSION, 32'h0001_0000, OKAY);
      cov[14] += 2;
      foreach (bad[i]) begin
        model_wr(bad[i], 32'hDEAD_BEEF, 4'hF, er);
        wr(bad[i], 32'hDEAD_BEEF, 4'hF, er);
        rd_check(bad[i], 32'h0, SLVERR);
        cov[15]++; cov[16]++;
      end
      // Unaligned address bits [1:0] are ignored.
      d = $urandom;
      model_wr(A_SCRATCH | 12'h3, d, 4'hF, er);
      wr(A_SCRATCH | 12'h3, d, 4'hF, er);
      rd_check(A_SCRATCH | 12'h1, m_scratch, OKAY);
      // Nothing else may have changed.
      for (int a = 0; a <= 8; a++) begin
        expect_rd(12'(a*4), ed, er);
        rd_check(12'(a*4), ed, er);
      end
    end
    $display("T6 error responses done");

    // ---- T7: interrupts -----------------------------------------------------
    // Enable DONE only.
    model_wr(A_INT_EN, 32'h1, 4'hF, er); wr(A_INT_EN, 32'h1, 4'hF, er); cov[4]++;
    pulse_dma(1, 0);
    #1 check(irq == 1'b1, "irq should be set after DONE"); cov[24]++;
    expect_rd(A_INT_ST, ed, er); rd_check(A_INT_ST, ed, er); cov[11]++;
    model_wr(A_INT_ST, 32'h1, 4'hF, er); wr(A_INT_ST, 32'h1, 4'hF, er); cov[5]++;
    #1 check(irq == 1'b0, "irq should clear after W1C"); cov[26]++;
    // ERR with ERR_EN disabled -> no irq; then enable -> irq.
    pulse_dma(1, 1);
    model_wr(A_INT_ST, 32'h1, 4'hF, er); wr(A_INT_ST, 32'h1, 4'hF, er); // clear DONE only
    #1 check(irq == 1'b0, "irq must stay low while ERR_EN=0");
    model_wr(A_INT_EN, 32'h2, 4'hF, er); wr(A_INT_EN, 32'h2, 4'hF, er);
    #1 check(irq == 1'b1, "irq should be set from ERR"); cov[25]++;
    expect_rd(A_INT_ST, ed, er); rd_check(A_INT_ST, ed, er);
    model_wr(A_INT_ST, 32'h2, 4'hF, er); wr(A_INT_ST, 32'h2, 4'hF, er);
    #1 check(irq == 1'b0, "irq should clear after ERR W1C"); cov[26]++;
    // W1C with strobe[0]=0 must not clear.
    pulse_dma(1, 0);
    model_wr(A_INT_ST, 32'h3, 4'hE, er); wr(A_INT_ST, 32'h3, 4'hE, er);
    expect_rd(A_INT_ST, ed, er); rd_check(A_INT_ST, ed, er);
    model_wr(A_INT_ST, 32'h3, 4'hF, er); wr(A_INT_ST, 32'h3, 4'hF, er);

    // Set and clear in the same cycle: set must win. The W1C executes one
    // cycle after both AW and W are buffered; send them with no delay and
    // pulse dma_done exactly when do_write is high.
    begin
      logic [1:0] rr;
      fork
        axil_write(A_INT_ST, 32'h1, 4'hF, 0, 0, 3, rr);
        begin
          // Wait until the DUT is about to execute the write.
          do begin @(negedge aclk); #1; end while (!dut.do_write);
          dma_done = 1'b1;
          @(negedge aclk);
          dma_done = 1'b0;
        end
      join
      check(rr == OKAY, "W1C collision write resp");
      m_int_st[0] = 1'b1;                      // set wins
      expect_rd(A_INT_ST, ed, er); rd_check(A_INT_ST, ed, er);
      cov[27]++;
      model_wr(A_INT_ST, 32'h3, 4'hF, er); wr(A_INT_ST, 32'h3, 4'hF, er);
    end
    $display("T7 interrupts done");

    // ---- T8: forced orderings and heavy backpressure ----------------------
    for (int i = 0; i < 12; i++) begin
      logic [1:0] rr;
      d = $urandom;
      model_wr(A_SCRATCH, d, 4'hF, er);
      case (i % 3)
        0: axil_write(A_SCRATCH, d, 4'hF, 0, 3, 5, rr);   // AW first
        1: axil_write(A_SCRATCH, d, 4'hF, 3, 0, 5, rr);   // W first
        default: axil_write(A_SCRATCH, d, 4'hF, 0, 0, 5, rr);
      endcase
      check(rr == OKAY, "ordering write resp");
      axil_read(A_SCRATCH, 0, 6, ed, er);                 // R backpressure
      check(ed == m_scratch && er == OKAY, "ordering readback");
      cov[6]++;
    end
    // Pipelined writes: W#1 executes (B held), W#2 fills both buffers, so
    // AW#3/W#3 must stall until B#1 is accepted. Responses come back in order.
    begin
      logic [1:0] r1, r2, r3;
      fork send_aw(A_SCRATCH, 0); send_w(32'hA5A5_0001, 4'hF, 0); join
      fork send_aw(A_SRC, 0);     send_w(32'h0000_4440, 4'hF, 0); join
      fork
        send_aw(A_DST, 0);
        send_w(32'h0000_1230, 4'hF, 0);
        begin
          repeat (4) @(negedge aclk);
          #1 check(awready == 1'b0 && wready == 1'b0, "AW/W should stall while buffers are full");
          get_b(0, r1); get_b(2, r2); get_b(0, r3);
        end
      join
      m_scratch = 32'hA5A5_0001; m_src = 32'h0000_4440; m_dst = 32'h0000_1230;
      check(r1 == OKAY && r2 == OKAY && r3 == OKAY, "pipelined write resp");
      rd_check(A_SCRATCH, m_scratch, OKAY);
      rd_check(A_SRC, m_src, OKAY);
      rd_check(A_DST, m_dst, OKAY);
    end
    $display("T8 ordering/backpressure done");

    // ---- T9: constrained-random mixed traffic ------------------------------
    for (int i = 0; i < 600; i++) begin
      logic [11:0] a;
      logic [3:0]  s;
      int sel;
      sel = $urandom_range(0, 99);
      if (sel < 80) a = 12'($urandom_range(0, 8) * 4);     // mapped
      else          a = 12'($urandom_range(9, 1023) * 4);  // unmapped
      s = 4'($urandom_range(0, 15));
      d = $urandom;
      dma_busy = ($urandom_range(0, 9) == 0);
      if ($urandom_range(0, 1) == 0) begin
        if (a == A_CTRL && $urandom_range(0, 1) == 0) begin d[0] = 1'b1; s[0] = 1'b1; end
        model_wr(a, d, s, er);
        wr(a, d, s, er);
        if (er == SLVERR) begin
          if (a == A_CTRL) cov[17]++;
          else if (a == A_STATUS || a == A_VERSION) cov[14]++;
          else cov[15]++;
        end else begin
          case (a)
            A_CTRL: cov[0]++; A_SRC: cov[1]++; A_DST: cov[2]++; A_LEN: cov[3]++;
            A_INT_EN: cov[4]++; A_INT_ST: cov[5]++; A_SCRATCH: cov[6]++; default: ;
          endcase
          if (s != 4'hF && s != 4'h0) cov[18]++;
        end
      end else begin
        expect_rd(a, ed, er);
        rd_check(a, ed, er);
        if (er == SLVERR) cov[16]++;
        else case (a)
          A_CTRL: cov[7]++; A_STATUS: cov[8]++; A_SRC, A_DST, A_LEN: cov[9]++;
          A_INT_EN: cov[10]++; A_INT_ST: cov[11]++; A_SCRATCH: cov[12]++;
          A_VERSION: cov[13]++; default: ;
        endcase
      end
      dma_busy = 1'b0;
    end
    $display("T9 random traffic done (600 ops)");

    // ---- Report -------------------------------------------------------------
    begin
      int hit = 0;
      $display("");
      $display("---------------- functional coverage (axi4_lite_slave) ----------------");
      for (int i = 0; i < NB; i++) begin
        $display("  [%s] %-34s hits=%0d", (cov[i] > 0) ? "x" : " ", cov_name[i], cov[i]);
        if (cov[i] > 0) hit++;
      end
      $display("  FUNCTIONAL COVERAGE: %0d / %0d bins hit (%0d%%)", hit, NB, (hit * 100) / NB);
      $display("------------------------------------------------------------------------");
      $display("checks=%0d errors=%0d", checks, errors);
      if (errors == 0) $display("*** TEST PASSED: axi4_lite_slave_tb ***");
      else             $display("*** TEST FAILED: axi4_lite_slave_tb ***");
    end
    $finish;
  end

  // Global watchdog.
  initial begin
    #2_000_000;
    $display("*** TEST FAILED: watchdog timeout ***");
    $finish;
  end

endmodule
// verilator coverage_on
