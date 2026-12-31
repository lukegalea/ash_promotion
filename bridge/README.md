# mister_bridge — the ARM-side daemon (W6b)

A static ARMv7 binary that lives on the MiSTer's HPS (Debian-ish Linux, the
board's 1 GB DDR3), mmaps the table engine's registers through the Cyclone V
**lightweight** HPS-to-FPGA bridge at `0xFF200000`, and serves the package's
`AshPromotion.Device.Bridge` backend over line-delimited JSON on TCP `:4317`.
One Go file, no cgo, no dependencies — the device's proven static-ARM recipe.

**The rule this daemon is built around: it never loads a core.** It never
opens `/dev/MiSTer_cmd` (never opens anything `O_WRONLY` there); loading a
core switches the CRT's mode and is the owner's attended act:

```
echo "load_core /media/fat/ShiftLeft/ShiftLeft_<date>.rbf" > /dev/MiSTer_cmd
```

Start the bridge *after* the load. A daemon that survives a core reload
changes its `generation` anyway (see below) — that change is the drift signal
the slot contract carries.

## Build

```
make build     # CGO_ENABLED=0 GOOS=linux GOARCH=arm GOARM=7, md5 receipt
make check     # go vet + go test (loopback protocol smoke) + a host build
```

The `go test` smoke runs anywhere (no board needed): it proves the JSON
framing, the id echo, the refusal codes and the RESULT word packing against a
null register file. It proves bytes, never register semantics — the
semantics are the fabric's, proven by the cocotb testbenches (`rtl/Makefile`)
and on the board by the attended board check.

## Run

```
mister_bridge [-addr :4317] [-mem /dev/mem] [-base 0xFF200000] [-null]
```

* `-base` must be page-aligned; the armv7 kernel uses 4 KiB pages and
  `mmap(2)` refuses a non-aligned offset with `EINVAL`. `0xFF200000` is
  4 KiB-aligned, so the map starts exactly at the engine's word 0 and one
  page (the register file ends at offset `0xB0`) covers everything. The map
  is `MAP_SHARED` `PROT_READ|PROT_WRITE` — stores must reach the fabric.
* The armv7 is little-endian: a 32-bit `/dev/mem` store puts the same word
  value on the AXI bus that `AshPromotion.Fpga.Wire` produced. Words are
  values, not byte streams.
* `-null` backs the registers with RAM (protocol smoke on a machine without
  the bridge — what `go test` uses). Never for a real device.

## Protocol

One JSON object per line, both directions. Requests:

| cmd | extra fields | effect on the registers |
|---|---|---|
| `hello` | — | none (the greeting; init answers it once) |
| `load` | `bank`, `image` (base64 wire-v1 bytes) | BANK_SELECT, then the image words into the stream window; the fabric commits atomically |
| `eval` | `bank`, `packet` (1..16 words) | BANK_SELECT, packet words 0x00.., CMD bit 0; polls the busy bit; reads RESULT + TICK |
| `activate` | `bank` | BANK_SELECT, ACTIVATE; the fabric bumps EPOCH+GENERATION iff the bank holds an image |
| `status` | — | reads TICK, EPOCH, IN_FLIGHT×2, DROPPED, GENERATION |
| `release` | `bank` | refused while the bank's IN_FLIGHT register is non-zero; else writes RELEASE |

Every response carries `id` (the request's), `ok`, `generation`, `epoch`,
`tick`. Additions: `eval` adds `status`, `value` (RESULT's
`(value::30 <<< 2) + status::2`); `status` adds `dropped` and
`in_flight: [bank0, bank1]`. Refusals are `{"ok":false,"error":"<code>"}`:
`bad_bank`, `bad_packet`, `bad_image` (header does not parse or carries
trailing bytes), `busy` (engine busy past the 2 s poll limit),
`bank_not_loaded` (the epoch did not move — observed on the bus, exactly the
fabric's refusal), `in_flight`.

The `generation` string is `<GEN register hex>-<daemon boot id>-n<nonce>`: it
changes when the daemon restarts **and** when the fabric changes (a core load
re-arms the GENERATION register and rewinds the EPOCH; the daemon observes the
rewind on its next command and folds it into every generation from then on).
A candidate prepared under one generation and answered under another was
never executed — the `{:stale_generation, gen}` drift the slot catches.

## Address map

`rtl/mister/README.md` is the human table (`0xFF200000 + 4*reg`); the
constants in `main.go` are transcribed from `rtl/table_engine.sv` and never
invented.

## Deployment (owner-side, for the record)

The binary ships by `scp -i ~/.ssh/stremio-dev-deploy` into
`/media/fat/Scripts/shift-left/`, verified with `md5sum` on both sides, and
runs under `tmux new-session -d -s sl` so the pane logs survive the session.
The workstation reaches it at `192.168.1.6:4317` (inbound to the device — no
workstation firewall rule involved); if the device filters the port, fall
back to an SSH forward and say so in the bench table. All of that is the
W6b **board** half — owner-gated, nothing in this repository performs it.
