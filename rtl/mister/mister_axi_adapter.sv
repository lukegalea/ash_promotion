`timescale 1ns/1ps
`default_nettype none
// ============================================================================
// mister_axi_adapter — the Cyclone V HPS-to-FPGA lightweight bridge (a full
// AXI3 master) to the table_engine's Avalon-MM slave.
//
// The megafunction port list (cyclonev_hps_interface_hps2fpga_light_weight_
// info.xml) is AXI3: ARID/AWID (12 bits each), LEN (4), SIZE (3), BURST (2),
// WSTRB/WLAST and expected RID/BID echoes and RLAST. On hardware (2027-01-01)
// an adapter that tied RID/BID/RLAST to zero left every read unanswered — the
// HPS master never matched the response and the CPU load stalled the bus.
// This adapter:
//   * echoes ARID -> RID and AWID -> BID;
//   * serves bursts beat by beat: an INCR burst walks the word address by
//     ARSIZE bytes per beat (other bursts repeat the address); RLAST marks
//     the last read beat and B follows the last write beat;
//   * bounds the wait for the engine's Avalon read response: an engine held in
//     reset (or silent) completes the beat with SLVERR instead of stalling;
//   * runs from power-up (initialised registers) independent of the framework
//     reset: the HPS master does not know our reset.
// Single clock domain (the interface clock).
// ============================================================================
module mister_axi_adapter #(
    parameter int unsigned ADDR_BITS = 8
) (
    input  wire         clk,
    input  wire         rst,                 // framework reset (unused here)
    // AXI3 write address channel
    input  wire [31:0]  axi_awaddr,
    input  wire [11:0]  axi_awid,
    input  wire [3:0]   axi_awlen,
    input  wire [2:0]   axi_awsize,
    input  wire [1:0]   axi_awburst,
    input  wire         axi_awvalid,
    output logic        axi_awready,
    // write data channel
    input  wire [31:0]  axi_wdata,
    input  wire [3:0]   axi_wstrb,
    input  wire         axi_wlast,
    input  wire         axi_wvalid,
    output logic        axi_wready,
    // write response channel
    output logic [1:0]  axi_bresp,
    output logic [11:0] axi_bid,
    output logic        axi_bvalid,
    input  wire         axi_bready,
    // read address channel
    input  wire [31:0]  axi_araddr,
    input  wire [11:0]  axi_arid,
    input  wire [3:0]   axi_arlen,
    input  wire [2:0]   axi_arsize,
    input  wire [1:0]   axi_arburst,
    input  wire         axi_arvalid,
    output logic        axi_arready,
    // read data channel
    output logic [31:0] axi_rdata,
    output logic [1:0]  axi_rresp,
    output logic [11:0] axi_rid,
    output logic        axi_rvalid,
    output logic        axi_rlast,
    input  wire         axi_rready,
    // Avalon-MM slave (the engine)
    output logic [ADDR_BITS-1:0] avm_address,
    output logic                 avm_read,
    output logic                 avm_write,
    output logic [31:0]          avm_writedata,
    input  wire [31:0]           avm_readdata,
    input  wire                  avm_readdatavalid
);
  localparam logic [1:0] AXI_OKAY   = 2'd0;
  localparam logic [1:0] AXI_SLVERR = 2'b10;
  localparam logic [4:0] RD_TIMEOUT = 5'd15;

  // one INCR beat: 1 word for <= 4-byte beats, 2 for 8, 4 for 16
  function automatic logic [ADDR_BITS-1:0] step_word(
      input logic [ADDR_BITS-1:0] a, input logic [2:0] size);
    logic [ADDR_BITS-1:0] one, two, four, inc;
    one  = {{(ADDR_BITS-1){1'b0}}, 1'b1};
    two  = one << 1;
    four = one << 2;
    inc  = (size <= 3'd2) ? one : (size == 3'd3 ? two : four);
    step_word = a + inc;
  endfunction

  localparam logic [1:0] R_IDLE = 2'd0, R_ISSUE = 2'd1, R_WAIT = 2'd2, R_RESP = 2'd3;
  reg  [1:0]           r_state   = R_IDLE;
  // ---- write channel ---------------------------------------------------------
  reg                  aw_held   = 1'b0;
  reg  [11:0]          aw_id_q   = 12'd0;
  reg  [ADDR_BITS-1:0] aw_word_q = '0;
  reg  [3:0]           aw_left   = 4'd0;
  reg  [2:0]           aw_size_q = 3'd2;
  reg                  aw_incr   = 1'b0;
  reg                  bvalid_q  = 1'b0;
  reg  [11:0]          bid_q     = 12'd0;

  // strict ordering: a write is not accepted while a read transaction is in flight
  assign axi_awready = !aw_held && !bvalid_q && (r_state == R_IDLE);
  assign axi_wready  = aw_held && !bvalid_q;
  wire aw_hs = axi_awvalid && axi_awready;
  wire w_hs  = axi_wvalid  && axi_wready;
  assign avm_write     = w_hs;
  assign avm_writedata = axi_wdata;
  assign axi_bvalid    = bvalid_q;
  assign axi_bid       = bid_q;
  assign axi_bresp     = AXI_OKAY;

  always_ff @(posedge clk) begin
    if (aw_hs) begin
      aw_held   <= 1'b1;
      aw_id_q   <= axi_awid;
      aw_word_q <= axi_awaddr[ADDR_BITS+1:2];
      aw_left   <= axi_awlen;
      aw_size_q <= axi_awsize;
      aw_incr   <= (axi_awburst == 2'b01);
    end
    if (w_hs) begin
      if (aw_left == 4'd0 || axi_wlast) begin
        aw_held  <= 1'b0;
        bvalid_q <= 1'b1;
        bid_q    <= aw_id_q;
      end else begin
        aw_left <= aw_left - 4'd1;
        if (aw_incr) aw_word_q <= step_word(aw_word_q, aw_size_q);
      end
    end
    if (bvalid_q && axi_bready) bvalid_q <= 1'b0;
  end

  // ---- read channel ----------------------------------------------------------
  reg  [11:0]          rid_q     = 12'd0;
  reg  [ADDR_BITS-1:0] r_word_q  = '0;
  reg  [3:0]           r_left    = 4'd0;
  reg  [2:0]           r_size_q  = 3'd2;
  reg                  r_incr    = 1'b0;
  reg  [31:0]          r_data_q  = 32'd0;
  reg  [1:0]           r_resp_q  = AXI_OKAY;
  reg  [4:0]           r_waitcnt = 5'd0;

  // strict ordering: a read is not accepted while a write is held or its response is owed
  assign axi_arready = (r_state == R_IDLE) && !aw_held && !bvalid_q;
  wire ar_hs = axi_arvalid && axi_arready;
  assign axi_rvalid = (r_state == R_RESP);
  assign axi_rlast  = (r_state == R_RESP) && (r_left == 4'd0);
  assign axi_rid    = rid_q;
  assign axi_rdata  = r_data_q;
  assign axi_rresp  = r_resp_q;

  assign avm_read    = (r_state == R_ISSUE) && !w_hs;
  assign avm_address = avm_write ? aw_word_q : r_word_q;

  always_ff @(posedge clk) begin
    if (ar_hs) begin
      r_state   <= R_ISSUE;
      rid_q     <= axi_arid;
      r_word_q  <= axi_araddr[ADDR_BITS+1:2];
      r_left    <= axi_arlen;
      r_size_q  <= axi_arsize;
      r_incr    <= (axi_arburst == 2'b01);
      r_waitcnt <= 5'd0;
    end
    case (r_state)
      R_ISSUE: begin
        if (!w_hs) begin
          r_state   <= R_WAIT;
          r_waitcnt <= 5'd0;
        end
      end
      R_WAIT: begin
        if (avm_readdatavalid) begin
          r_data_q <= avm_readdata;
          r_resp_q <= AXI_OKAY;
          r_state  <= R_RESP;
        end else if (r_waitcnt == RD_TIMEOUT) begin
          r_data_q <= 32'hFFFF_FFFF;
          r_resp_q <= AXI_SLVERR;
          r_state  <= R_RESP;
        end else begin
          r_waitcnt <= r_waitcnt + 5'd1;
        end
      end
      R_RESP: begin
        if (axi_rready) begin
          if (r_left == 4'd0) begin
            r_state <= R_IDLE;
          end else begin
            r_left    <= r_left - 4'd1;
            if (r_incr) r_word_q <= step_word(r_word_q, r_size_q);
            r_state   <= R_ISSUE;
            r_waitcnt <= 5'd0;
          end
        end
      end
      default: ;
    endcase
  end
endmodule
`default_nettype wire
