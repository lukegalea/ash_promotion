`timescale 1ns/1ps
`default_nettype none

// ============================================================================
// mister_axi_adapter — AXI-Lite master (fabric side) to Avalon-MM slave.
//
// The Cyclone V HPS-to-FPGA *lightweight* bridge presents the fabric with an
// AXI master; the engine (`table_engine`) speaks the plain Avalon-MM slave
// contract of W6a (32-bit data, word addresses, no waitrequest,
// readdatavalid exactly one clock after a one-cycle read). This module is the
// only glue between the two.
//
//   * HPS address map: the CPU sees this adapter's inputs at the lightweight
//     bridge window 0xFF200000..; the AXI address is the byte offset inside
//     that window. The engine's register file is word-addressed, so a CPU
//     access to 0xFF200000 + 4*R drives avm_address = R (bits [ADDR_BITS+1:2]
//     of the AXI address). The W6b register map needs word addresses up to
//     0xAF, hence ADDR_BITS = 8 (256 word slots, byte offsets to 0x3FF).
//   * 32-bit single-beat transfers only, which is exactly what an armv7
//     /dev/mem 32-bit load/store produces (the W6b daemon does nothing else).
//   * One transaction in flight per direction at a time: aw/w are accepted
//     independently (each channel releases on its own handshake), a write
//     dispatches when both are held, and a read is not accepted while a write
//     is assembled or in flight. AXI responses (OKAY) are one per committed
//     transaction; reads never overtake writes.
//   * The read timing is matched to the engine: avm_read is high for exactly
//     one clock, avm_readdatavalid is sampled the next clock, and rvalid
//     holds with the captured word until rready.
//
// Single clock domain (the HPS-to-FPGA interface clock clocks both the
// bridge master and this adapter): no CDC anywhere.
// ============================================================================

module mister_axi_adapter #(
    // engine word-address width (8 => words 0x00..0xFF)
    parameter int unsigned ADDR_BITS = 8
) (
    input  wire         clk,
    input  wire         rst,                 // synchronous, active high

    // AXI-Lite write address channel
    input  wire [31:0]  axi_awaddr,
    input  wire         axi_awvalid,
    output logic        axi_awready,
    // AXI-Lite write data channel
    input  wire [31:0]  axi_wdata,
    input  wire         axi_wvalid,
    output logic        axi_wready,
    // AXI-Lite write response channel
    output logic [1:0]  axi_bresp,
    output logic        axi_bvalid,
    input  wire         axi_bready,

    // AXI-Lite read address channel
    input  wire [31:0]  axi_araddr,
    input  wire         axi_arvalid,
    output logic        axi_arready,
    // AXI-Lite read data channel
    output logic [31:0] axi_rdata,
    output logic [1:0]  axi_rresp,
    output logic        axi_rvalid,
    input  wire         axi_rready,

    // Avalon-MM slave (the engine's interface)
    output logic [ADDR_BITS-1:0] avm_address,
    output logic                 avm_read,
    output logic                 avm_write,
    output logic [31:0]          avm_writedata,
    input  wire [31:0]           avm_readdata,
    input  wire                  avm_readdatavalid
);

  localparam logic [1:0] AXI_OKAY = 2'd0;

  // --- latched request state ------------------------------------------------
  reg        aw_held;                    // write address accepted, write not dispatched
  reg        w_held;                     // write data accepted,   write not dispatched
  reg        b_pending;                  // a write response is owed
  reg        ar_held;                    // read address accepted, read not dispatched
  reg        rd_active;                  // avm_read pulsed, readdatavalid expected next clock
  reg        r_pending;                  // a read response is owed
  reg [ADDR_BITS-1:0] waddr_q;
  reg [ADDR_BITS-1:0] raddr_q;
  reg [31:0] wdata_q;
  reg [31:0] rdata_q;

  // byte address inside the lightweight window -> engine word address
  wire [ADDR_BITS-1:0] aw_word = axi_awaddr[ADDR_BITS+1:2];
  wire [ADDR_BITS-1:0] ar_word = axi_araddr[ADDR_BITS+1:2];

  // --- channel handshakes -----------------------------------------------------
  // aw/w are accepted the moment their channel presents a beat (the engine is
  // never the bottleneck at human write rates); ar is refused while a write
  // is assembled, a read is in flight or its response is owed.
  assign axi_awready = !aw_held;
  assign axi_wready  = !w_held;
  assign axi_arready = !ar_held && !rd_active && !r_pending && !(aw_held && w_held);

  wire aw_hs = axi_awvalid && axi_awready;
  wire w_hs  = axi_wvalid  && axi_wready;
  wire ar_hs = axi_arvalid && axi_arready;

  // --- dispatch -----------------------------------------------------------------
  // A write dispatches when both halves are held and its response slot is
  // free; a read dispatches when nothing else claims the Avalon port and no
  // write is waiting (writes go first; a single CPU master never starves).
  wire write_go = aw_held && w_held && !b_pending;
  wire read_go  = ar_held && !rd_active && !r_pending && !write_go;

  assign avm_address   = write_go ? waddr_q : raddr_q;
  assign avm_write     = write_go;
  assign avm_read      = read_go;
  assign avm_writedata = wdata_q;

  assign axi_bresp    = AXI_OKAY;
  assign axi_bvalid   = b_pending;
  assign axi_rresp    = AXI_OKAY;
  assign axi_rvalid   = r_pending;
  assign axi_rdata    = rdata_q;

  // readdatavalid lands exactly one clock after the avm_read pulse
  wire rd_done = rd_active && avm_readdatavalid;

  always_ff @(posedge clk) begin
    if (rst) begin
      aw_held   <= 1'b0;
      w_held    <= 1'b0;
      b_pending <= 1'b0;
      ar_held   <= 1'b0;
      rd_active <= 1'b0;
      r_pending <= 1'b0;
      waddr_q   <= '0;
      raddr_q   <= '0;
      wdata_q   <= '0;
      rdata_q   <= '0;
    end else begin
      if (aw_hs) begin
        aw_held <= 1'b1;
        waddr_q <= aw_word;
      end
      if (w_hs) begin
        w_held  <= 1'b1;
        wdata_q <= axi_wdata;
      end
      if (ar_hs) begin
        ar_held <= 1'b1;
        raddr_q <= ar_word;
      end

      if (write_go) begin
        aw_held   <= 1'b0;
        w_held    <= 1'b0;
        b_pending <= 1'b1;
      end
      if (read_go) begin
        ar_held   <= 1'b0;
        rd_active <= 1'b1;
      end
      if (rd_done) begin
        rd_active <= 1'b0;
        r_pending <= 1'b1;
        rdata_q   <= avm_readdata;
      end
      if (b_pending && axi_bready) begin
        b_pending <= 1'b0;
      end
      if (r_pending && axi_rready) begin
        r_pending <= 1'b0;
      end
    end
  end

endmodule
