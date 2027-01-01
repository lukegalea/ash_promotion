`timescale 1ns/1ps
`default_nettype none

// ----------------------------------------------------------------------------
// Simulation / formal fence. Quartus 17.0.2 defines none of the macros below
// (verified on the pinned toolchain: even `SYNTHESIS` is undefined for this
// file), so code fenced out of `TABLE_ENGINE_SIM` never reaches the synthesis
// elaborator — that is what keeps the deterministic-memory `initial` block
// (Error 10106: initial loops are capped at 5000 iterations, and there is no
// QSF setting for the cap) out of the board build. Each tool defines its own
// marker:
//
//   VERILATOR   every Verilator compile (lint and cocotb)
//   COCOTB_SIM  cocotb's compile of the DUT, any simulator
//   IVERILOG    every Icarus compile (the -g2012 lint parse)
//   FORMAL      yosys `read -formal` (rtl/formal/table_engine.sby)
//   SYNTHESIS   yosys `synth` — excluded above it, so non-Quartus synthesis
//               runs are fenced too
// ----------------------------------------------------------------------------
`ifndef SYNTHESIS
  `ifdef VERILATOR
    `define TABLE_ENGINE_SIM
  `elsif COCOTB_SIM
    `define TABLE_ENGINE_SIM
  `elsif IVERILOG
    `define TABLE_ENGINE_SIM
  `elsif FORMAL
    `define TABLE_ENGINE_SIM
  `endif
`endif

// ============================================================================
// table_engine — the wire-v1 table engine in RTL (programme wave W6a).
//
// A clocked transcription of `AshPromotion.Fpga.Wire` (image bytes, packet
// words, evaluation, result words) and of the double-banked device behaviour
// of `AshPromotion.Device.Sim` (epoch, generation, per-bank in-flight,
// dropped, release refused while in flight). The Avalon-MM register map below
// is the interface the W6b board bridge talks; it must not change casually.
//
// Register map (word-addressed, 32-bit):
//
//   0x00..0x0F  packet words   (write) — word 0 is the validity word, words
//               1..15 the packed field values, exactly `AshPromotion.Fpga.
//               Wire.encode_packet/2`'s output
//   0x10  CMD    write: bit 0 = evaluate one packet against the selected bank
//                read:  bit 0 = engine busy (a scan is in flight)
//   0x11  RESULT read: the last result word, `(value::30 <<< 2) + status::2`
//   0x12  TICK   read: completions so far (advances once per evaluate)
//   0x13  EPOCH  read: bumped by every successful ACTIVATE
//   0x14  IN_FLIGHT bank 0    read
//   0x15  IN_FLIGHT bank 1    read
//   0x16  DROPPED read: refused evaluates (no image, engine busy, bank mid-load)
//   0x17  GENERATION read: bumped by every successful ACTIVATE (on the board
//               build this register instead changes when the fabric changes)
//   0x18  BANK_SELECT rw: bank 0/1 the image stream loads into and CMD
//               evaluates against; other values ignored
//   0x19  ACTIVATE  write: value bit 0 = bank; bumps EPOCH and GENERATION iff
//               that bank has an image (mirrors Sim's `bank_not_loaded`
//               refusal: nothing moves on a refused activate)
//   0x1A  RELEASE   write: value bit 0 = bank; clears the bank's image iff its
//               in-flight count is zero and no load is streaming into it —
//               refused means the bank is left untouched
//   0x20..0x2F image stream (write-only): each write pushes one 32-bit word
//               (four image bytes, LSB first) into the selected bank's load.
//               Addresses in the window alias; write words sequentially.
//   0x30..0xAF completion trace (read): 64 entries of two words each —
//               entry i at 0x30+2i (result word) and 0x31+2i (tick). Reading
//               the head entry advances the trace read pointer.
//
// Image stream protocol: the bytes of one `Wire.encode_image/1` binary are
// packed little-endian into words (word k = bytes 4k..4k+3, byte 4k in the
// LSB). The load parser consumes one byte per clock; a writer must not
// sustain more than one image word per four clocks (the byte buffer holds
// four words, and a load that receives no stream word for 128 clocks aborts,
// leaving the bank untouched). The engine completes the load when the last
// byte of the declared structure (header + field entries + symbol entries +
// outcome entries + rows) has been consumed, and commits it atomically: a
// bank that already held an image keeps answering from it until the new one
// commits, and a malformed stream leaves the bank untouched (Sim's decode
// refusal). Bytes beyond the structure's last byte in the final word are
// ignored. While a bank is mid-load, evaluates against it are refused and
// releases of it are refused.
//
// Evaluation: rows are scanned in image (priority) order; the per-comparator
// verdict logic is combinational — valid fields compare packed bits against
// the comparator value (eq/neq), an invalid field is *unknown* when its kind
// carries the 0x80 flag, else absence behaves per `AshRules.Facts.absence/2`
// as `missing: :false` (a boolean compared to 0 matches on eq; any other
// absent field answers eq=false / neq=true). A row matches iff no comparator
// is false; it is *maybe* when none is false and some are unknown. First
// match answers its outcome code, else any maybe answers status 1 (value 0),
// else the image's default outcome answers.
//
// The scan is multi-cycle and the table memories are true M10K: the row
// headers, comparators and field entries live in single-write-port /
// single-read-port BRAM whose reads are synchronous (Quartus 17.0.2 cannot
// map an asynchronous read onto M10K — Info 276007 "uninferred due to
// asynchronous read logic" — and the registers fallback is Error 276003, a
// device overflow). The scan stages each read one full state ahead of its
// use — the address becomes visible the cycle after the staging state, the
// memory's registered read lands the cycle after that, so every consuming
// state sits two states after its staging state: the row header first,
// then the row's comparators at one comparator per three clocks (fetch,
// settle, evaluate against the field entry the comparator names),
// accumulating the three-valued verdict per row. Worst case at the wire-v1
// cap is ~7 k clocks per evaluation (~145 µs at 50 MHz) — the bridge polls
// CMD busy, the documented Device.Sim pattern. RESULT, TICK and the
// completion trace update at completion. One result per evaluate command:
// accepted commands scan (in-flight +1 on the target bank until the
// completion is written); refused commands answer status 2 immediately and
// count in DROPPED.
//
// Bounds this implementation enforces at load (violations refuse the image):
// n_fields 1..32, total packed field bits <= 480 (15 value words, one
// validity word), n_rows <= 256, comparators per row <= 8, symbol/outcome
// entry name length <= 15, reserved header/comparator bytes zero, structural
// checks exactly as `Wire.decode_image/1`. Images for this engine's slots
// come from `AshPromotion.Fpga.Image.lower/2` and fit comfortably.
//
// No third-party RTL; own SystemVerilog, lint-clean under Verilator and
// Icarus. Bounded formal properties live in the `FORMAL` block below
// (`rtl/formal/table_engine.sby`): in-flight never underflows, a refused
// release never unloads a bank, and the completion trace never overwrites
// an unread entry.
// ============================================================================

module table_engine #(
    // geometry parameters: the bounded formal proofs run at a reduced
    // table geometry via chparam (see rtl/formal/table_engine.sby)
    parameter int unsigned MAX_FIELDS       = 32,   // one validity word
    parameter int unsigned MAX_PACKET_WORDS = 16,   // 0x00..0x0F
    parameter int unsigned MAX_FIELD_BITS   = 480,  // 15 value words
    parameter int unsigned MAX_ROWS         = 256,
    parameter int unsigned MAX_ROW_COMPS    = 8,
    parameter int unsigned TRACE_ENTRIES    = 64
) (
    input  wire         clk,
    input  wire         rst,              // synchronous, active high
    // Avalon-MM slave: 32-bit data, word addresses, one-cycle reads
    // (readdatavalid exactly one clock after read), no waitrequest.
    input  wire [7:0]   avm_address,
    input  wire         avm_read,
    input  wire         avm_write,
    input  wire [31:0]  avm_writedata,
    output logic [31:0] avm_readdata,
    output logic        avm_readdatavalid
);

  localparam logic [31:0] MAGIC            = 32'h4150_5449;  // "APTI"

  // explicit-width bounds for comparisons
  localparam logic [7:0]  B_MAX_FIELDS = 8'd32;
  localparam logic [15:0] W_MAX_ROWS   = 16'd256;
  localparam logic [9:0]  B_MAX_BITS   = 10'd480;
  localparam logic [7:0]  B_MAX_COMPS  = 8'd8;
  localparam logic [6:0]  W_TRACE_FULL = 7'd64;

  localparam logic [3:0] LD_IDLE    = 4'd0;
  localparam logic [3:0] LD_HDR     = 4'd1;
  localparam logic [3:0] LD_FIELD   = 4'd2;
  localparam logic [3:0] LD_SYMBOL  = 4'd3;
  localparam logic [3:0] LD_OUTCOME = 4'd4;
  localparam logic [3:0] LD_ROWHDR  = 4'd5;
  localparam logic [3:0] LD_COMP    = 4'd6;
  localparam logic [3:0] LD_DONE    = 4'd7;   // one-cycle commit state
  localparam logic [3:0] LD_FAIL    = 4'd8;   // one-cycle refusal state

  localparam logic [3:0] S_IDLE      = 4'd0;
  localparam logic [3:0] S_HDR_WAIT  = 4'd1;   // staged row_hdr read settling
  localparam logic [3:0] S_HDR_USE   = 4'd2;   // row header read data valid
  localparam logic [3:0] S_CMP_FWAIT = 4'd3;   // staged comparator read settling
  localparam logic [3:0] S_CMP_RD    = 4'd4;   // comparator read data valid
  localparam logic [3:0] S_CMP_EWAIT = 4'd5;   // staged field-entry read settling
  localparam logic [3:0] S_CMP_EVAL  = 4'd6;   // its field entry valid: evaluate
  localparam logic [3:0] S_VERDICT   = 4'd7;
  localparam logic [3:0] S_DONE      = 4'd8;

  localparam logic [1:0] CMP_FALSE   = 2'd0;
  localparam logic [1:0] CMP_TRUE    = 2'd1;
  localparam logic [1:0] CMP_UNKNOWN = 2'd2;

  // --- packet buffer -----------------------------------------------------------
  reg [31:0] pkt_mem [0:MAX_PACKET_WORDS-1];

  // field values (pkt_mem[1..]) as one flat vector; a field with bit offset
  // `off` lives at pkt_flat[off +: width], matching Wire's packing.
  logic [MAX_FIELD_BITS-1:0] pkt_flat;
  assign pkt_flat = {pkt_mem[15], pkt_mem[14], pkt_mem[13], pkt_mem[12],
                     pkt_mem[11], pkt_mem[10], pkt_mem[9],  pkt_mem[8],
                     pkt_mem[7],  pkt_mem[6],  pkt_mem[5],  pkt_mem[4],
                     pkt_mem[3],  pkt_mem[2],  pkt_mem[1]};

  // --- bank image state ----------------------------------------------------------
  // rows and comparators are ping-pong per bank (slot = !active_slot); a load
  // streams into the inactive slot and commits with a pointer flip, so a
  // refused (failed) load never touches the image the bank is serving.
  reg active_slot0, active_slot1;            // per bank: slot 0 or 1 in service
  reg sv00, sv01, sv10, sv11;                // slot loaded? bank0{s0,s1} bank1{s0,s1}

  reg [8:0]  slot_nrows   [0:3];             // indexed {bank, slot}
  reg [7:0]  slot_default [0:3];

  // field table entry: {offset[9:0], widthsel[1:0], valididx[4:0],
  //                     missing_unknown, kind[1:0]}
  reg [18:0] fields_mem [0:4*MAX_FIELDS-1];

  // row header: {outcome[7:0], n[3:0], comp_base[10:0]}
  reg [22:0] row_hdr [0:4*MAX_ROWS-1];

  // comparator: {field[4:0], op, value[31:0]}
  reg [37:0] comp_mem [0:4*MAX_ROWS*MAX_ROW_COMPS-1];

  // --- device-level state ----------------------------------------------------------
  reg [31:0] tick, epoch, generation, dropped;
  reg [7:0]  in_flight0, in_flight1;
  reg        sel_bank;

  // --- result / completion trace -----------------------------------------------------
  reg [31:0] res_reg;
  reg [31:0] trace_res  [0:TRACE_ENTRIES-1];
  reg [31:0] trace_tick [0:TRACE_ENTRIES-1];
  reg [5:0]  trace_wr, trace_rd;
  reg [6:0]  trace_count;

  // --- MMIO write decode ----------------------------------------------------------------
  wire wr_pkt  = avm_write && (avm_address < 8'h10);
  wire wr_eval = avm_write && (avm_address == 8'h10) && avm_writedata[0];
  wire wr_sel  = avm_write && (avm_address == 8'h18) && (avm_writedata[31:1] == 31'd0);
  wire wr_act  = avm_write && (avm_address == 8'h19);
  wire wr_rel  = avm_write && (avm_address == 8'h1A);
  wire wr_img  = avm_write && (avm_address >= 8'h20) && (avm_address <= 8'h2F);

  wire rel_bank = avm_writedata[0];
  wire act_bank = avm_writedata[0];

  wire img_valid0 = active_slot0 ? sv01 : sv00;
  wire img_valid1 = active_slot1 ? sv11 : sv10;
  wire img_valid_sel = sel_bank ? img_valid1 : img_valid0;


  wire sel_as      = sel_bank ? active_slot1 : active_slot0;
  wire [1:0] sel_slot_ix = {sel_bank, sel_as};

  // --- image load byte buffer --------------------------------------------------------------
  // Four bytes per image word, consumed one byte per clock by the parser.
  reg [7:0] bfifo [0:15];
  reg [4:0] bhead, btail, bcount;

  // --- load FSM state ------------------------------------------------------------------------
  reg [3:0]  load_state;
  reg        load_bank;
  reg        pend_slot;

  reg [3:0]  hdr_b;
  reg [31:0] hdr_magic;
  reg        hdr_bad;
  reg [7:0]  p_n_fields, p_n_outcomes, p_default;
  reg [7:0]  p_rows_hi, p_ns_hi;
  reg [15:0] p_n_rows, p_n_symbols;

  reg [3:0]  fb;                 // byte within a 16-byte field entry
  reg [3:0]  f_name_len;
  reg        f_bad;
  reg [7:0]  f_width_hi, f_kind, f_vindex_hi;
  reg [15:0] f_width, f_vindex;
  reg [5:0]  f_idx;
  reg [8:0]  p_offset;

  reg [4:0]  eb;                 // byte within a symbol/outcome entry
  reg [15:0] entries_left;
  reg        ent_bad;          // symbol/outcome entry with name length > 15

  reg [1:0]  rh_b;               // byte within a row header
  reg [7:0]  r_outcome, r_n;
  reg [8:0]  r_idx;
  reg [10:0] comp_base;

  reg [3:0]  cb;                 // byte within a comparator
  reg        c_bad;
  reg [7:0]  c_field_hi, c_op;
  reg [15:0] c_field;
  reg [31:0] c_value;
  reg [3:0]  c_i;

  wire ld_active = (load_state != LD_IDLE);
  wire ld_start  = wr_img && (load_state == LD_IDLE) &&
                   ((sel_bank ? in_flight1 : in_flight0) == 8'd0);
  // a stream write continues an in-progress load regardless of BANK_SELECT; a
  // first write starts a load into the selected bank unless that bank has a
  // completion in flight (Sim refuses load while in_flight). An overflowing
  // word is dropped whole; keep the write rate to one word per four clocks.
  wire bf_push = wr_img && (ld_start || ld_active) && (bcount <= 5'd12);
  // self-healing: a load that receives no stream word for 128 clocks aborts,
  // leaving the bank untouched (an aborted or malformed stream cannot wedge
  // the parser against the next image)
  reg [15:0] load_idle;
  wire ld_starved = ld_active && !bf_push && (load_idle == 16'hFFFF) &&
                    (load_state == LD_HDR   || load_state == LD_FIELD ||
                     load_state == LD_SYMBOL || load_state == LD_OUTCOME ||
                     load_state == LD_ROWHDR || load_state == LD_COMP);

  wire ld_consume = ld_active && (bcount != 5'd0) &&
                    (load_state == LD_HDR   || load_state == LD_FIELD ||
                     load_state == LD_SYMBOL || load_state == LD_OUTCOME ||
                     load_state == LD_ROWHDR || load_state == LD_COMP);
  wire [7:0] cur_byte = bfifo[bhead[3:0]];

  wire [1:0] load_slot_ix = {load_bank, pend_slot};

  // --- scan engine state ------------------------------------------------------------------------
  reg        busy;
  reg [3:0]  scan_state;
  reg        scan_bank;
  reg        scan_as;                    // active slot scanned
  reg [8:0]  s_nrows;
  reg [7:0]  s_default;
  reg [8:0]  row_idx;
  reg [3:0]  comp_j, n_cur;
  reg [10:0] comp_base_s;
  reg [7:0]  row_out_l;
  reg        acc_f, acc_u, matched, any_maybe;
  reg [7:0]  matched_out;
  reg [31:0] scan_tick;
  wire load_busy0 = (load_state != LD_IDLE) && (load_bank == 1'b0);
  wire load_busy1 = (load_state != LD_IDLE) && (load_bank == 1'b1);
  wire load_busy_sel = sel_bank ? load_busy1 : load_busy0;

  wire eval_accept = wr_eval && !busy && !load_busy_sel && img_valid_sel;
  wire eval_refuse = wr_eval && !eval_accept;

  wire act_ok = wr_act && (act_bank ? (active_slot1 ? sv11 : sv10)
                                    : (active_slot0 ? sv01 : sv00));
  wire rel_ok = wr_rel && ((rel_bank ? in_flight1 : in_flight0) == 8'd0) &&
                !(rel_bank ? load_busy1 : load_busy0);

  // --- table memory ports -------------------------------------------------------
  // The three table memories infer as Cyclone V M10K: one write port fed by
  // the load parser, one read port fed by the scan engine, both clocked —
  // the port shape M10K requires (an asynchronous read leaves them
  // uninferred, Info 276007, and the registers fallback overflows the
  // device, Error 276003). Read data arrives one clock after its address is
  // staged; the scan FSM below spends that cycle fetching and never reaches
  // into an array combinationally.
  //
  // Load-parser write ports. Each enable is exactly the parser's own
  // success-branch guard: a malformed entry leaves memory untouched (the
  // bank keeps serving its previous image). f_base/f_exp_width/f_off_next
  // are the field-kind width checks those guards use.
  wire [1:0]  f_base      = f_kind[1:0];
  wire [16:0] f_exp_width = (f_base == 2'd0) ? 17'd32
                            : (f_base == 2'd1) ? 17'd1 : 17'd16;
  wire [10:0] f_off_next  = {2'b0, p_offset} + f_exp_width[10:0];

  wire fields_we = ld_consume && (load_state == LD_FIELD) && (fb == 4'd15) &&
                   !f_bad && (f_base <= 2'd2) &&
                   (f_width == f_exp_width[15:0]) && (f_vindex < 16'd32) &&
                   (f_off_next <= {1'b0, B_MAX_BITS});
  wire [6:0]  fields_waddr = {load_bank, pend_slot, f_idx[4:0]};
  wire [18:0] fields_wdata = {p_offset[8:0], f_base, f_vindex[4:0], f_kind[7],
                              f_base};

  wire comp_we = ld_consume && (load_state == LD_COMP) && (cb == 4'd11) &&
                 !c_bad && (c_field < {8'b0, p_n_fields}) && (c_op <= 8'd1);
  wire [12:0] comp_waddr = {load_bank, pend_slot,
                            comp_base + {7'b0, c_i[3:0]}};
  wire [37:0] comp_wdata = {c_field[4:0], c_op[0], c_value};

  wire rowhdr_empty = ld_consume && (load_state == LD_ROWHDR) &&
                      (rh_b == 2'd3) &&
                      !(cur_byte > B_MAX_COMPS || (r_outcome >= p_n_outcomes)) &&
                      (cur_byte == 8'd0);
  wire rowhdr_full  = comp_we && ({4'b0, c_i} + 8'd1 == r_n);
  wire        rowhdr_we    = rowhdr_empty || rowhdr_full;
  wire [9:0]  rowhdr_waddr = {load_bank, pend_slot, r_idx[7:0]};
  wire [22:0] rowhdr_wdata = {r_outcome, rowhdr_empty ? 4'd0 : r_n[3:0],
                              comp_base};

  // scan-engine read ports: the address is staged one cycle ahead of use
  reg [6:0]  fields_raddr;
  reg [18:0] fields_rdata;
  reg [9:0]  rowhdr_raddr;
  reg [22:0] rowhdr_rdata;
  reg [12:0] comp_raddr;
  reg [37:0] comp_rdata;
  reg [37:0] cmp_q;      // the comparator whose field entry is being fetched

  always_ff @(posedge clk) begin
    if (fields_we) fields_mem[fields_waddr] <= fields_wdata;
    fields_rdata <= fields_mem[fields_raddr];
  end

  always_ff @(posedge clk) begin
    if (rowhdr_we) row_hdr[rowhdr_waddr] <= rowhdr_wdata;
    rowhdr_rdata <= row_hdr[rowhdr_raddr];
  end

  always_ff @(posedge clk) begin
    if (comp_we) comp_mem[comp_waddr] <= comp_wdata;
    comp_rdata <= comp_mem[comp_raddr];
  end

  // the comparator under evaluation was latched off comp_rdata while its
  // field entry was fetched; the three-valued verdict logic below is
  // combinational over registers only
  wire        c_opb     = cmp_q[32];
  wire [31:0] c_val     = cmp_q[31:0];
  wire [8:0]  f_off     = fields_rdata[18:10];
  wire [1:0]  f_wsel    = fields_rdata[9:8];
  wire [4:0]  f_vidx    = fields_rdata[7:3];
  wire        f_mflg    = fields_rdata[2];
  wire [1:0]  scan_kind = fields_rdata[1:0];

  wire        f_valid = pkt_mem[0][f_vidx];
  wire [31:0] w_ext =
      (f_wsel == 2'd0) ? pkt_flat[f_off +: 32] :
      (f_wsel == 2'd1) ? {31'b0, pkt_flat[f_off]} :
                         {16'b0, pkt_flat[f_off +: 16]};

  reg [1:0] cmp_st;
  always @* begin
    if (f_valid) begin
      if (c_opb == 1'b0) cmp_st = (w_ext == c_val) ? CMP_TRUE : CMP_FALSE;
      else               cmp_st = (w_ext != c_val) ? CMP_TRUE : CMP_FALSE;
    end else if (f_mflg) begin
      // missing: :unknown — a comparator on an invalid flagged field is unknown
      cmp_st = CMP_UNKNOWN;
    end else if (scan_kind == 2'd1) begin
      // absent boolean under missing: :false behaves as value 0
      cmp_st = ((c_opb == 1'b0) ? (c_val == 32'd0) : (c_val != 32'd0))
                   ? CMP_TRUE : CMP_FALSE;
    end else begin
      // absent integer/enum: eq never matches, neq always does
      cmp_st = (c_opb == 1'b1) ? CMP_TRUE : CMP_FALSE;
    end
  end

  // result word for the scan in flight (sampled at S_DONE)
  wire [31:0] scan_res_word = matched
      ? {22'b0, matched_out, 2'b00}
      : any_maybe ? 32'd1 : {22'b0, s_default, 2'b00};

  // completion trace push: refused evaluates and finished scans
  wire trace_push    = eval_refuse || (scan_state == S_DONE);
  wire [31:0] push_word = eval_refuse ? 32'd2 : scan_res_word;
  wire [31:0] push_tick = eval_refuse ? (tick + 32'd1) : scan_tick;
  wire trace_push_en = trace_push && (trace_count < W_TRACE_FULL);

  // --- completion trace pop on head read ---------------------------------------------
  wire [7:0] t_ofs   = avm_address - 8'h30;
  wire in_trace      = avm_read && (avm_address >= 8'h30) && (avm_address < 8'hB0);
  wire [6:0] t_ridx  = {1'b0, t_ofs[6:1]};
  wire trace_pop     = in_trace && !t_ofs[0] && (t_ridx == {1'b0, trace_rd}) &&
                       (trace_count != 7'd0);


  integer pi;

`ifdef TABLE_ENGINE_SIM
  // deterministic array contents for simulation and the formal environment;
  // every live value is (re)established by reset or by the load protocol.
  // Synthesis starts the memories unloaded instead: an unloaded bank cannot
  // be evaluated (img_valid gates CMD), and every slot a scan can read was
  // fully written by the load that committed it — the zeroing below is a
  // 4-state sim/formal determinism aid only. Quartus 17.0.2 defines none of
  // the fence macros and caps initial loops at 5000 iterations (Error 10106,
  // no QSF setting for the cap), so it must never elaborate this block; see
  // the fence at the top of the file.
  integer fi, ri, ci, ti, bi, si;
  initial begin
    for (fi = 0; fi < 4*MAX_FIELDS; fi = fi + 1) fields_mem[fi] = 19'b0;
    for (ri = 0; ri < 4*MAX_ROWS; ri = ri + 1) row_hdr[ri] = 23'b0;
    for (ci = 0; ci < 4*MAX_ROWS*MAX_ROW_COMPS; ci = ci + 1) comp_mem[ci] = 38'b0;
    for (ti = 0; ti < TRACE_ENTRIES; ti = ti + 1) begin
      trace_res[ti] = 32'd0;
      trace_tick[ti] = 32'd0;
    end
    for (bi = 0; bi < 16; bi = bi + 1) bfifo[bi] = 8'd0;
    for (si = 0; si < 4; si = si + 1) begin
      slot_nrows[si] = 9'd0;
      slot_default[si] = 8'd0;
    end
  end
`endif

  // ============================================================================
  // sequential logic
  // ============================================================================

  always_ff @(posedge clk) begin
    if (rst) begin
      tick <= 32'd0;
      epoch <= 32'd0;
      generation <= 32'd1;
      dropped <= 32'd0;
      in_flight0 <= 8'd0;
      in_flight1 <= 8'd0;
      sel_bank <= 1'b0;
      res_reg <= 32'd0;
      active_slot0 <= 1'b0;
      active_slot1 <= 1'b0;
      sv00 <= 1'b0; sv01 <= 1'b0; sv10 <= 1'b0; sv11 <= 1'b0;
      trace_wr <= 6'd0; trace_rd <= 6'd0; trace_count <= 7'd0;
      bhead <= 5'd0; btail <= 5'd0; bcount <= 5'd0;
      load_state <= LD_IDLE;
      load_bank <= 1'b0;
      pend_slot <= 1'b0;
      load_idle <= 16'd0;
      hdr_b <= 4'd0; hdr_magic <= 32'd0; hdr_bad <= 1'b0;
      p_n_fields <= 8'd0; p_n_outcomes <= 8'd0; p_default <= 8'd0;
      p_rows_hi <= 8'd0; p_ns_hi <= 8'd0;
      p_n_rows <= 16'd0; p_n_symbols <= 16'd0;
      fb <= 4'd0; f_name_len <= 4'd0; f_bad <= 1'b0;
      f_width_hi <= 8'd0; f_kind <= 8'd0; f_vindex_hi <= 8'd0;
      f_width <= 16'd0; f_vindex <= 16'd0;
      f_idx <= 6'd0; p_offset <= 9'd0;
      eb <= 5'd0; entries_left <= 16'd0; ent_bad <= 1'b0;
      rh_b <= 2'd0; r_outcome <= 8'd0; r_n <= 8'd0; r_idx <= 9'd0;
      comp_base <= 11'd0;
      cb <= 4'd0; c_bad <= 1'b0; c_field_hi <= 8'd0; c_op <= 8'd0;
      c_field <= 16'd0; c_value <= 32'd0; c_i <= 4'd0;
      busy <= 1'b0;
      scan_state <= S_IDLE;
      rowhdr_raddr <= 10'd0; comp_raddr <= 13'd0; fields_raddr <= 7'd0;
      scan_bank <= 1'b0; scan_as <= 1'b0;
      s_nrows <= 9'd0; s_default <= 8'd0;
      row_idx <= 9'd0; comp_j <= 4'd0; n_cur <= 4'd0;
      comp_base_s <= 11'd0; row_out_l <= 8'd0;
      acc_f <= 1'b0; acc_u <= 1'b0; matched <= 1'b0; any_maybe <= 1'b0;
      matched_out <= 8'd0; scan_tick <= 32'd0;
      avm_readdatavalid <= 1'b0;
      avm_readdata <= 32'd0;
      for (pi = 0; pi < MAX_PACKET_WORDS; pi = pi + 1) pkt_mem[pi] <= 32'd0;
    end else begin
      // ---- packet / register writes -----------------------------------------
      if (wr_pkt) pkt_mem[avm_address[3:0]] <= avm_writedata;
      if (wr_sel) sel_bank <= avm_writedata[0];

      // ---- device counters -----------------------------------------------------
      if (act_ok) begin
        epoch <= epoch + 32'd1;
        generation <= generation + 32'd1;
      end
      if (eval_refuse) begin
        dropped <= dropped + 32'd1;
        res_reg <= 32'd2;               // status 2, value 0
      end
      if (wr_eval) tick <= tick + 32'd1;

      // ---- release: clear the bank's image only when unrefused ------------------
      if (rel_ok && !rel_bank) begin
        if (active_slot0) sv01 <= 1'b0; else sv00 <= 1'b0;
      end
      if (rel_ok && rel_bank) begin
        if (active_slot1) sv11 <= 1'b0; else sv10 <= 1'b0;
      end

      // ---- evaluate accept -------------------------------------------------------
      if (eval_accept) begin
        busy <= 1'b1;
        scan_bank <= sel_bank;
        scan_as <= sel_as;
        s_nrows <= slot_nrows[sel_slot_ix];
        s_default <= slot_default[sel_slot_ix];
        scan_tick <= tick + 32'd1;
        row_idx <= 9'd0;
        matched <= 1'b0;
        any_maybe <= 1'b0;
        rowhdr_raddr <= {sel_bank, sel_as, 8'd0};   // row 0 header, consumed in S_HDR_USE
        scan_state <= S_HDR_WAIT;
        if (sel_bank) in_flight1 <= in_flight1 + 8'd1;
        else in_flight0 <= in_flight0 + 8'd1;
      end

      // ---- scan engine: staged BRAM reads, each consumed two states after ----
      // its address is presented (the address is visible the cycle after the
      // staging state; the memory's registered read lands the cycle after
      // that). The row header is fetched first, then the row's comparators
      // stream at one comparator per three clocks: S_CMP_RD latches the
      // comparator read data, stages the field entry it names and prefetches
      // the next comparator; S_CMP_EVAL evaluates from the field entry plus
      // the latched comparator. Read data for an address staged but never
      // consumed (the prefetch past a row's last comparator) is never
      // latched into the verdict path.
      case (scan_state)
        S_HDR_WAIT: begin
          // rowhdr_raddr became visible this cycle; data lands next cycle
          scan_state <= S_HDR_USE;
        end
        S_HDR_USE: begin
          // rowhdr_rdata is this row's {outcome, n, comp_base}
          n_cur       <= rowhdr_rdata[14:11];
          comp_base_s <= rowhdr_rdata[10:0];
          row_out_l   <= rowhdr_rdata[22:15];
          comp_j      <= 4'd0;
          acc_f       <= 1'b0;
          acc_u       <= 1'b0;
          if (rowhdr_rdata[14:11] == 4'd0) begin
            // an empty row matches everything: straight to the verdict
            scan_state <= S_VERDICT;
          end else begin
            comp_raddr <= {scan_bank, scan_as, rowhdr_rdata[10:0]};
            scan_state <= S_CMP_FWAIT;
          end
        end
        S_CMP_FWAIT: begin
          // staged comparator read settles; comp_rdata next cycle
          scan_state <= S_CMP_RD;
        end
        S_CMP_RD: begin
          // comp_rdata is comparator comp_base_s + comp_j
          cmp_q        <= comp_rdata;
          fields_raddr <= {scan_bank, scan_as, comp_rdata[37:33]};
          comp_raddr   <= {scan_bank, scan_as,
                           comp_base_s + {7'b0, comp_j} + 11'd1};
          scan_state   <= S_CMP_EWAIT;
        end
        S_CMP_EWAIT: begin
          // staged field-entry read settles; fields_rdata next cycle
          scan_state <= S_CMP_EVAL;
        end
        S_CMP_EVAL: begin
          // fields_rdata + cmp_q: the three-valued compare, accumulated
          acc_f <= acc_f || (cmp_st == CMP_FALSE);
          acc_u <= acc_u || (cmp_st == CMP_UNKNOWN);
          if (comp_j == n_cur - 4'd1) begin
            scan_state <= S_VERDICT;
          end else begin
            comp_j     <= comp_j + 4'd1;
            scan_state <= S_CMP_RD;
          end
        end
        S_VERDICT: begin
          if (!acc_f && !acc_u && !matched) begin
            matched <= 1'b1;
            matched_out <= row_out_l;
          end else if (!acc_f && acc_u) begin
            any_maybe <= 1'b1;
          end
          if (row_idx + 9'd1 >= s_nrows) begin
            scan_state <= S_DONE;
          end else begin
            row_idx      <= row_idx + 9'd1;
            rowhdr_raddr <= {scan_bank, scan_as, row_idx[7:0] + 8'd1};
            scan_state   <= S_HDR_WAIT;
          end
        end
        S_DONE: begin
          res_reg <= scan_res_word;
          busy <= 1'b0;
          scan_state <= S_IDLE;
          if (scan_bank) in_flight1 <= in_flight1 - 8'd1;
          else in_flight0 <= in_flight0 - 8'd1;
        end
        default: ;  // S_IDLE
      endcase

      // ---- completion trace -----------------------------------------------------------
      if (trace_push_en) begin
        trace_res[trace_wr] <= push_word;
        trace_tick[trace_wr] <= push_tick;
        trace_wr <= trace_wr + 6'd1;
      end
      if (trace_pop) trace_rd <= trace_rd + 6'd1;
      if (trace_push_en && trace_pop) ;
      else if (trace_push_en) trace_count <= trace_count + 7'd1;
      else if (trace_pop) trace_count <= trace_count - 7'd1;

      // ---- image byte buffer (single writer of head/tail/count) ------------------------
      if (bf_push) begin
        bfifo[btail[3:0]]          <= avm_writedata[7:0];
        bfifo[btail[3:0] + 4'd1]   <= avm_writedata[15:8];
        bfifo[btail[3:0] + 4'd2]   <= avm_writedata[23:16];
        bfifo[btail[3:0] + 4'd3]   <= avm_writedata[31:24];
        btail <= btail + 5'd4;
      end
      if (ld_consume) bhead <= bhead + 5'd1;
      if (bf_push) load_idle <= 16'd0;
      else if (ld_active && (load_idle != 16'hFFFF)) load_idle <= load_idle + 16'd1;
      // one writer of the byte count: pushes add four, consumed bytes drop one
      if (bf_push && ld_consume) bcount <= bcount + 5'd3;
      else if (bf_push) bcount <= bcount + 5'd4;
      else if (ld_consume) bcount <= bcount - 5'd1;

      // ---- load start -------------------------------------------------------------------
      if (ld_start) begin
        load_bank <= sel_bank;
        pend_slot <= sel_bank ? !active_slot1 : !active_slot0;
        load_state <= LD_HDR;
        hdr_b <= 4'd0;
        hdr_magic <= 32'd0;
        hdr_bad <= 1'b0;
        ent_bad <= 1'b0;
        f_bad <= 1'b0;
        c_bad <= 1'b0;
        bhead <= btail;   // first pushed byte sits at the current tail
      end

      // ---- load parser: one byte per clock ----------------------------------------------
      if (ld_consume) begin
        case (load_state)
          LD_HDR: begin
            case (hdr_b)
              4'd0, 4'd1, 4'd2, 4'd3: hdr_magic <= {hdr_magic[23:0], cur_byte};
              4'd4:   if (cur_byte != 8'd1) hdr_bad <= 1'b1;
              4'd5:   p_n_fields <= cur_byte;
              4'd6:   p_rows_hi <= cur_byte;
              4'd7:   p_n_rows <= {p_rows_hi, cur_byte};
              4'd8:   p_ns_hi <= cur_byte;
              4'd9:   p_n_symbols <= {p_ns_hi, cur_byte};
              4'd10:  p_n_outcomes <= cur_byte;
              4'd11:  p_default <= cur_byte;
              4'd12:  if (cur_byte != 8'd0) hdr_bad <= 1'b1;
              default: ;
            endcase
            if (hdr_b == 4'd13) begin
              if (cur_byte != 8'd0 || hdr_bad || (hdr_magic != MAGIC) ||
                  (p_n_fields < 8'd1) || (p_n_fields > B_MAX_FIELDS) ||
                  (p_n_outcomes < 8'd1) || (p_default >= p_n_outcomes) ||
                  (p_n_rows > W_MAX_ROWS)) begin
                load_state <= LD_FAIL;
              end else begin
                fb <= 4'd0;
                f_idx <= 6'd0;
                p_offset <= 9'd0;
                f_bad <= 1'b0;
                if (p_n_fields >= 8'd1) begin
                  load_state <= LD_FIELD;
                end
              end
            end else begin
              hdr_b <= hdr_b + 4'd1;
            end
          end

          LD_FIELD: begin
            if (fb == 4'd0) begin
              f_name_len <= cur_byte[3:0];
              if (cur_byte > 8'd10) f_bad <= 1'b1;
            end else if (fb == f_name_len + 4'd1) begin
              f_width_hi <= cur_byte;
            end else if (fb == f_name_len + 4'd2) begin
              f_width <= {f_width_hi, cur_byte};
            end else if (fb == f_name_len + 4'd3) begin
              f_kind <= cur_byte;
            end else if (fb == f_name_len + 4'd4) begin
              f_vindex_hi <= cur_byte;
            end else if (fb == f_name_len + 4'd5) begin
              f_vindex <= {f_vindex_hi, cur_byte};
            end

            if (fb == 4'd15) begin
              fb <= 4'd0;
              if (f_bad || (f_base > 2'd2) || (f_width != f_exp_width[15:0]) ||
                  (f_vindex >= 16'd32) || (f_off_next > {1'b0, B_MAX_BITS})) begin
                load_state <= LD_FAIL;
              end else begin
                p_offset <= f_off_next[8:0];
                f_idx <= f_idx + 6'd1;
                if ({2'b0, f_idx} + 8'd1 == p_n_fields) begin
                  // fields done: symbols, then outcomes, then rows
                  f_bad <= 1'b0;
                  if (p_n_symbols != 16'd0) begin
                    load_state <= LD_SYMBOL;
                    entries_left <= p_n_symbols;
                    eb <= 5'd0;
                  end else if (p_n_outcomes != 8'd0) begin
                    load_state <= LD_OUTCOME;
                    entries_left <= {8'b0, p_n_outcomes};
                    eb <= 5'd0;
                  end else if (p_n_rows != 16'd0) begin
                    load_state <= LD_ROWHDR;
                    rh_b <= 2'd0; r_idx <= 9'd0; comp_base <= 11'd0;
                  end else begin
                    load_state <= LD_DONE;
                  end
                end
              end
            end else begin
              fb <= fb + 4'd1;
            end
          end

          LD_SYMBOL, LD_OUTCOME: begin
            if (eb == 5'd0 && cur_byte > 8'd15) ent_bad <= 1'b1;  // malformed entry
            if (eb == 5'd15) begin
              eb <= 5'd0;
              ent_bad <= 1'b0;
              if (ent_bad) begin
                load_state <= LD_FAIL;
              end else if (entries_left <= 16'd1) begin
                // section finished: outcomes, then rows
                if (load_state == LD_SYMBOL && p_n_outcomes != 8'd0) begin
                  load_state <= LD_OUTCOME;
                  entries_left <= {8'b0, p_n_outcomes};
                end else if (p_n_rows != 16'd0) begin
                  load_state <= LD_ROWHDR;
                  rh_b <= 2'd0; r_idx <= 9'd0; comp_base <= 11'd0;
                end else begin
                  load_state <= LD_DONE;
                end
              end else begin
                entries_left <= entries_left - 16'd1;
              end
            end else begin
              eb <= eb + 5'd1;
            end
          end

          LD_ROWHDR: begin
            case (rh_b)
              2'd2: r_outcome <= cur_byte;
              2'd3: r_n <= cur_byte;
              default: ;
            endcase
            if (rh_b == 2'd3) begin
              if (cur_byte > B_MAX_COMPS || (r_outcome >= p_n_outcomes)) begin
                load_state <= LD_FAIL;
              end else if (cur_byte == 8'd0) begin
                // an empty row matches everything: store and advance
                r_idx <= r_idx + 9'd1;
                rh_b <= 2'd0;
                if (r_idx + 9'd1 >= {1'b0, p_n_rows[8:0]}) begin
                  load_state <= LD_DONE;
                end
              end else begin
                load_state <= LD_COMP;
                cb <= 4'd0;
                c_bad <= 1'b0;
                c_i <= 4'd0;
              end
            end else begin
              rh_b <= rh_b + 2'd1;
            end
          end

          LD_COMP: begin
            case (cb)
              4'd0: c_field_hi <= cur_byte;
              4'd1: c_field <= {c_field_hi, cur_byte};
              4'd2: c_op <= cur_byte;
              4'd3: if (cur_byte != 8'd0) c_bad <= 1'b1;
              4'd4: c_value[31:24] <= cur_byte;
              4'd5: c_value[23:16] <= cur_byte;
              4'd6: c_value[15:8] <= cur_byte;
              4'd7: c_value[7:0] <= cur_byte;
              4'd8, 4'd9, 4'd10:
                if (cur_byte != 8'd0) c_bad <= 1'b1;
              default: ;
            endcase
            if (cb == 4'd11) begin
              cb <= 4'd0;
              if (c_bad || (c_field >= {8'b0, p_n_fields}) || (c_op > 8'd1)) begin
                load_state <= LD_FAIL;
              end else begin
                c_i <= c_i + 4'd1;
                if ({4'b0, c_i} + 8'd1 == r_n) begin
                  // row complete
                  comp_base <= comp_base + {7'b0, r_n[3:0]};
                  r_idx <= r_idx + 9'd1;
                  if (r_idx + 9'd1 >= {1'b0, p_n_rows[8:0]}) begin
                    load_state <= LD_DONE;
                  end else begin
                    load_state <= LD_ROWHDR;
                    rh_b <= 2'd0;
                  end
                end
              end
            end else begin
              cb <= cb + 4'd1;
            end
          end

          default: ;
        endcase
      end

      // ---- one-cycle commit / refusal states ----------------------------------------
      if (load_state == LD_DONE) begin
        if (load_bank) begin
          active_slot1 <= pend_slot;
          if (pend_slot) sv11 <= 1'b1; else sv10 <= 1'b1;
        end else begin
          active_slot0 <= pend_slot;
          if (pend_slot) sv01 <= 1'b1; else sv00 <= 1'b1;
        end
        slot_nrows[load_slot_ix] <= p_n_rows[8:0];
        slot_default[load_slot_ix] <= p_default;
        load_state <= LD_IDLE;
        bcount <= 5'd0;
        bhead <= btail;
      end else if (load_state == LD_FAIL || ld_starved) begin
        // malformed or abandoned stream: the bank is left exactly as it was
        load_state <= LD_IDLE;
        bcount <= 5'd0;
        bhead <= btail;
      end

      // ---- reads (one-cycle registered response) --------------------------------------
      avm_readdatavalid <= avm_read;
      avm_readdata <= read_mux(avm_address);
    end
  end

  // --- read decode --------------------------------------------------------------------
  function automatic logic [31:0] read_mux(input logic [7:0] a);
    logic [31:0] r;
    logic [5:0] tix;
    begin
      case (a)
        8'h10: r = {31'b0, busy};
        8'h11: r = res_reg;
        8'h12: r = tick;
        8'h13: r = epoch;
        8'h14: r = {24'b0, in_flight0};
        8'h15: r = {24'b0, in_flight1};
        8'h16: r = dropped;
        8'h17: r = generation;
        8'h18: r = {31'b0, sel_bank};
        default: begin
          if (a < 8'h10) begin
            r = pkt_mem[a[3:0]];
          end else if ((a >= 8'h30) && (a < 8'hB0)) begin
            tix = t_ofs[6:1];
            if (a[0]) r = trace_tick[tix];
            else r = trace_res[tix];
          end else begin
            r = 32'd0;
          end
        end
      endcase
      read_mux = r;
    end
  endfunction

`ifdef FORMAL
  // Bounded proofs (rtl/formal/table_engine.sby, mode bmc):
  //   (a) a bank's in-flight counter never goes negative — the only decrement
  //       path is a scan completion, which presupposes this scan's own increment
  //   (b) a bank's loaded image only ever goes away through an *unrefused*
  //       release — a refused release (in flight, or mid-load) leaves the bank
  //       untouched
  //   (c) the completion trace never overwrites an unread entry — an append
  //       happens only while the ring has a free slot
  // Written as clocked immediate assertions (yosys `read -formal` friendly).
  initial assume (rst == 1'b1);

  wire rel_ok_b0 = avm_write && (avm_address == 8'h1A) && (avm_writedata[0] == 1'b0) &&
                   (in_flight0 == 8'd0) && !load_busy0;
  wire rel_ok_b1 = avm_write && (avm_address == 8'h1A) && (avm_writedata[0] == 1'b1) &&
                   (in_flight1 == 8'd0) && !load_busy1;

  reg sv00_q, sv01_q, sv10_q, sv11_q;
  reg rel_ok_b0_q, rel_ok_b1_q;
  always_ff @(posedge clk) begin
    if (rst) begin
      sv00_q <= 1'b0;
      sv01_q <= 1'b0;
      sv10_q <= 1'b0;
      sv11_q <= 1'b0;
      rel_ok_b0_q <= 1'b0;
      rel_ok_b1_q <= 1'b0;
    end else begin
      sv00_q <= sv00;
      sv01_q <= sv01;
      sv10_q <= sv10;
      sv11_q <= sv11;
      rel_ok_b0_q <= rel_ok_b0;
      rel_ok_b1_q <= rel_ok_b1;
    end
  end
  always @(posedge clk) begin
    if (!rst) begin
      a_inflight0_nonunderflow: assert (
          (scan_state != S_DONE) || (scan_bank != 1'b0) || (in_flight0 != 8'd0));
      a_inflight1_nonunderflow: assert (
          (scan_state != S_DONE) || (scan_bank != 1'b1) || (in_flight1 != 8'd0));

      b_release00_gates_unload: assert (
          !(sv00_q && !sv00) || rel_ok_b0_q);
      b_release01_gates_unload: assert (
          !(sv01_q && !sv01) || rel_ok_b0_q);
      b_release10_gates_unload: assert (
          !(sv10_q && !sv10) || rel_ok_b1_q);
      b_release11_gates_unload: assert (
          !(sv11_q && !sv11) || rel_ok_b1_q);

      c_trace_no_unread_overwrite: assert (
          !trace_push || (trace_count < W_TRACE_FULL));
    end
  end
`endif

endmodule

`default_nettype wire
