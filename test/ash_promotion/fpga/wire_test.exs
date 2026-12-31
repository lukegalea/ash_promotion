defmodule AshPromotion.Fpga.WireTest do
  @moduledoc """
  Wire format v1: image bytes round-trip, packet packing, result words, and
  the golden vectors of `test/support/fpga/wire_golden.jsonl` — the same file
  the W6a RTL testbench replays. A change here is a wire contract change.
  """

  use ExUnit.Case, async: true

  import Bitwise

  alias AshPromotion.Fpga.Wire

  @golden Path.expand(Path.join(__DIR__, "../../support/fpga/wire_golden.jsonl"))
  @int32_max_plus_one 1 <<< 31

  describe "decode_image/1" do
    test "round-trips a builder's image through bytes" do
      image = %Wire{
        fields: [
          %{index: 0, name: "flag", width: 1, kind: 1, valid_index: 0},
          %{index: 1, name: "state", width: 16, kind: 2, valid_index: 1}
        ],
        symbols: ["clear", "conflict"],
        outcomes: ["routine", "review"],
        rows: [%{priority: 0, outcome: 1, comparators: [{1, 0, 1}]}],
        default_outcome: 0
      }

      {:ok, bytes} = Wire.encode_image(image)
      {:ok, decoded} = Wire.decode_image(bytes)

      assert decoded.fields == image.fields
      assert decoded.symbols == image.symbols
      assert decoded.outcomes == image.outcomes
      assert decoded.rows == image.rows
      assert decoded.default_outcome == 0
    end

    test "the header bytes are pinned: magic, version, counts, default outcome" do
      image = %Wire{
        fields: [%{index: 0, name: "flag", width: 1, kind: 1, valid_index: 0}],
        symbols: [],
        outcomes: ["routine", "review", "not_applicable"],
        rows: [],
        default_outcome: 2
      }

      {:ok, <<header::binary-size(14), _rest::binary>>} = Wire.encode_image(image)

      assert header ==
               <<?A, ?P, ?T, ?I, 1::8, 1::8, 0::16, 0::16, 3::8, 2::8, 0::16>>

      # a zeroed 16-byte field entry, then the three outcome entries the header names
      field_entry = <<0::8, 0::16, 0::8, 0::16, 0::size(10 * 8)>>
      routine = <<7::8, "routine"::binary, 0::size(8 * 8)>>
      review = <<6::8, "review"::binary, 0::size(9 * 8)>>
      not_applicable = <<14::8, "not_applicable"::binary, 0::size(1 * 8)>>

      bytes =
        <<header::binary, field_entry::binary, routine::binary, review::binary,
          not_applicable::binary>>

      assert {:ok, decoded} = Wire.decode_image(bytes)
      assert decoded.default_outcome == 2
    end

    test "refuses a bad magic, a truncated image and trailing bytes" do
      assert {:error, {:bad_image, :malformed}} = Wire.decode_image("JUNKJUNK")
      assert {:error, {:bad_image, :malformed}} = Wire.decode_image(<<"APTI", 1::8>>)

      {:ok, bytes} =
        Wire.encode_image(%Wire{
          fields: [%{index: 0, name: "flag", width: 1, kind: 1, valid_index: 0}],
          symbols: [],
          outcomes: ["routine"],
          rows: [],
          default_outcome: 0
        })

      assert {:error, {:bad_image, :trailing_bytes}} = Wire.decode_image(<<bytes::binary, 0xFF>>)
      assert {:error, {:bad_image, :not_a_binary}} = Wire.decode_image(42)
    end

    test "refuses a comparator on a field the image does not declare" do
      image = %Wire{
        fields: [%{index: 0, name: "flag", width: 1, kind: 1, valid_index: 0}],
        symbols: [],
        outcomes: ["routine"],
        rows: [%{priority: 0, outcome: 0, comparators: [{5, 0, 1}]}],
        default_outcome: 0
      }

      assert {:error, {:bad_image, {:field_out_of_range, 5}}} = Wire.encode_image(image)
    end
  end

  describe "encode_packet/2" do
    @image %Wire{
      fields: [
        %{index: 0, name: "flag", width: 1, kind: 1, valid_index: 0},
        %{index: 1, name: "state", width: 16, kind: 2, valid_index: 1},
        %{index: 2, name: "amount", width: 32, kind: 0, valid_index: 2}
      ],
      symbols: ["clear", "conflict"],
      outcomes: ["routine"],
      rows: [],
      default_outcome: 0
    }

    test "packs the validity word then values little-endian, LSB-first in field order" do
      # flag(bit0) | state bits 1..16 | amount bits 17..48: value words = 2.
      {:ok, words} =
        Wire.encode_packet(@image, %{"flag" => true, "state" => "conflict", "amount" => 1})

      assert [valid, value0, value1] = words
      # all three fields present, bit per valid_index
      assert valid == 0b111
      # value bits: flag 1 at bit 0; state id 1 at bits 1..16; amount 1 at bit 17
      assert value0 == (1 ||| 1 <<< 1 ||| 1 <<< 17)
      assert value1 == 0
    end

    test "an absent or nil field leaves its validity bit unset, not a zero value" do
      {:ok, [valid, _value0, _value1]} = Wire.encode_packet(@image, %{"amount" => 5})
      assert valid == 0b100

      {:ok, [valid, _, _]} = Wire.encode_packet(@image, %{"flag" => nil})
      assert valid == 0
    end

    test "accepts atom keys and atom enum values like the packet payload does" do
      {:ok, [valid, value0, _]} = Wire.encode_packet(@image, %{flag: true, state: :clear})
      assert valid == 0b011
      assert value0 == 1
    end

    test "refuses unknown fields, unknown symbols and out-of-range integers" do
      assert {:error, {:unknown_field, "nope"}} = Wire.encode_packet(@image, %{"nope" => 1})

      assert {:error, {:unknown_symbol, "bogus", "state"}} =
               Wire.encode_packet(@image, %{"state" => "bogus"})

      assert {:error, {:value_out_of_range, "amount", @int32_max_plus_one}} =
               Wire.encode_packet(@image, %{"amount" => @int32_max_plus_one})

      assert {:error, {:bad_value_type, "flag", 5}} = Wire.encode_packet(@image, %{"flag" => 5})
    end

    test "negative integers pack as 32-bit two's complement" do
      {:ok, [_valid, value0, value1]} = Wire.encode_packet(@image, %{"amount" => -1})
      # -1 sets every bit of its 32-bit span (packet bits 17..48):
      # word0 carries bits 17..31, word1 bits 0..16.
      assert value0 >>> 17 == 0x7FFF
      assert value1 == 0x1FFFF
    end
  end

  describe "eval_image/2" do
    test "refuses a packet with the wrong word count" do
      image = one_field_image()
      expected = 1 + ceil(1 / 32)

      assert {:error, {:bad_packet_words, ^expected, 1}} = Wire.eval_image(image, [0])
    end

    test "equal priorities keep storage order (stable scan)" do
      image = %Wire{
        fields: [%{index: 0, name: "flag", width: 1, kind: 1, valid_index: 0}],
        symbols: [],
        outcomes: ["a", "b"],
        rows: [
          %{priority: 0, outcome: 0, comparators: [{0, 0, 1}]},
          %{priority: 0, outcome: 1, comparators: [{0, 0, 1}]}
        ],
        default_outcome: 0
      }

      {:ok, bytes} = Wire.encode_image(image)
      {:ok, decoded} = Wire.decode_image(bytes)
      {:ok, words} = Wire.encode_packet(decoded, %{"flag" => true})

      assert {:ok, 0, 0} = Wire.eval_image(decoded, words)
    end

    test "a row matches only when every comparator is true" do
      image = %Wire{
        fields: [
          %{index: 0, name: "a", width: 1, kind: 1, valid_index: 0},
          %{index: 1, name: "b", width: 1, kind: 1, valid_index: 1}
        ],
        symbols: [],
        outcomes: ["x", "y"],
        rows: [%{priority: 0, outcome: 1, comparators: [{0, 0, 1}, {1, 0, 1}]}],
        default_outcome: 0
      }

      words = Wire.encode_packet(image, %{"a" => true, "b" => false})
      assert {:ok, [valid, _]} = words
      assert valid == 0b11
      assert {:ok, 0, 0} = Wire.eval_image(image, elem(words, 1))
    end
  end

  describe "result words" do
    test "encode_result/3 puts status in the low two bits of value::30" do
      assert [word1, tick] = Wire.encode_result(2, 5, 999)
      assert word1 == (5 <<< 2) + 2
      assert tick == 999

      assert {:ok, 2, 5, 999} = Wire.decode_result([word1, tick])
    end

    test "the value field holds 30 bits" do
      max_value = (1 <<< 30) - 1
      [word1, _tick] = Wire.encode_result(0, max_value, 0)
      assert word1 >>> 2 == max_value
      assert {:error, {:bad_result, :out_of_range}} = Wire.encode_result(0, 1 <<< 30, 0)
    end
  end

  describe "golden vectors (the W6a testbench replays this file)" do
    test "every line reproduces its words, status and value" do
      assert File.exists?(@golden), "run `mix ash_promotion.wire_golden` to regenerate"

      lines =
        @golden
        |> File.read!()
        |> String.split("\n", trim: true)
        |> Enum.map(&Jason.decode!/1)

      assert length(lines) >= 20, "the golden file is suspiciously thin"

      for line <- lines do
        image =
          line["image_b64"]
          |> Base.decode64!()
          |> then(fn bytes ->
            assert {:ok, decoded} = Wire.decode_image(bytes)
            decoded
          end)

        assert {:ok, words} = Wire.encode_packet(image, line["packet"]),
               "#{line["name"]}: packet encoding diverged"

        assert words == line["words"], "#{line["name"]}: words diverged"

        assert {:ok, status, value} = Wire.eval_image(image, words),
               "#{line["name"]}: evaluation errored"

        assert {status, value} == {line["status"], line["value"]},
               "#{line["name"]}: answered #{status}/#{value}, golden says #{line["status"]}/#{line["value"]}"
      end
    end

    test "the golden file pins the absent-as-false and the maybe semantics by name" do
      names =
        @golden
        |> File.read!()
        |> String.split("\n", trim: true)
        |> Enum.map(&(&1 |> Jason.decode!() |> Map.fetch!("name")))

      assert "boolean_eq_false_absent_matches" in names
      assert "maybe_absent_answers_unknown" in names
      assert "deny_fire_wins_over_earlier_compliant" in names
      assert "straddle_high_bool_eq_matches" in names
    end
  end

  defp one_field_image do
    %Wire{
      fields: [%{index: 0, name: "flag", width: 1, kind: 1, valid_index: 0}],
      symbols: [],
      outcomes: ["routine"],
      rows: [],
      default_outcome: 0
    }
  end
end
