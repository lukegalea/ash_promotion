# The DE10 top (W6b, board-free half)

`mister_table_engine_top.sv` wraps the W6a `table_engine` for the MiSTer's
DE10-Nano (Cyclone V SE 5CSEBA6U23I7): the engine behind a small AXI-Lite →
Avalon adapter (`mister_axi_adapter.sv`), on the HPS-to-FPGA **lightweight**
bridge, so the ARM side reaches every register at HPS address
`0xFF200000 + 4 * reg`. Both files are lint-clean standalone (Verilator +
Icarus, `make -C rtl lint`) and simulated through their real AXI interface
(`make -C rtl mister`): the golden replay and the device-register scenarios
of `tb_table_engine`, one adapter deeper.

The top is the whole fabric this wave owns. **No pin constraints, no Quartus
project, no synthesis claims** — the owner-side project (from
`MiSTer-devel/Template_MiSTer`, gated on the W6b rules of engagement) wires
`clk`, `rst` and the lightweight bridge's fabric-side AXI master to the top's
ports and leaves every other DE10 IO alone. `ShiftLeft_<date>.rbf` is its
output.

## Clock

One clock domain: `clk` is the HPS-to-FPGA interface clock that clocks the
lightweight bridge's fabric-side master. The engine's timing constants — one
image byte consumed per clock, the 128-clock load-abort window, the
one-word-per-four-clocks stream pace — are quoted at the **50 MHz** interface
clock (the natural programming for this bridge on the DE10-Nano):

| Constant | Value at 50 MHz |
|---|---|
| image byte drain rate | 1 byte/clk = 200 MB/s (a stream word never queues behind more than the 16-byte buffer) |
| load-abort window | 128 clocks = 2.56 µs without a stream word |
| stream pace bound | ≤ 1 word per 4 clocks = 80 ns apart (an AXI-Lite write through the bridge is far slower; the pace holds by construction) |
| image load wall time | ~26k bytes ≈ 0.52 ms of parse time, dominated by the word stream |
| evaluation wall time | worst ~5k clocks ≈ 100 µs at the wire-v1 cap (the scan fetches each row header and streams comparators at one per two clocks through M10K's synchronous reads); the daemon polls CMD busy — never a fixed delay |

No CDC anywhere: the adapter, the engine and the bridge master share `clk`.
The exact PLL/bridge wiring is owner-side (the template's `h2f_user0_clk`
class); nothing in the fabric needs a second clock.

## Address map (from the HPS side)

The engine's registers are **word-addressed**; the AXI adapter divides the
byte offset by four. On the ARM, an `/dev/mem` map of the lightweight bridge
window at `0xFF200000` (2 MiB; the daemon maps one 4 KiB page) reads and
writes these 32-bit little-endian words:

| HPS address | Register | R/W | Meaning |
|---|---|---|---|
| `0xFF200000..0xFF20003C` | packet words 0x00..0x0F | W (readback ok) | word 0 = validity bits, words 1..15 = packed field values (`Wire.encode_packet/2`) |
| `0xFF200040` | CMD (0x10) | W/R | write bit 0 = evaluate one packet; read bit 0 = engine busy |
| `0xFF200044` | RESULT (0x11) | R | last result word: `(value::30 <<< 2) + status::2` |
| `0xFF200048` | TICK (0x12) | R | completions so far (advances once per command, refused ones included) |
| `0xFF20004C` | EPOCH (0x13) | R | bumped by every successful ACTIVATE |
| `0xFF200050` / `0xFF200054` | IN_FLIGHT bank 0 / 1 (0x14/0x15) | R | scans in flight per bank |
| `0xFF200058` | DROPPED (0x16) | R | refused evaluates |
| `0xFF20005C` | GENERATION (0x17) | R | reset value 1; bumped by every successful ACTIVATE. On a board build this register **re-arms to its reset value when the fabric changes** (a core load), which is one half of the bridge daemon's generation signal |
| `0xFF200060` | BANK_SELECT (0x18) | R/W | bank 0/1 the image stream loads into and CMD evaluates against |
| `0xFF200064` | ACTIVATE (0x19) | W | bit 0 = bank; bumps EPOCH and GENERATION iff that bank holds an image |
| `0xFF200068` | RELEASE (0x1A) | W | bit 0 = bank; clears the bank iff its in-flight count is zero and no load is streaming into it |
| `0xFF200080..0xFF2000BC` | image stream (0x20..0x2F) | W | one 32-bit word per write (four image bytes, LSB first); addresses in the window alias |
| `0xFF2000C0..0xFF2002BC` | completion trace (0x30..0xAF) | R | 64 entries × 2 words (result word, tick); reading the head advances the read pointer |

The image-stream protocol, load commit semantics and the release/activate
refusal rules are the W6a contract — `rtl/table_engine.sv`'s header is the
specification; nothing here re-interprets it.

## Bank sizing — the arithmetic, and the measured fit

The engine is instantiated at the wire-v1 image cap it enforces at load
(n_fields ≤ 32, packed field bits ≤ 480, n_rows ≤ 256, comparators per row
≤ 8), with **two banks × two ping-pong slots** each (a load streams into the
inactive slot and commits by pointer flip, so a refused load never touches
the image being served). The image state lives in three **true M10K
memories** — one write port (the load parser), one clocked read port (the
scan engine; M10K has synchronous reads only, which is what makes the scan
multi-cycle):

| Array | Shape | Bits | Measured on Quartus 17.0.2 |
|---|---|---|---|
| comparator store `comp_mem` | 4 slots × 256 rows × 8 comps × 38 b | 311,296 | 38 M10K — `comp_mem_rtl_0`, 8192×38 simple dual port |
| row headers `row_hdr` | 4 slots × 256 × 23 b (outcome 8, n 4, comp_base 11) | 23,552 | 3 M10K — `row_hdr_rtl_0`, 1024×23 |
| field table `fields_mem` | 4 slots × 32 fields × 19 b | 2,432 | 1 M10K — `fields_mem_rtl_0`, 128×19 |
| packet buffer `pkt_mem` | 16 words × 32 b | 512 | registers |
| completion trace | 64 × 2 words × 32 b | 4,096 | registers (the constant-zero result-word bits are pruned; every live bit survives the fit) |
| byte fifo + device regs | bfifo 16×8 b, `slot_nrows`/`slot_default` (registers by size), tick/epoch/gen/dropped/in-flight/sel | ~200 | registers |
| **engine total** | | **≈ 342 Kib ≈ 41.8 KiB** | **42 M10K + ~6 k registers** |

Measured fit of the whole core — engine, template framework and the
lightweight-bridge atom — on Quartus Prime Lite 17.0.2, device
5CSEBA6U23I7 (`overlay/quartus/build.sh project`, first converged build of
the clocked-read engine, 2027-01-01): **9,185 / 41,910 ALMs (22 %),
15,626 registers, 99 / 553 M10K (18 %), 721,662 / 5,662,720 block memory
bits (13 %), 0 errors at every stage, 243 s wall** —
`mister_table_engine.rbf` 2 710 124 B, sha256 `34a3320b…1b55bc2`. The
device carries 553 M10K blocks (5,662,720 b): an order of magnitude above
what the engine's tables use.

For comparison, one wire-v1 **image** at the cap is
`14 B header + 32 × 16 B field entries + (symbols + outcomes) × 16 B +
256 × (4 + 8 × 12) B rows ≈ 26.1 KiB ≈ 6,532 stream words` — the size the
daemon streams and the load parser consumes into the arrays above; the fabric
never holds a whole image outside them.

## The one attended load (owner-side, for the record)

The fabric changes only when a person loads a core. The lane's rule (W6b
rules of engagement): no agent ever writes `/dev/MiSTer_cmd`; the load line
is printed for the owner (or run in his presence):

```
echo "load_core /media/fat/ShiftLeft/ShiftLeft_<date>.rbf" > /dev/MiSTer_cmd
```

Rollback is the symmetric `load_core /media/fat/menu.rbf` (returns to the
menu without a reboot). The bridge daemon (`bridge/` in the repository root)
starts *after* the load; its `generation` (fabric GENERATION register ×
daemon boot id) is the drift signal the `AshPromotion.Device.Bridge` backend
carries.

## What would live in the Quartus project (owner-gated, not here)

* `sys/` copied from the template as-is; the top instantiated beside
  `sys_top`'s fabric, `clk` on the bridge's user clock, `rst` from the
  fabric reset;
* the lightweight bridge master connected to the top's AXI ports (option A
  of the W6b plan — confirmed against the template's base design before the
  first build; options B/C, `/dev/MiSTer` mapping or the headless adder
  route, stay plan fallbacks);
* a minimal framebuffer page for the CRT (queue high-water mark,
  completions, fallback count) — an optional add-on to this top, not part of
  the board-free half.
