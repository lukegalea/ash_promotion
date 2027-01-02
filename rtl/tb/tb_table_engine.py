"""W6a cocotb testbench for `table_engine` (Verilator).

Two tests:

* `test_golden_replay` — replays `test/support/fpga/wire_golden.jsonl` in the
  exact order `AshPromotion.Device.Sim` performs a fixture: BANK_SELECT, the
  image stream into the bank, the packet words, one evaluate command, then the
  result word from RESULT, TICK and the completion trace. Before driving the
  device, each vector's image bytes are round-tripped through
  `image_builder` (the encode_image transcription) and its packet words are
  recomputed and checked against the golden words (the encode_packet
  transcription).
* `test_device_registers` — the bank semantics mirrored from Sim: refused
  evaluates count in DROPPED, ACTIVATE bumps EPOCH and GENERATION only on a
  loaded bank, RELEASE refuses while a completion is in flight and leaves the
  bank untouched, two banks hold different images, a malformed stream leaves
  the bank serving its previous image, and a second evaluate while busy is
  refused. Every completion lands in the trace with its own tick.

Register map (rtl/table_engine.sv header): 0x00..0x0F packet words, 0x10 CMD,
0x11 RESULT, 0x12 TICK, 0x13 EPOCH, 0x14/0x15 IN_FLIGHT, 0x16 DROPPED,
0x17 GENERATION, 0x18 BANK_SELECT, 0x19 ACTIVATE, 0x1A RELEASE, 0x20..0x2F
image stream (write), 0x30..0xAF completion trace (read).
"""

import base64
import json
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge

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
REG_TRACE_BASE = 0x30

IMAGE_WORDS_CAP = 600


class Dev:
    """Avalon-MM driver plus the testbench-side mirror of the device state."""

    def __init__(self, dut):
        self.dut = dut
        self.tick = 0
        self.dropped = 0
        self.epoch = 0
        self.generation = 1
        self.trace_rd = 0

    async def write(self, addr, data):
        dut = self.dut
        dut.avm_read.value = 0
        dut.avm_address.value = addr & 0xFF
        dut.avm_writedata.value = data & 0xFFFFFFFF
        dut.avm_write.value = 1
        await RisingEdge(dut.clk)
        dut.avm_write.value = 0
        await RisingEdge(dut.clk)

    async def read(self, addr):
        dut = self.dut
        dut.avm_write.value = 0
        dut.avm_address.value = addr & 0xFF
        dut.avm_read.value = 1
        await RisingEdge(dut.clk)
        dut.avm_read.value = 0
        await ReadOnly()
        assert int(dut.avm_readdatavalid.value) == 1, f"no readdatavalid @ {addr:#x}"
        value = int(dut.avm_readdata.value)
        await RisingEdge(dut.clk)
        return value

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
        words = image_builder.bytes_to_words(data)
        assert len(words) <= IMAGE_WORDS_CAP
        for w in words:
            await self.write(0x20, w)
            await self.cycles(3)  # the parser drains one byte per clock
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

    async def check_tick(self):
        self.tick += 1
        t = await self.read(REG_TICK)
        assert t == self.tick, f"TICK {t} != {self.tick}"

    async def check_dropped(self):
        d = await self.read(REG_DROPPED)
        assert d == self.dropped, f"DROPPED {d} != {self.dropped}"

    async def read_trace(self):
        """Read the head entry (result word, tick); pops it."""
        addr = REG_TRACE_BASE + 2 * self.trace_rd
        word = await self.read(addr)
        tick = await self.read(addr + 1)
        self.trace_rd += 1
        return word, tick

    async def expect(self, status, value):
        await self.wait_idle()
        await self.check_tick()
        got_status, got_value = await self.result()
        assert (got_status, got_value) == (status, value), (
            f"RESULT ({got_status}, {got_value}) != ({status}, {value})"
        )
        word, entry_tick = await self.read_trace()
        assert word == image_builder.result_word(status, value), (
            f"trace result word {word:#x} != {image_builder.result_word(status, value):#x}"
        )
        assert entry_tick == self.tick, f"trace tick {entry_tick} != {self.tick}"


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 2, units="ns").start())
    dut.rst.value = 1
    dut.avm_write.value = 0
    dut.avm_read.value = 0
    dut.avm_address.value = 0
    dut.avm_writedata.value = 0
    for _ in range(2):
        await RisingEdge(dut.clk)
    dut.rst.value = 0
    await RisingEdge(dut.clk)


def vectors():
    with GOLDEN.open() as fh:
        return [json.loads(line) for line in fh if line.strip()]


@cocotb.test()
async def test_golden_replay(dut):
    await setup(dut)
    dev = Dev(dut)
    vs = vectors()
    mismatches = []

    for v in vs:
        image = base64.b64decode(v["image_b64"])
        parsed = image_builder.parse_image(image)
        rebuilt = image_builder.encode_image(parsed)
        if rebuilt != image:
            mismatches.append(f"{v['name']}: encode_image round trip diverges")
        words = image_builder.packet_words(parsed, v["packet"])
        if words != v["words"]:
            mismatches.append(
                f"{v['name']}: packet words {words} != golden {v['words']}"
            )

        await dev.load_image(0, image)
        await dev.evaluate(words)
        await dev.wait_idle()
        dev.tick += 1
        status, value = await dev.result()
        if (status, value) != (v["status"], v["value"]):
            mismatches.append(
                f"{v['name']}: ({status}, {value}) != ({v['status']}, {v['value']})"
            )
        t = await dev.read(REG_TICK)
        if t != dev.tick:
            mismatches.append(f"{v['name']}: TICK {t} != {dev.tick}")
        word, entry_tick = await dev.read_trace()
        if word != image_builder.result_word(status, value) or entry_tick != dev.tick:
            mismatches.append(f"{v['name']}: trace entry ({word:#x}, {entry_tick})")
    dev.dut._log.info(
        "golden replay: %d vectors, %d mismatches", len(vs), len(mismatches)
    )
    for m in mismatches:
        dev.dut._log.error("%s", m)
    assert not mismatches, f"{len(mismatches)} mismatches"


def wide_image(rows=64, outcome=0):
    """A long scan: `rows` empty (always-matching) rows over three outcomes."""
    return image_builder.build_image(
        fields=[
            {"name": "flag", "width": 1, "kind": 0x01, "valid_index": 0},
        ],
        symbols=[],
        outcomes=["routine", "review", "not_applicable"],
        default_outcome=2,
        rows=[
            {"priority": i, "outcome": outcome, "comparators": []} for i in range(rows)
        ],
    )


@cocotb.test()
async def test_device_registers(dut):
    await setup(dut)
    dev = Dev(dut)

    # reset state
    assert await dev.read(REG_TICK) == 0
    assert await dev.read(REG_EPOCH) == 0
    assert await dev.read(REG_GENERATION) == 1
    assert await dev.read(REG_DROPPED) == 0
    assert await dev.read(REG_IN_FLIGHT[0]) == 0
    assert await dev.read(REG_IN_FLIGHT[1]) == 0
    assert await dev.read(REG_BANK_SELECT) == 0

    # write-only / unused addresses read as zero
    assert await dev.read(0x19) == 0
    assert await dev.read(0x1A) == 0
    assert await dev.read(0x2F) == 0

    # packet words are readable back
    await dev.write(0x00, 0xDEADBEEF)
    assert await dev.read(0x00) == 0xDEADBEEF
    await dev.write(0x00, 0)

    # BANK_SELECT takes only 0/1
    await dev.write(REG_BANK_SELECT, 5)
    assert await dev.read(REG_BANK_SELECT) == 0

    # --- evaluate with no image: refused, counted in DROPPED, traced -------
    await dev.evaluate([0, 0])
    await dev.expect(2, 0)
    dev.dropped += 1
    await dev.check_dropped()

    # --- ACTIVATE on an unloaded bank moves nothing ------------------------
    await dev.write(REG_ACTIVATE, 0)
    assert await dev.read(REG_EPOCH) == 0
    assert await dev.read(REG_GENERATION) == 1

    # --- RELEASE of an empty bank is a no-op --------------------------------
    await dev.write(REG_RELEASE, 0)

    wide_img = wide_image()
    wide_parsed = image_builder.parse_image(wide_img)
    wide_words = image_builder.packet_words(wide_parsed, {"flag": True})

    # --- a long scan: in-flight observable, release refused mid-flight -----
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
    await dev.check_dropped()

    # --- two banks hold different images ------------------------------------
    golden = vectors()[0]
    flag_image = base64.b64decode(golden["image_b64"])
    flag_parsed = image_builder.parse_image(flag_image)
    await dev.load_image(1, flag_image)

    await dev.evaluate(image_builder.packet_words(flag_parsed, {"flag": True}))
    await dev.expect(golden["status"], golden["value"])  # (0, 1)

    await dev.evaluate(image_builder.packet_words(flag_parsed, {"flag": False}))
    await dev.expect(0, 0)  # the same image's default outcome

    # bank 0 was released: evaluating it refuses while bank 1 keeps answering
    await dev.select_bank(0)
    await dev.evaluate([1, 1])
    await dev.expect(2, 0)
    dev.dropped += 1
    await dev.check_dropped()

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

    # --- RELEASE at zero in flight, then ACTIVATE refuses -------------------
    await dev.write(REG_RELEASE, 1)
    await dev.select_bank(1)
    await dev.evaluate([1, 1])
    await dev.expect(2, 0)
    dev.dropped += 1
    await dev.check_dropped()
    await dev.write(REG_ACTIVATE, 1)  # no longer loaded: refused
    assert await dev.read(REG_EPOCH) == dev.epoch
    assert await dev.read(REG_GENERATION) == dev.generation

    # --- a malformed stream leaves the bank serving its previous image -----
    await dev.load_image(0, wide_img)
    await dev.evaluate([1, 1])
    await dev.expect(0, 0)
    bad = b"XXXX" + bytes((i * 7 + 3) & 0xFF for i in range(40))
    # each trailing word restarts a load; the idle timeout abandons the last
    # partial one and the bank keeps serving its previous image
    await dev.stream_image(bad, drain=4200)

    await dev.evaluate([1, 1])
    await dev.expect(0, 0)

    # --- a second evaluate while busy is refused -----------------------------
    await dev.load_image(0, wide_image(rows=96))
    dev.tick += 1  # the accepted evaluate
    await dev.evaluate([1, 1])
    dev.tick += 1  # the refused evaluate
    dev.dropped += 1  # the refusal counts in DROPPED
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
    await dev.check_dropped()

    assert await dev.read(REG_EPOCH) == dev.epoch
    assert await dev.read(REG_GENERATION) == dev.generation
    dut._log.info("device registers: all scenarios passed")
