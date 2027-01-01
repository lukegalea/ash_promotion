`timescale 1ns/1ps
`default_nettype none

// ============================================================================
// mister_table_engine_top — the DE10-Nano top (programme wave W6b, board-free
// half).
//
// Everything the owner's one attended `load_core` needs from this repository:
// the W6a engine with its image/registers in on-chip memory, behind an
// AXI-Lite -> Avalon adapter, on the Cyclone V HPS-to-FPGA *lightweight*
// bridge so the ARM side reaches the registers at HPS address 0xFF200000
// (the map the W6b daemon mmaps; see rtl/mister/README.md).
//
//   clk  — one clock domain, the HPS-to-FPGA interface clock that clocks the
//          lightweight bridge's fabric-side master. The engine's timing
//          constants (one image byte per clock, the 128-clock load-abort
//          window, the one-word-per-four-clocks stream pace) are quoted at
//          the 50 MHz interface clock the DE10's programming gives this
//          bridge; no other DE10 clock (VGA, audio) is used or touched.
//   rst  — synchronous, active high; the Quartus project wires it from the
//          bridge's fabric reset, as the template cores do.
//
// Geometry: the engine is instantiated at the wire-v1 image cap it already
// enforces (n_fields <= 32, packed field bits <= 480, n_rows <= 256,
// comparators per row <= 8, a 64-entry completion trace) — the dual-bank
// image state is sized exactly to that bound; the arithmetic and the
// 5CSEBA6 fit are documented in rtl/mister/README.md.
//
// This file carries NO pin constraints and NO Quartus project: the owner-side
// project (gated on the W6b rules of engagement) wires clk/rst and the
// lightweight bridge's fabric-side AXI master to these ports and leaves every
// other DE10 IO alone. Lint-clean standalone under Verilator and Icarus.
// ============================================================================

module mister_table_engine_top (
    input  wire         clk,
    input  wire         rst,                 // synchronous, active high
    // fabric-side AXI3 master of the HPS-to-FPGA lightweight bridge
    input  wire [31:0]  axi_awaddr,
    input  wire [11:0]  axi_awid,
    input  wire [3:0]   axi_awlen,
    input  wire [2:0]   axi_awsize,
    input  wire [1:0]   axi_awburst,
    input  wire         axi_awvalid,
    output logic        axi_awready,
    input  wire [31:0]  axi_wdata,
    input  wire [3:0]   axi_wstrb,
    input  wire         axi_wlast,
    input  wire         axi_wvalid,
    output logic        axi_wready,
    output logic [1:0]  axi_bresp,
    output logic [11:0] axi_bid,
    output logic        axi_bvalid,
    input  wire         axi_bready,
    input  wire [31:0]  axi_araddr,
    input  wire [11:0]  axi_arid,
    input  wire [3:0]   axi_arlen,
    input  wire [2:0]   axi_arsize,
    input  wire [1:0]   axi_arburst,
    input  wire         axi_arvalid,
    output logic        axi_arready,
    output logic [31:0] axi_rdata,
    output logic [1:0]  axi_rresp,
    output logic [11:0] axi_rid,
    output logic        axi_rvalid,
    output logic        axi_rlast,
    input  wire         axi_rready
);
  // engine word addresses 0x00..0xAF live in the low byte of the window offset
  wire [7:0]  avm_address;
  wire        avm_read;
  wire        avm_write;
  wire [31:0] avm_writedata;
  wire [31:0] avm_readdata;
  wire        avm_readdatavalid;

  mister_axi_adapter #(
    .ADDR_BITS(8)
  ) u_axi (
    .clk               (clk),
    .rst               (rst),
    .axi_awaddr        (axi_awaddr),
    .axi_awid          (axi_awid),
    .axi_awlen         (axi_awlen),
    .axi_awsize        (axi_awsize),
    .axi_awburst       (axi_awburst),
    .axi_awvalid       (axi_awvalid),
    .axi_awready       (axi_awready),
    .axi_wdata         (axi_wdata),
    .axi_wstrb         (axi_wstrb),
    .axi_wlast         (axi_wlast),
    .axi_wvalid        (axi_wvalid),
    .axi_wready        (axi_wready),
    .axi_bresp         (axi_bresp),
    .axi_bid           (axi_bid),
    .axi_bvalid        (axi_bvalid),
    .axi_bready        (axi_bready),
    .axi_araddr        (axi_araddr),
    .axi_arid          (axi_arid),
    .axi_arlen         (axi_arlen),
    .axi_arsize        (axi_arsize),
    .axi_arburst       (axi_arburst),
    .axi_arvalid       (axi_arvalid),
    .axi_arready       (axi_arready),
    .axi_rdata         (axi_rdata),
    .axi_rresp         (axi_rresp),
    .axi_rid           (axi_rid),
    .axi_rvalid        (axi_rvalid),
    .axi_rlast         (axi_rlast),
    .axi_rready        (axi_rready),
    .avm_address       (avm_address),
    .avm_read          (avm_read),
    .avm_write         (avm_write),
    .avm_writedata     (avm_writedata),
    .avm_readdata      (avm_readdata),
    .avm_readdatavalid (avm_readdatavalid)
  );

  // the W6a engine at the wire-v1 cap (these are its defaults, spelled out
  // so the bank sizing is explicit at the instantiation)
  table_engine #(
    .MAX_FIELDS       (32),
    .MAX_PACKET_WORDS (16),
    .MAX_FIELD_BITS   (480),
    .MAX_ROWS         (256),
    .MAX_ROW_COMPS    (8),
    .TRACE_ENTRIES    (64)
  ) u_engine (
    .clk               (clk),
    .rst               (rst),
    .avm_address       (avm_address),
    .avm_read          (avm_read),
    .avm_write         (avm_write),
    .avm_writedata     (avm_writedata),
    .avm_readdata      (avm_readdata),
    .avm_readdatavalid (avm_readdatavalid)
  );

endmodule
