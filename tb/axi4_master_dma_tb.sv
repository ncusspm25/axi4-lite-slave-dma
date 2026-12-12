// =============================================================================
// axi4_master_dma_tb.sv  --  system-level self-checking testbench
// -----------------------------------------------------------------------------
// DUT = axi_dma_top (axi4_lite_slave + axi4_master_dma).
//
//   CPU BFM (AXI4-Lite) --> register file --> DMA --> AXI4 memory model (TB)
//
// * AXI4 memory model: 64 KB backing store (addr[15:2]; addr[31:16] alias, so
//   high address bits can be randomized for toggle coverage), independent
//   random READY/VALID on every channel (backpressure), error injection:
//     addr[15:12] == 4'hE -> RRESP = SLVERR,  addr[15:12] == 4'hF -> BRESP = SLVERR
// * Checks:
//     - data scoreboard: destination == source snapshot, guard words untouched
//     - burst-sequence reference model: every AR/AW length must equal
//       min(remaining, burst, 4KB room of src, 4KB room of dst)
//     - AXI rules: no 4 KB crossing, SIZE=4B, INCR, WSTRB=F, WLAST position,
//       VALID/payload stable until READY, no read issued while a write is open
//     - completion: irq, INT_STATUS.DONE/ERR, STATUS.BUSY, W1C clear
// * Timing discipline: inputs change right after negedge; handshakes are
//   sampled at negedge+1 (the values the DUT sees at the next posedge).
// =============================================================================
`timescale 1ns/1ps
// verilator coverage_off
module axi4_master_dma_tb;

  logic aclk = 1'b0;
  logic aresetn = 1'b0;
  always #5 aclk = ~aclk;

  int unsigned cyc = 0;
  int wave_phase = 0;   // scenario marker for the +wave run
  always @(posedge aclk) cyc <= cyc + 1;

  // ---------------------------------------------------------------------------
  // DUT signals
  // ---------------------------------------------------------------------------
  logic [11:0] s_awaddr = '0; logic s_awvalid = 0; logic s_awready;
  logic [31:0] s_wdata = '0;  logic [3:0] s_wstrb = 4'hF; logic s_wvalid = 0; logic s_wready;
  logic [1:0]  s_bresp;       logic s_bvalid; logic s_bready = 1'b1;
  logic [11:0] s_araddr = '0; logic s_arvalid = 0; logic s_arready;
  logic [31:0] s_rdata;       logic [1:0] s_rresp; logic s_rvalid; logic s_rready = 1'b1;

  logic [3:0]  m_arid;  logic [31:0] m_araddr; logic [7:0] m_arlen; logic [2:0] m_arsize;
  logic [1:0]  m_arburst; logic m_arvalid; logic m_arready = 0;
  logic [31:0] m_rdata = '0; logic [1:0] m_rresp = '0; logic m_rlast = 0; logic m_rvalid = 0;
  logic        m_rready;
  logic [3:0]  m_awid;  logic [31:0] m_awaddr; logic [7:0] m_awlen; logic [2:0] m_awsize;
  logic [1:0]  m_awburst; logic m_awvalid; logic m_awready = 0;
  logic [31:0] m_wdata; logic [3:0] m_wstrb; logic m_wlast; logic m_wvalid; logic m_wready = 0;
  logic [1:0]  m_bresp = '0; logic m_bvalid = 0; logic m_bready;
  logic        irq;

  axi_dma_top dut (
    .aclk, .aresetn,
    .s_awaddr, .s_awprot(3'b0), .s_awvalid, .s_awready,
    .s_wdata, .s_wstrb, .s_wvalid, .s_wready,
    .s_bresp, .s_bvalid, .s_bready,
    .s_araddr, .s_arprot(3'b0), .s_arvalid, .s_arready,
    .s_rdata, .s_rresp, .s_rvalid, .s_rready,
    .m_arid, .m_araddr, .m_arlen, .m_arsize, .m_arburst, .m_arvalid, .m_arready,
    .m_rid(4'h0), .m_rdata, .m_rresp, .m_rlast, .m_rvalid, .m_rready,
    .m_awid, .m_awaddr, .m_awlen, .m_awsize, .m_awburst, .m_awvalid, .m_awready,
    .m_wdata, .m_wstrb, .m_wlast, .m_wvalid, .m_wready,
    .m_bid(4'h0), .m_bresp, .m_bvalid, .m_bready,
    .irq
  );

  // ---------------------------------------------------------------------------
  // Bookkeeping
  // ---------------------------------------------------------------------------
  localparam logic [11:0] A_CTRL = 12'h000, A_STATUS = 12'h004, A_SRC = 12'h008,
                          A_DST = 12'h00C, A_LEN = 12'h010, A_INT_EN = 12'h014,
                          A_INT_ST = 12'h018;
  int errors = 0, checks = 0;

  task automatic check(input bit cond, input string msg);
    checks++;
    if (!cond) begin
      errors++;
      $display("[%0t] ERROR: %s", $time, msg);
    end
  endtask

  // Backpressure knobs: probability (percent) that READY/VALID is offered.
  int p_arready = 100, p_rvalid = 100, p_awready = 100, p_wready = 100, p_bvalid = 100;
  function automatic bit rnd(input int p);
    return ($urandom_range(0, 99) < p);
  endfunction

  // ---------------------------------------------------------------------------
  // Functional coverage bins
  // ---------------------------------------------------------------------------
  localparam int NB = 55;
  int    cov [NB];
  string cov_name [NB];
  initial begin
    for (int i = 0; i < 16; i++) begin
      cov_name[i]      = $sformatf("AR burst len %0d", i + 1);
      cov_name[16 + i] = $sformatf("AW burst len %0d", i + 1);
    end
    cov_name[32] = "zero-length transfer";
    cov_name[33] = "single-burst transfer";
    cov_name[34] = "multi-burst transfer";
    cov_name[35] = "burst cut by SRC 4KB boundary";
    cov_name[36] = "burst cut by DST 4KB boundary";
    cov_name[37] = "burst ends exactly on 4KB";
    cov_name[38] = "AR stall (arvalid&&!arready)";
    cov_name[39] = "R gap inside burst";
    cov_name[40] = "AW stall (awvalid&&!awready)";
    cov_name[41] = "W stall (wvalid&&!wready)";
    cov_name[42] = "B wait (bready&&!bvalid)";
    cov_name[43] = "AW before first W";
    cov_name[44] = "first W before AW";
    cov_name[45] = "AW and first W same cycle";
    cov_name[46] = "RRESP SLVERR -> ERR";
    cov_name[47] = "BRESP SLVERR -> ERR";
    cov_name[48] = "irq from DONE";
    cov_name[49] = "irq from ERR";
    cov_name[50] = "START while busy -> SLVERR";
    cov_name[51] = "back-to-back transfers";
    cov_name[52] = "run with no backpressure";
    cov_name[53] = "run with heavy backpressure";
    cov_name[54] = "address bits [31:16] != 0";
    for (int i = 0; i < NB; i++) cov[i] = 0;
  end

  // ---------------------------------------------------------------------------
  // AXI4 memory model
  // ---------------------------------------------------------------------------
  logic [31:0] mem [16384];                  // 64 KB
  function automatic int widx(input logic [31:0] a);
    return int'(a[15:2]);
  endfunction
  function automatic bit rd_err_region(input logic [31:0] a); return a[15:12] == 4'hE; endfunction
  function automatic bit wr_err_region(input logic [31:0] a); return a[15:12] == 4'hF; endfunction

  // Request queues
  logic [31:0] ar_addr_q [$];  int ar_len_q [$];
  logic [31:0] aw_addr_q [$];  int aw_len_q [$];
  logic [31:0] wd_q [$];       bit wl_q [$];
  int unsigned aw_cyc_q [$], wfirst_cyc_q [$];
  int          w_beat_cnt = 0;               // beats seen in current W burst
  bit          b_pend = 0;
  int          cur_bmax = 16;                // programmed burst length

  // Reference model of the expected burst sequence.
  int exp_len_ar [$], exp_len_aw [$];
  bit chk_seq = 0;

  task automatic check_addr_phase(input string ch, input logic [31:0] a, input logic [7:0] len,
                                  input logic [2:0] size, input logic [1:0] burst);
    int beats = int'(len) + 1;
    check(a[1:0] == 2'b00, {ch, ": unaligned address"});
    check(size == 3'b010, {ch, ": SIZE != 4 bytes"});
    check(burst == 2'b01, {ch, ": BURST != INCR"});
    check(beats <= cur_bmax, $sformatf("%s: len %0d > programmed burst %0d", ch, beats, cur_bmax));
    check(int'(a[11:0]) + beats * 4 <= 4096,
          $sformatf("%s: burst crosses 4KB (addr=%08h beats=%0d)", ch, a, beats));
    if (((int'(a[11:0]) + beats * 4) % 4096) == 0) cov[37]++;
    if (a[31:16] != 16'h0) cov[54]++;
  endtask

  // ---- AR channel --------------------------------------------------------
  logic        ar_pend_d = 0; logic [31:0] ar_addr_d; logic [7:0] ar_len_d;
  initial forever begin
    @(negedge aclk);
    m_arready = rnd(p_arready);
    #1;
    if (aresetn) begin
      if (ar_pend_d) check(m_arvalid && m_araddr == ar_addr_d && m_arlen == ar_len_d,
                           "AR changed/dropped before ARREADY");
      if (m_arvalid && !m_arready) cov[38]++;
      if (m_arvalid && m_arready) begin
        check_addr_phase("AR", m_araddr, m_arlen, m_arsize, m_arburst);
        check(aw_addr_q.size() == 0 && wd_q.size() == 0 && !b_pend,
              "AR issued while a write burst is still open");
        cov[int'(m_arlen)]++;
        if (chk_seq) begin
          if (exp_len_ar.size() == 0) check(0, "unexpected extra AR burst");
          else begin
            int e;
            e = exp_len_ar.pop_front();
            check(int'(m_arlen) + 1 == e,
                  $sformatf("AR len %0d, reference model expects %0d", int'(m_arlen) + 1, e));
          end
        end
        ar_addr_q.push_back(m_araddr);
        ar_len_q.push_back(int'(m_arlen) + 1);
      end
      ar_pend_d = m_arvalid && !m_arready;
      ar_addr_d = m_araddr; ar_len_d = m_arlen;
    end
  end

  // ---- R channel ---------------------------------------------------------
  int r_beat = 0; bit r_pend = 0;
  initial forever begin
    @(negedge aclk);
    if (!r_pend) begin
      if (ar_addr_q.size() > 0 && rnd(p_rvalid)) begin
        logic [31:0] a;
        a = ar_addr_q[0] + 32'(r_beat * 4);
        m_rvalid = 1'b1;
        m_rdata  = mem[widx(a)];
        m_rresp  = rd_err_region(a) ? 2'b10 : 2'b00;
        m_rlast  = (r_beat == ar_len_q[0] - 1);
        r_pend   = 1'b1;
      end else begin
        if (ar_addr_q.size() > 0 && r_beat > 0) cov[39]++;
        m_rvalid = 1'b0;
        m_rdata  = $urandom;                 // garbage when not valid
        m_rlast  = 1'($urandom);
      end
    end
    #1;
    if (m_rvalid && m_rready) begin
      r_pend = 1'b0;
      r_beat++;
      if (r_beat == ar_len_q[0]) begin
        void'(ar_addr_q.pop_front());
        void'(ar_len_q.pop_front());
        r_beat = 0;
      end
    end
  end

  // ---- AW channel --------------------------------------------------------
  logic aw_pend_d = 0; logic [31:0] aw_addr_d; logic [7:0] aw_len_d;
  initial forever begin
    @(negedge aclk);
    m_awready = rnd(p_awready);
    #1;
    if (aresetn) begin
      if (aw_pend_d) check(m_awvalid && m_awaddr == aw_addr_d && m_awlen == aw_len_d,
                           "AW changed/dropped before AWREADY");
      if (m_awvalid && !m_awready) cov[40]++;
      if (m_awvalid && m_awready) begin
        check_addr_phase("AW", m_awaddr, m_awlen, m_awsize, m_awburst);
        cov[16 + int'(m_awlen)]++;
        if (chk_seq) begin
          if (exp_len_aw.size() == 0) check(0, "unexpected extra AW burst");
          else begin
            int e;
            e = exp_len_aw.pop_front();
            check(int'(m_awlen) + 1 == e,
                  $sformatf("AW len %0d, reference model expects %0d", int'(m_awlen) + 1, e));
          end
        end
        aw_addr_q.push_back(m_awaddr);
        aw_len_q.push_back(int'(m_awlen) + 1);
        aw_cyc_q.push_back(cyc);
      end
      aw_pend_d = m_awvalid && !m_awready;
      aw_addr_d = m_awaddr; aw_len_d = m_awlen;
    end
  end

  // ---- W channel ---------------------------------------------------------
  logic w_pend_d = 0; logic [31:0] w_data_d; logic w_last_d;
  initial forever begin
    @(negedge aclk);
    m_wready = rnd(p_wready);
    #1;
    if (aresetn) begin
      if (w_pend_d) check(m_wvalid && m_wdata == w_data_d && m_wlast == w_last_d,
                          "W changed/dropped before WREADY");
      if (m_wvalid && !m_wready) cov[41]++;
      if (m_wvalid && m_wready) begin
        check(m_wstrb == 4'hF, "WSTRB != 4'hF");
        if (w_beat_cnt == 0) wfirst_cyc_q.push_back(cyc);
        wd_q.push_back(m_wdata);
        wl_q.push_back(m_wlast);
        w_beat_cnt = m_wlast ? 0 : w_beat_cnt + 1;
      end
      w_pend_d = m_wvalid && !m_wready;
      w_data_d = m_wdata; w_last_d = m_wlast;
    end
  end

  // ---- B channel: commit write burst to memory ---------------------------
  initial forever begin
    @(negedge aclk);
    if (!b_pend) begin
      m_bvalid = 1'b0;
      if (aw_addr_q.size() > 0 && wd_q.size() >= aw_len_q[0] && rnd(p_bvalid)) begin
        logic [31:0] a; int n; bit err;
        a = aw_addr_q.pop_front();
        n = aw_len_q.pop_front();
        err = wr_err_region(a);
        for (int i = 0; i < n; i++) begin
          logic [31:0] d; bit l;
          d = wd_q.pop_front();
          l = wl_q.pop_front();
          check(l == (i == n - 1), $sformatf("WLAST wrong on beat %0d of %0d", i, n));
          if (!err) mem[widx(a + 32'(i * 4))] = d;
        end
        begin
          int unsigned ca, cw;
          ca = aw_cyc_q.pop_front();
          cw = wfirst_cyc_q.pop_front();
          if (ca < cw) cov[43]++; else if (cw < ca) cov[44]++; else cov[45]++;
        end
        m_bresp  = err ? 2'b10 : 2'b00;
        m_bvalid = 1'b1;
        b_pend   = 1'b1;
      end else if (aw_addr_q.size() > 0 && m_bready) begin
        cov[42]++;
      end
    end
    #1;
    if (m_bvalid && m_bready) b_pend = 1'b0;
  end

  // ---------------------------------------------------------------------------
  // CPU-side AXI4-Lite BFM (BREADY/RREADY tied high)
  // ---------------------------------------------------------------------------
  task automatic lite_wr(input logic [11:0] a, input logic [31:0] d, output logic [1:0] resp);
    bit aw_hs, w_hs, hs;
    @(negedge aclk);
    s_awaddr = a; s_awvalid = 1'b1; s_wdata = d; s_wvalid = 1'b1;
    while (s_awvalid || s_wvalid) begin
      #1; aw_hs = s_awvalid && s_awready; w_hs = s_wvalid && s_wready;
      @(negedge aclk);
      if (aw_hs) s_awvalid = 1'b0;
      if (w_hs)  s_wvalid  = 1'b0;
    end
    do begin #1; hs = s_bvalid; resp = s_bresp; @(negedge aclk); end while (!hs);
  endtask

  task automatic lite_rd(input logic [11:0] a, output logic [31:0] d, output logic [1:0] resp);
    bit hs;
    @(negedge aclk);
    s_araddr = a; s_arvalid = 1'b1;
    do begin #1; hs = s_arready; @(negedge aclk); end while (!hs);
    s_arvalid = 1'b0;
    do begin #1; hs = s_rvalid; d = s_rdata; resp = s_rresp; @(negedge aclk); end while (!hs);
  endtask

  task automatic wr_ok(input logic [11:0] a, input logic [31:0] d);
    logic [1:0] r;
    lite_wr(a, d, r);
    check(r == 2'b00, $sformatf("CSR write 0x%03h got resp %0d", a, r));
  endtask

  // ---------------------------------------------------------------------------
  // Transfer helper
  // ---------------------------------------------------------------------------
  // Fill the expected burst sequence (same rule as the RTL, written
  // independently here as the reference model).
  task automatic build_expected(input logic [31:0] src, input logic [31:0] dst,
                                input int words, input int bmax);
    int rem = words;
    int s = int'(src[11:0]) / 4, d = int'(dst[11:0]) / 4;
    int nb = 0;
    exp_len_ar.delete(); exp_len_aw.delete();
    while (rem > 0) begin
      int sroom = 1024 - s, droom = 1024 - d;
      int c = (rem < bmax) ? rem : bmax;
      int base = c;
      if (sroom < c) c = sroom;
      if (droom < c) c = droom;
      if (c < base && sroom == c) cov[35]++;
      if (c < base && droom == c) cov[36]++;
      exp_len_ar.push_back(c); exp_len_aw.push_back(c);
      s = (s + c) % 1024; d = (d + c) % 1024; rem -= c; nb++;
    end
    if (nb == 1) cov[33]++;
    if (nb > 1)  cov[34]++;
  endtask

  // Program and run one transfer; check data, status and interrupt.
  // exp_err: 0 = must succeed, 1 = must report ERR.
  int unsigned last_xfer_cycles;
  task automatic run_xfer(input logic [31:0] src, input logic [31:0] dst, input int words,
                          input int burst_m1, input bit exp_err);
    logic [31:0] snap [];
    logic [31:0] guard_lo, guard_hi, d;
    logic [1:0]  r;
    int unsigned t0;
    int timeout;

    snap = new[words];
    for (int i = 0; i < words; i++) snap[i] = mem[widx(src + 32'(i * 4))];
    guard_lo = mem[widx(dst - 4)];
    guard_hi = mem[widx(dst + 32'(words * 4))];

    cur_bmax = burst_m1 + 1;
    chk_seq  = !exp_err;
    if (!exp_err) build_expected(src, dst, words, burst_m1 + 1);
    if (words == 0) cov[32]++;

    wr_ok(A_SRC, src);
    wr_ok(A_DST, dst);
    wr_ok(A_LEN, 32'(words * 4));
    wr_ok(A_INT_EN, 32'h3);
    wr_ok(A_CTRL, {20'h0, 4'(burst_m1), 8'h01});
    t0 = cyc;

    timeout = 0;
    while (!irq && timeout < 200000) begin @(negedge aclk); timeout++; end
    last_xfer_cycles = cyc - t0;
    check(irq == 1'b1, $sformatf("timeout waiting for irq (src=%08h dst=%08h words=%0d)",
                                 src, dst, words));

    lite_rd(A_INT_ST, d, r);
    check(d[0] == 1'b1, "INT_STATUS.DONE not set");
    check(d[1] == exp_err, $sformatf("INT_STATUS.ERR=%0d expected %0d", d[1], exp_err));
    if (d[1]) cov[49]++; else cov[48]++;
    lite_rd(A_STATUS, d, r);
    check(d[0] == 1'b0, "STATUS.BUSY still set after completion");
    wr_ok(A_INT_ST, 32'h3);
    #1 check(irq == 1'b0, "irq not cleared by W1C");

    if (!exp_err) begin
      int bad = 0;
      for (int i = 0; i < words; i++)
        if (mem[widx(dst + 32'(i * 4))] !== snap[i]) bad++;
      check(bad == 0, $sformatf("data mismatch: %0d of %0d words (src=%08h dst=%08h)",
                                bad, words, src, dst));
      check(exp_len_ar.size() == 0 && exp_len_aw.size() == 0,
            "fewer bursts than the reference model expects");
    end
    check(mem[widx(dst - 4)] === guard_lo, "guard word below DST overwritten");
    check(mem[widx(dst + 32'(words * 4))] === guard_hi, "guard word above DST overwritten");
    chk_seq = 0;
  endtask

  task automatic set_bp(input int p);
    p_arready = p; p_rvalid = p; p_awready = p; p_wready = p; p_bvalid = p;
    if (p == 100) cov[52]++;
    if (p <= 40)  cov[53]++;
  endtask

  // Random non-overlapping source/destination inside 0x0000-0xDFFF.
  task automatic rand_regions(input int words, output logic [31:0] src, output logic [31:0] dst);
    int bytes = words * 4;
    int s, d;
    do begin
      s = $urandom_range(1, (16'hDFF0 - bytes) / 4) * 4;
      d = $urandom_range(1, (16'hDFF0 - bytes) / 4) * 4;
    end while (!((s + bytes + 4 <= d) || (d + bytes + 4 <= s)));
    src = {16'($urandom), 16'(s)};
    dst = {16'($urandom), 16'(d)};
  endtask

  // ---------------------------------------------------------------------------
  // Test sequence
  // ---------------------------------------------------------------------------
  initial begin
    logic [31:0] src, dst, d;
    logic [1:0]  r;

    $display("=== axi4_master_dma_tb start ===");
    for (int i = 0; i < 16384; i++) mem[i] = $urandom;
    repeat (5) @(negedge aclk);
    aresetn = 1'b1;
    repeat (2) @(negedge aclk);

    // ---- Waveform showcase (+wave): a few short transfers, dumped to VCD ----
    // Built with --trace by "make wave"; the normal regression never runs this.
    // wave_phase marks each scenario so tools/wave_svg.py can cut windows.
    if ($test$plusargs("wave")) begin
      $dumpfile("logs/wave_dma.vcd");
      $dumpvars(0, axi4_master_dma_tb);
      set_bp(100);
      wave_phase = 1;  // 8 words, 4-beat bursts, no backpressure
      run_xfer(32'h0000_0100, 32'h0000_3000, 8, 3, 0);
      $display("W1 [%0t] 8 words, 4-beat bursts, no backpressure: %0d cycles", $time, last_xfer_cycles);
      repeat (4) @(negedge aclk);
      wave_phase = 2;  // SRC crosses a 4 KB boundary after 2 words
      run_xfer(32'h0000_0FF8, 32'h0000_6000, 6, 15, 0);
      $display("W2 [%0t] 6 words from 0x0FF8 (4KB split 2+4): %0d cycles", $time, last_xfer_cycles);
      repeat (4) @(negedge aclk);
      wave_phase = 3;  // same as W1 with 50% READY/VALID on every channel
      set_bp(50);
      run_xfer(32'h0000_0100, 32'h0000_3400, 8, 3, 0);
      $display("W3 [%0t] 8 words, 4-beat bursts, 50%% backpressure: %0d cycles", $time, last_xfer_cycles);
      repeat (4) @(negedge aclk);
      wave_phase = 4;  // RRESP=SLVERR on the first read burst -> ERR, irq
      set_bp(100);
      run_xfer(32'h0000_E100, 32'h0000_4000, 4, 3, 1);
      $display("W4 [%0t] read error (RRESP=SLVERR): %0d cycles", $time, last_xfer_cycles);
      repeat (4) @(negedge aclk);
      wave_phase = 0;
      $display("checks=%0d errors=%0d", checks, errors);
      if (errors == 0) $display("*** WAVE RUN PASSED: axi4_master_dma_tb ***");
      else             $display("*** WAVE RUN FAILED: axi4_master_dma_tb ***");
      $finish;
    end

    // ---- D1: zero length -> DONE immediately, no bus traffic ----------------
    set_bp(100);
    run_xfer(32'h0000_1000, 32'h0000_2000, 0, 15, 0);
    $display("D1 zero-length done");

    // ---- D2: every length 1..16 with 16-beat bursts, no backpressure -------
    for (int n = 1; n <= 16; n++) run_xfer(32'h0000_0100, 32'h0000_3000 + 32'(n * 128), n, 15, 0);
    $display("D2 lengths 1..16 done");

    // ---- D3: every burst setting 1..16 on a 37-word transfer, backpressure -
    set_bp(60);
    for (int b = 0; b < 16; b++) run_xfer(32'h0000_0200, 32'h0000_5000, 37, b, 0);
    $display("D3 burst settings 1..16 done");

    // ---- D4: 4 KB boundary splits ------------------------------------------
    set_bp(100);
    run_xfer(32'h0000_0FF0, 32'h0000_6000, 20, 15, 0);   // SRC crosses at 4 words
    run_xfer(32'h0000_7000, 32'h0000_8FF4, 20, 15, 0);   // DST crosses at 3 words
    run_xfer(32'h0000_1FFC, 32'h0000_9FF8, 40, 15, 0);   // both, different offsets
    run_xfer(32'h0000_2F00, 32'h0000_AF00, 128, 15, 0);  // ends exactly on 4 KB
    $display("D4 4KB boundary done");

    // ---- D5: long transfer + throughput measurement (no backpressure) ------
    run_xfer(32'h0000_0000, 32'h0000_8000, 256, 15, 0);
    $display("D5 1 KB transfer, 16-beat bursts, no backpressure: %0d cycles from START to irq",
             last_xfer_cycles);
    run_xfer(32'h0000_0000, 32'h0000_8000, 256, 3, 0);
    $display("D5 1 KB transfer,  4-beat bursts, no backpressure: %0d cycles from START to irq",
             last_xfer_cycles);

    // ---- D6: heavy backpressure on every channel ----------------------------
    set_bp(25);
    run_xfer(32'h0000_0400, 32'h0000_C000, 100, 15, 0);
    set_bp(40);
    run_xfer(32'h0000_0FC0, 32'h0000_BFE0, 50, 7, 0);
    $display("D6 heavy backpressure done");

    // ---- D7: error injection ------------------------------------------------
    set_bp(70);
    run_xfer(32'h0000_E100, 32'h0000_4000, 24, 15, 1);   // read error on 1st burst
    run_xfer(32'h0000_DFC0, 32'h0000_4000, 40, 15, 1);   // read error on a later burst
    cov[46] += 2;
    run_xfer(32'h0000_1000, 32'h0000_F200, 24, 15, 1);   // write error
    cov[47]++;
    // After errors the engine must still work.
    run_xfer(32'h0000_1000, 32'h0000_4000, 24, 15, 0);
    $display("D7 error injection done");

    // ---- D8: START while busy -> SLVERR, transfer unaffected ----------------
    begin
      logic [31:0] snap0;
      set_bp(30);
      snap0 = mem[widx(32'h0000_0600)];
      wr_ok(A_SRC, 32'h0000_0600);
      wr_ok(A_DST, 32'h0000_D000);
      wr_ok(A_LEN, 32'd256);
      wr_ok(A_CTRL, 32'h0000_0F01);
      lite_rd(A_STATUS, d, r);
      check(d[0] == 1'b1, "STATUS.BUSY should be 1 during transfer");
      lite_wr(A_CTRL, 32'h0000_0F01, r);
      check(r == 2'b10, "START while busy should return SLVERR");
      cov[50]++;
      while (!irq) @(negedge aclk);
      wr_ok(A_INT_ST, 32'h3);
      check(mem[widx(32'h0000_D000)] == snap0, "data wrong after START-while-busy");
    end
    $display("D8 START while busy done");

    // ---- D9: back-to-back + constrained random -----------------------------
    for (int i = 0; i < 60; i++) begin
      int words, bm;
      words = ($urandom_range(0, 3) == 0) ? $urandom_range(1, 16) : $urandom_range(1, 300);
      bm    = $urandom_range(0, 15);
      set_bp($urandom_range(20, 100));
      rand_regions(words, src, dst);
      run_xfer(src, dst, words, bm, 0);
      cov[51]++;
    end
    $display("D9 random transfers done (60)");

    // ---- Report -------------------------------------------------------------
    begin
      int hit = 0;
      $display("");
      $display("---------------- functional coverage (DMA system) ----------------");
      for (int i = 0; i < NB; i++) begin
        $display("  [%s] %-34s hits=%0d", (cov[i] > 0) ? "x" : " ", cov_name[i], cov[i]);
        if (cov[i] > 0) hit++;
      end
      $display("  FUNCTIONAL COVERAGE: %0d / %0d bins hit (%0d%%)", hit, NB, (hit * 100) / NB);
      $display("-------------------------------------------------------------------");
      $display("checks=%0d errors=%0d", checks, errors);
      if (errors == 0) $display("*** TEST PASSED: axi4_master_dma_tb ***");
      else             $display("*** TEST FAILED: axi4_master_dma_tb ***");
    end
    $finish;
  end

  initial begin
    #50_000_000;
    $display("*** TEST FAILED: watchdog timeout ***");
    $finish;
  end

endmodule
// verilator coverage_on
