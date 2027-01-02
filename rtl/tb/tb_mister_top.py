"""W6b cocotb testbench for `mister_table_engine_top` (Verilator).

The DE10 top through its real interface: every access is an AXI-Lite
transaction on the ports the Cyclone V lightweight bridge drives, at the
byte offsets the HPS sees inside the 0xFF200000 window (register R lives at
offset 4*R). The engine behind the adapter is the W6a core, so the golden
replay is byte-identical to `tb_table_engine`'s — the same vectors, the same
expectations, one extra layer of glue under test.

Two tests:

* `test_mister_golden_replay` — replays every `wire_golden.jsonl` vector:
  BANK_SELECT, the image stream, the packet words, one evaluate command, then
  RESULT, TICK and the completion trace — all through AXI.
* `test_mister_registers` — the device-register semantics across the
  adapter, mirrored from `tb_table_engine.test_device_registers`: reset
  values, activate on a loaded bank bumps EPOCH and GENERATION while an
  empty bank moves nothing, a refused evaluate counts in DROPPED and still
  takes its tick, a long scan keeps IN_FLIGHT observable and refuses a
  mid-scan release, two banks hold different images, a malformed stream
  leaves the previous image serving, and a second evaluate while busy is
  refused.
"""

import base64
import json
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge

sys.path.insert(0, str(Path(__file__).resolve().parent))
import image_builder  # noqa: E402

REPO = Path(__file__).resolve().parents[2]
GOLDEN = REPO / "test" / "support" / "fpga" / "wire_golden.jsonl"

REG_CMD = 0x10
REG_RESULT = 0x11
REG_TICK = 0x12
REG_EPOCH = 0x13
REG_IN_FLIGHT = {0: 0x14, 1: 0x15}
REG_DROPPED = 0x16
REG_GENERATION = 0x17
REG_BANK_SELECT = 0x18
REG_ACTIVATE = 0x19
REG_RELEASE = 0x1A


class Axi:
    """Minimal AXI-Lite master driver: one transaction at a time."""

    def __init__(self, dut):
        self.dut = dut

    async def write(self, offset, data):
        d = self.dut
        d.axi_awaddr.value = offset & 0xFFFFFFFF
        d.axi_awid.value = 0
        d.axi_awlen.value = 0
        d.axi_awsize.value = 2
        d.axi_awburst.value = 1
        d.axi_wstrb.value = 0xF
        d.axi_wlast.value = 1
        d.axi_awvalid.value = 1
        d.axi_wdata.value = data & 0xFFFFFFFF
        d.axi_wvalid.value = 1
        aw_done = w_done = False
        while not (aw_done and w_done):
            await RisingEdge(d.clk)
            if int(d.axi_awvalid.value) and int(d.axi_awready.value):
                d.axi_awvalid.value = 0
                aw_done = True
            if int(d.axi_wvalid.value) and int(d.axi_wready.value):
                d.axi_wvalid.value = 0
                w_done = True
        d.axi_bready.value = 1
        while True:
            await RisingEdge(d.clk)
            if int(d.axi_bvalid.value):
                break
        d.axi_bready.value = 0
        await RisingEdge(d.clk)

    async def read(self, offset):
        d = self.dut
        d.axi_araddr.value = offset & 0xFFFFFFFF
        d.axi_arid.value = 0
        d.axi_arlen.value = 0
        d.axi_arsize.value = 2
        d.axi_arburst.value = 1
        d.axi_arvalid.value = 1
        while True:
            await RisingEdge(d.clk)
            if int(d.axi_arvalid.value) and int(d.axi_arready.value):
                d.axi_arvalid.value = 0
                break
        d.axi_rready.value = 1
        value = 0
        while True:
            await RisingEdge(d.clk)
            if int(d.axi_rvalid.value):
                value = int(d.axi_rdata.value)
                break
        d.axi_rready.value = 0
        await RisingEdge(d.clk)
        return value


class Dev:
    """The device-register facade over the AXI driver (tb_table_engine's Dev,
    one adapter deeper). Offsets are HPS byte offsets: 4 * register."""

    def __init__(self, dut):
        self.axi = Axi(dut)
        self.dut = dut
        self.tick = 0
        self.dropped = 0
        self.epoch = 0
        self.generation = 1
        self.trace_rd = 0

    async def write(self, reg, data):
        await self.axi.write(4 * reg, data)

    async def read(self, reg):
        return await self.axi.read(4 * reg)

    async def cycles(self, n):
        for _ in range(n):
            await RisingEdge(self.dut.clk)

    async def wait_idle(self, limit=5000):
        for _ in range(limit):
            if (await self.read(REG_CMD) & 1) == 0:
                return
        raise AssertionError("engine did not go idle")

    async def select_bank(self, bank):
        await self.write(REG_BANK_SELECT, bank)

    async def stream_image(self, data: bytes, drain=8):
        for w in image_builder.bytes_to_words(data):
            await self.write(0x20, w)
            await self.cycles(2)  # the parser drains one byte per clock
        await self.cycles(drain)  # trailing bytes plus the commit cycle

    async def load_image(self, bank, data: bytes):
        await self.select_bank(bank)
        await self.stream_image(data)

    async def write_packet(self, words):
        for i, w in enumerate(words):
            await self.write(i, w)

    async def evaluate(self, words):
        await self.write_packet(words)
        await self.write(REG_CMD, 1)

    async def result(self):
        word = await self.read(REG_RESULT)
        return word & 3, word >> 2

    async def read_trace(self):
        """Read the head entry (result word, tick); pops it."""
        addr = 0x30 + 2 * self.trace_rd
        word = await self.read(addr)
        tick = await self.read(addr + 1)
        self.trace_rd += 1
        return word, tick

    async def expect(self, status, value):
        await self.wait_idle()
        self.tick += 1
        t = await self.read(REG_TICK)
        assert t == self.tick, f"TICK {t} != {self.tick}"
        got = await self.result()
        assert got == (status, value), f"RESULT {got} != ({status}, {value})"
        entry_word, entry_tick = await self.read_trace()
        assert entry_word == image_builder.result_word(status, value)
        assert entry_tick == self.tick


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 2, units="ns").start())
    dut.rst.value = 1
    for name in (
        "axi_awaddr", "axi_awvalid", "axi_wdata", "axi_wvalid", "axi_bready",
        "axi_araddr", "axi_arvalid", "axi_rready",
    ):
        getattr(dut, name).value = 0
    for _ in range(2):
        await RisingEdge(dut.clk)
    dut.rst.value = 0
    await RisingEdge(dut.clk)


def vectors():
    with GOLDEN.open() as fh:
        return [json.loads(line) for line in fh if line.strip()]


def wide_image(rows=96, outcome=0):
    """A long scan: `rows` empty (always-matching) rows over three outcomes."""
    return image_builder.build_image(
        fields=[{"name": "flag", "width": 1, "kind": 0x01, "valid_index": 0}],
        symbols=[],
        outcomes=["routine", "review", "not_applicable"],
        default_outcome=2,
        rows=[
            {"priority": i, "outcome": outcome, "comparators": []} for i in range(rows)
        ],
    )


@cocotb.test()
async def test_mister_golden_replay(dut):
    await setup(dut)
    dev = Dev(dut)
    vs = vectors()
    mismatches = []

    for v in vs:
        image = base64.b64decode(v["image_b64"])
        parsed = image_builder.parse_image(image)
        words = image_builder.packet_words(parsed, v["packet"])
        if words != v["words"]:
            mismatches.append(f"{v['name']}: packet words diverge from golden")

        await dev.load_image(0, image)
        await dev.evaluate(words)
        try:
            await dev.expect(v["status"], v["value"])
        except AssertionError as exc:
            mismatches.append(f"{v['name']}: {exc}")
    dut._log.info("mister golden replay: %d vectors, %d mismatches", len(vs), len(mismatches))
    for m in mismatches:
        dut._log.error("%s", m)
    assert not mismatches, f"{len(mismatches)} mismatches"


@cocotb.test()
async def test_mister_registers(dut):
    await setup(dut)
    dev = Dev(dut)

    # reset values, seen through the adapter
    assert await dev.read(REG_TICK) == 0
    assert await dev.read(REG_EPOCH) == 0
    assert await dev.read(REG_GENERATION) == 1
    assert await dev.read(REG_DROPPED) == 0
    assert await dev.read(REG_IN_FLIGHT[0]) == 0
    assert await dev.read(REG_IN_FLIGHT[1]) == 0

    # packet words are readable back
    await dev.write(0x00, 0xDEADBEEF)
    assert await dev.read(0x00) == 0xDEADBEEF
    await dev.write(0x00, 0)

    # --- evaluate with no image: refused, counted in DROPPED, traced ------
    await dev.evaluate([0, 0])
    await dev.expect(2, 0)
    dev.dropped += 1
    assert await dev.read(REG_DROPPED) == dev.dropped

    # --- ACTIVATE on an unloaded bank moves nothing ------------------------
    await dev.write(REG_ACTIVATE, 0)
    assert await dev.read(REG_EPOCH) == 0
    assert await dev.read(REG_GENERATION) == 1

    # --- a long scan: in-flight observable, release refused mid-flight -----
    wide_img = wide_image()
    wide_words = image_builder.packet_words(image_builder.parse_image(wide_img), {"flag": True})
    await dev.load_image(0, wide_img)
    await dev.evaluate(wide_words)
    saw_in_flight = False
    for _ in range(10):
        if await dev.read(REG_IN_FLIGHT[0]) == 1:
            saw_in_flight = True
            break
    assert saw_in_flight, "in-flight count never observed during the scan"
    await dev.write(REG_RELEASE, 0)  # refused: bank untouched
    await dev.expect(0, 0)  # the first empty row matches, outcome routine
    assert await dev.read(REG_IN_FLIGHT[0]) == 0

    # the refused release did not unload: evaluate again
    await dev.evaluate([1, 1])
    await dev.expect(0, 0)

    # release for real, then evaluate refuses
    await dev.write(REG_RELEASE, 0)
    await dev.evaluate([1, 1])
    await dev.expect(2, 0)
    dev.dropped += 1
    assert await dev.read(REG_DROPPED) == dev.dropped

    # --- two banks hold different images ------------------------------------
    golden = vectors()[0]
    flag_image = base64.b64decode(golden["image_b64"])
    flag_words = image_builder.packet_words(image_builder.parse_image(flag_image), {"flag": True})
    await dev.load_image(1, flag_image)
    await dev.evaluate(flag_words)
    await dev.expect(golden["status"], golden["value"])

    await dev.select_bank(0)
    await dev.evaluate([1, 1])
    await dev.expect(2, 0)  # bank 0 was released; bank 1 keeps answering
    dev.dropped += 1
    assert await dev.read(REG_DROPPED) == dev.dropped

    # --- ACTIVATE bumps epoch and generation only on a loaded bank ---------
    await dev.select_bank(1)
    await dev.write(REG_ACTIVATE, 1)
    dev.epoch += 1
    dev.generation += 1
    assert await dev.read(REG_EPOCH) == dev.epoch
    assert await dev.read(REG_GENERATION) == dev.generation

    await dev.write(REG_ACTIVATE, 0)  # bank 0 empty: refused
    assert await dev.read(REG_EPOCH) == dev.epoch
    assert await dev.read(REG_GENERATION) == dev.generation

    # --- a malformed stream leaves the bank serving its previous image -----
    await dev.load_image(0, wide_img)
    await dev.evaluate([1, 1])
    await dev.expect(0, 0)
    bad = b"XXXX" + bytes((i * 7 + 3) & 0xFF for i in range(40))
    # each trailing word restarts a load; the idle timeout abandons the last
    # partial one and the bank keeps serving its previous image
    await dev.select_bank(0)
    await dev.stream_image(bad, drain=4200)
    await dev.evaluate([1, 1])
    await dev.expect(0, 0)

    # --- a second evaluate while busy is refused -----------------------------
    await dev.load_image(0, wide_image(rows=96))
    dev.tick += 1  # the accepted evaluate
    await dev.evaluate([1, 1])
    dev.tick += 1  # the refused evaluate
    dev.dropped += 1
    await dev.write(REG_CMD, 1)
    accept_tick = dev.tick - 1
    refuse_tick = dev.tick
    await dev.wait_idle()
    status, value = await dev.result()
    assert (status, value) == (0, 0), f"RESULT {(status, value)} != (0, 0)"
    assert await dev.read(REG_IN_FLIGHT[0]) == 0
    # trace order: the refusal completed mid-scan, the scan itself last
    word, entry_tick = await dev.read_trace()
    assert word == image_builder.result_word(2, 0), f"trace refusal word {word:#x}"
    assert entry_tick == refuse_tick, f"trace refusal tick {entry_tick} != {refuse_tick}"
    word, entry_tick = await dev.read_trace()
    assert word == image_builder.result_word(0, 0), f"trace scan word {word:#x}"
    assert entry_tick == accept_tick, f"trace scan tick {entry_tick} != {accept_tick}"
    assert await dev.read(REG_DROPPED) == dev.dropped

    assert await dev.read(REG_EPOCH) == dev.epoch
    assert await dev.read(REG_GENERATION) == dev.generation
    dut._log.info("mister registers: all scenarios passed")
