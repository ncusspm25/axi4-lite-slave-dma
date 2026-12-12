// =============================================================================
// axi_dma_top.sv
// -----------------------------------------------------------------------------
// Integration top: AXI4-Lite register file + AXI4 master DMA engine.
// Used for system-level simulation (tb/axi4_master_dma_tb.sv) and synthesis.
// =============================================================================
module axi_dma_top #(
  parameter int ID_W = 4
) (
  input  logic            aclk,
  input  logic            aresetn,

  // AXI4-Lite slave (CPU side)
  input  logic [11:0]     s_awaddr,
  input  logic [2:0]      s_awprot,
  input  logic            s_awvalid,
  output logic            s_awready,
  input  logic [31:0]     s_wdata,
  input  logic [3:0]      s_wstrb,
  input  logic            s_wvalid,
  output logic            s_wready,
  output logic [1:0]      s_bresp,
  output logic            s_bvalid,
  input  logic            s_bready,
  input  logic [11:0]     s_araddr,
  input  logic [2:0]      s_arprot,
  input  logic            s_arvalid,
  output logic            s_arready,
  output logic [31:0]     s_rdata,
  output logic [1:0]      s_rresp,
  output logic            s_rvalid,
  input  logic            s_rready,

  // AXI4 master (memory side)
  output logic [ID_W-1:0] m_arid,
  output logic [31:0]     m_araddr,
  output logic [7:0]      m_arlen,
  output logic [2:0]      m_arsize,
  output logic [1:0]      m_arburst,
  output logic            m_arvalid,
  input  logic            m_arready,
  input  logic [ID_W-1:0] m_rid,
  input  logic [31:0]     m_rdata,
  input  logic [1:0]      m_rresp,
  input  logic            m_rlast,
  input  logic            m_rvalid,
  output logic            m_rready,
  output logic [ID_W-1:0] m_awid,
  output logic [31:0]     m_awaddr,
  output logic [7:0]      m_awlen,
  output logic [2:0]      m_awsize,
  output logic [1:0]      m_awburst,
  output logic            m_awvalid,
  input  logic            m_awready,
  output logic [31:0]     m_wdata,
  output logic [3:0]      m_wstrb,
  output logic            m_wlast,
  output logic            m_wvalid,
  input  logic            m_wready,
  input  logic [ID_W-1:0] m_bid,
  input  logic [1:0]      m_bresp,
  input  logic            m_bvalid,
  output logic            m_bready,

  output logic            irq
);

  logic        dma_start, dma_busy, dma_done, dma_err;
  logic [31:0] dma_src, dma_dst, dma_len;
  logic [3:0]  dma_burst_m1;

  axi4_lite_slave #(.ADDR_W(12)) u_regs (
    .aclk, .aresetn,
    .s_awaddr, .s_awprot, .s_awvalid, .s_awready,
    .s_wdata, .s_wstrb, .s_wvalid, .s_wready,
    .s_bresp, .s_bvalid, .s_bready,
    .s_araddr, .s_arprot, .s_arvalid, .s_arready,
    .s_rdata, .s_rresp, .s_rvalid, .s_rready,
    .dma_start, .dma_src, .dma_dst, .dma_len, .dma_burst_m1,
    .dma_busy, .dma_done, .dma_err,
    .irq
  );

  axi4_master_dma #(.ID_W(ID_W)) u_dma (
    .aclk, .aresetn,
    .start(dma_start), .src(dma_src), .dst(dma_dst), .len(dma_len),
    .burst_m1(dma_burst_m1),
    .busy(dma_busy), .done(dma_done), .err(dma_err),
    .m_arid, .m_araddr, .m_arlen, .m_arsize, .m_arburst, .m_arvalid, .m_arready,
    .m_rid, .m_rdata, .m_rresp, .m_rlast, .m_rvalid, .m_rready,
    .m_awid, .m_awaddr, .m_awlen, .m_awsize, .m_awburst, .m_awvalid, .m_awready,
    .m_wdata, .m_wstrb, .m_wlast, .m_wvalid, .m_wready,
    .m_bid, .m_bresp, .m_bvalid, .m_bready
  );

endmodule
