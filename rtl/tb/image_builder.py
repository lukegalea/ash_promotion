"""Wire-v1 image and packet builder for the RTL testbench.

A byte-level transcription of `AshPromotion.Fpga.Wire` (the single source of
wire semantics): `encode_image`'s layout, `encode_packet`'s packing, and the
image-bytes-to-MMIO-words convention (four image bytes per word, LSB first).
The testbench asserts, per golden vector, that this transcription round-trips
the golden image bytes exactly and reproduces the golden packet words — so
the RTL is driven by the same bytes Elixir produced.

Image bytes (big-endian multi-byte fields, Erlang binary layout):

    <<"APTI", version::8, n_fields::8, n_rows::16, n_symbols::16,
      n_outcomes::8, default_outcome::8, 0::16>>
    ++ field entries   (16 B each: name_len::8, name, width::16, kind::8,
                        valid_index::16, zero padding)
    ++ symbol entries  (16 B each: len::8, bytes, zero padding)
    ++ outcome entries (same shape)
    ++ rows            (priority::16, outcome::8, n::8, then n comparators
                        of 12 B: field::16, op::8, 0::8, value::32, 0::32)
"""

ENTRY_BYTES = 16


def parse_image(data: bytes) -> dict:
    assert data[0:4] == b"APTI", "bad magic"
    assert data[4] == 1, "bad version"
    n_fields = data[5]
    n_rows = int.from_bytes(data[6:8], "big")
    n_symbols = int.from_bytes(data[8:10], "big")
    n_outcomes = data[10]
    default_outcome = data[11]
    assert data[12:14] == b"\x00\x00", "reserved header bytes not zero"

    off = 14
    fields = []
    for index in range(n_fields):
        entry = data[off : off + ENTRY_BYTES]
        off += ENTRY_BYTES
        name_len = entry[0]
        name = entry[1 : 1 + name_len].decode()
        width = int.from_bytes(entry[1 + name_len : 3 + name_len], "big")
        kind = entry[3 + name_len]
        valid_index = int.from_bytes(entry[4 + name_len : 6 + name_len], "big")
        fields.append(
            {
                "index": index,
                "name": name,
                "width": width,
                "kind": kind,
                "valid_index": valid_index,
            }
        )

    symbols = _parse_entries(data, off, n_symbols)
    off += ENTRY_BYTES * n_symbols
    outcomes = _parse_entries(data, off, n_outcomes)
    off += ENTRY_BYTES * n_outcomes

    rows = []
    for _ in range(n_rows):
        priority = int.from_bytes(data[off : off + 2], "big")
        outcome = data[off + 2]
        n = data[off + 3]
        off += 4
        comparators = []
        for _ in range(n):
            field = int.from_bytes(data[off : off + 2], "big")
            op = data[off + 2]
            assert data[off + 3] == 0, "comparator reserved byte not zero"
            value = int.from_bytes(data[off + 4 : off + 8], "big")
            assert data[off + 8 : off + 12] == b"\x00" * 4, "comparator tail"
            off += 12
            comparators.append([field, op, value])
        rows.append(
            {"priority": priority, "outcome": outcome, "comparators": comparators}
        )

    assert off == len(data), "trailing bytes"
    return {
        "fields": fields,
        "symbols": symbols,
        "outcomes": outcomes,
        "rows": rows,
        "default_outcome": default_outcome,
    }


def _parse_entries(data: bytes, off: int, n: int) -> list:
    strings = []
    for _ in range(n):
        entry = data[off : off + ENTRY_BYTES]
        off += ENTRY_BYTES
        length = entry[0]
        assert length <= 15, "entry string too long"
        strings.append(entry[1 : 1 + length].decode())
    return strings


def encode_image(img: dict) -> bytes:
    def entry(string: bytes) -> bytes:
        assert len(string) <= 15
        return (bytes([len(string)]) + string).ljust(ENTRY_BYTES, b"\x00")

    def field_entry(f: dict) -> bytes:
        name = f["name"].encode()
        prefix = bytes([len(name)]) + name
        prefix += f["width"].to_bytes(2, "big")
        prefix += bytes([f["kind"]])
        prefix += f["valid_index"].to_bytes(2, "big")
        return prefix.ljust(ENTRY_BYTES, b"\x00")

    fields = sorted(img["fields"], key=lambda f: f["index"])
    rows = sorted(
        enumerate(img["rows"]), key=lambda p: (p[1]["priority"], p[0])
    )
    out = bytearray()
    out += b"APTI"
    out += bytes([1, len(fields)])
    out += len(img["rows"]).to_bytes(2, "big")
    out += len(img["symbols"]).to_bytes(2, "big")
    out += bytes([len(img["outcomes"]), img["default_outcome"]])
    out += b"\x00\x00"
    for f in fields:
        out += field_entry(f)
    for s in img["symbols"]:
        out += entry(s.encode())
    for o in img["outcomes"]:
        out += entry(o.encode())
    for _, row in rows:
        out += row["priority"].to_bytes(2, "big")
        out += bytes([row["outcome"], len(row["comparators"])])
        for field, op, value in row["comparators"]:
            out += field.to_bytes(2, "big")
            out += bytes([op, 0])
            out += value.to_bytes(4, "big")
            out += b"\x00" * 4
    return bytes(out)

def build_image(fields, symbols, outcomes, default_outcome, rows) -> bytes:
    return encode_image(
        {
            "fields": [dict(f, index=i) for i, f in enumerate(fields)],
            "symbols": symbols,
            "outcomes": outcomes,
            "default_outcome": default_outcome,
            "rows": rows,
        }
    )


def bytes_to_words(data: bytes) -> list:
    """Image bytes -> MMIO words: four bytes per word, byte 4k in the LSB."""
    padded = data + b"\x00" * ((-len(data)) % 4)
    return [
        int.from_bytes(padded[i : i + 4], "little") for i in range(0, len(padded), 4)
    ]


def packet_words(img: dict, payload: dict) -> list:
    """`AshPromotion.Fpga.Wire.encode_packet/2`'s packing: one validity word
    (bit i = the field whose valid_index is i is present) then the field
    values packed little-endian, LSB-first in declared field order."""
    valid = 0
    bits = 0
    total = 0
    for f in sorted(img["fields"], key=lambda f: f["index"]):
        value = payload.get(f["name"])
        if value is not None:
            valid |= 1 << f["valid_index"]
            bits |= _field_bits(img, f, value) << total
        total += f["width"]
    words = [valid]
    for i in range((total + 31) // 32):
        words.append((bits >> (32 * i)) & 0xFFFFFFFF)
    return words


def _field_bits(img: dict, f: dict, value) -> int:
    base = f["kind"] & 0x7F
    if base == 0:  # integer, 32 bits two's complement
        assert isinstance(value, int) and not isinstance(value, bool)
        assert -(1 << 31) <= value <= (1 << 31) - 1
        return value & 0xFFFFFFFF
    if base == 1:  # boolean, 1 bit
        assert isinstance(value, bool)
        return 1 if value else 0
    assert base == 2  # enum, 16-bit symbol id
    name = value if isinstance(value, str) else None
    assert name is not None
    return img["symbols"].index(name) & 0xFFFF


def result_word(status: int, value: int) -> int:
    """`(value::30 <<< 2) + status::2` — Wire.encode_result's first word."""
    return ((value & 0x3FFFFFFF) << 2) + (status & 3)
