if Code.ensure_loaded?(Mix.Project) do
  defmodule Mix.Tasks.AshPromotion.WireGolden do
    @shortdoc "Regenerates test/support/fpga/wire_golden.jsonl (the wire v1 golden vectors)"
    @moduledoc """
    Writes the wire v1 golden vectors the wire test asserts against and the
    W6a RTL testbench replays. Deterministic: every case is built by hand
    here (including the `missing: :unknown` image the lowering refuses) and
    the words, statuses and values are computed by
    `AshPromotion.Fpga.Wire` itself. Re-run and diff whenever the wire
    changes — a diff is a wire contract change, never noise.
    """

    use Mix.Task

    import Bitwise

    alias AshPromotion.Fpga.Wire

    @path "test/support/fpga/wire_golden.jsonl"

    @impl Mix.Task
    def run(_args) do
      cases = [
        boolean_cases(),
        boolean_absent_as_false_case(),
        integer_negative_case(),
        neg_enum_case(),
        priority_case(),
        compliant_row_case(),
        deny_overrides_order_case(),
        maybe_unknown_case(),
        straddle_case(),
        default_only_case()
      ]

      json =
        cases
        |> List.flatten()
        |> Enum.map(&Jason.encode!/1)
        |> Enum.join("\n")

      File.mkdir_p!(Path.dirname(@path))
      File.write!(@path, json <> "\n")
      Mix.shell().info("wrote #{@path} (#{cases |> List.flatten() |> length()} vectors)")
    end

    defp boolean_cases do
      image =
        image(
          [field("flag", 1, 1)],
          [],
          ["routine", "review"],
          [row(0, 1, [{0, 0, 1}])],
          0
        )

      [
        vector("boolean_eq_true_matches", image, %{"flag" => true}, 0, 1),
        vector("boolean_eq_true_false_answers_default", image, %{"flag" => false}, 0, 0),
        vector("boolean_eq_true_absent_answers_default", image, %{}, 0, 0)
      ]
    end

    # Absence behaves as the value `false` (`AshRules.Facts.absence/2`):
    # eq against 0 on an invalid boolean field MATCHES. This is the
    # transcription Direct makes, pinned in bytes.
    defp boolean_absent_as_false_case do
      image =
        image(
          [field("flag", 1, 1)],
          [],
          ["routine", "review"],
          [row(0, 1, [{0, 0, 0}])],
          0
        )

      [
        vector("boolean_eq_false_absent_matches", image, %{}, 0, 1),
        vector("boolean_eq_false_present_false_matches", image, %{"flag" => false}, 0, 1),
        vector("boolean_eq_false_present_true_answers_default", image, %{"flag" => true}, 0, 0)
      ]
    end

    defp integer_negative_case do
      image =
        image(
          [field("amount", 32, 0)],
          [],
          ["routine", "review"],
          [row(0, 1, [{0, 0, neg32(-3)}])],
          0
        )

      [
        vector("integer_eq_negative_matches", image, %{"amount" => -3}, 0, 1),
        vector("integer_eq_negative_other_answers_default", image, %{"amount" => 5}, 0, 0),
        vector("integer_eq_negative_absent_answers_default", image, %{}, 0, 0)
      ]
    end

    # neg lowers to neq: on an absent field (missing: :false, non-boolean
    # value) the probe mismatches the synthesized false and neg passes.
    defp neg_enum_case do
      image =
        image(
          [field("state", 16, 2)],
          ["clear", "conflict"],
          ["routine", "review"],
          [row(0, 1, [{0, 1, 1}])],
          0
        )

      [
        vector("neg_other_value_matches", image, %{"state" => "clear"}, 0, 1),
        vector("neg_negated_value_answers_default", image, %{"state" => "conflict"}, 0, 0),
        vector("neg_absent_passes", image, %{}, 0, 1)
      ]
    end

    defp priority_case do
      image =
        image(
          [field("amount", 32, 0)],
          [],
          ["routine", "review"],
          [row(0, 1, [{0, 0, 5}]), row(1, 0, [{0, 0, 7}])],
          0
        )

      [
        vector("first_priority_wins", image, %{"amount" => 5}, 0, 1),
        vector("second_priority_when_first_dead", image, %{"amount" => 7}, 0, 0),
        vector("no_row_matches_answers_default", image, %{"amount" => 9}, 0, 0)
      ]
    end

    # One rule: applicability (amount === 1) + failure condition (risk === 2)
    # lowering to its fire row and one compliant row — a compliant answer
    # exists because Direct distinguishes it from not_applicable.
    defp compliant_row_case do
      image =
        image(
          [field("amount", 32, 0), field("risk", 32, 0)],
          [],
          ["routine", "review", "not_applicable"],
          [
            row(0, 1, [{0, 0, 1}, {1, 0, 2}]),
            row(1, 0, [{0, 0, 1}, {1, 1, 2}])
          ],
          2
        )

      [
        vector("rule_fires", image, %{"amount" => 1, "risk" => 2}, 0, 1),
        vector("rule_compliant", image, %{"amount" => 1, "risk" => 9}, 0, 0),
        vector("rule_not_applicable_answers_default", image, %{"amount" => 9, "risk" => 2}, 0, 2)
      ]
    end

    # deny_overrides lowering: all fire rows ahead of all compliant rows.
    # r1: when ready === 1 then noncompliant unless amount === 1;
    # r2: when ready === 2 then noncompliant. A packet where r1 is
    # compliant and r2 fires must answer r2's fire, not r1's compliant.
    defp deny_overrides_order_case do
      image =
        image(
          [field("amount", 32, 0), field("ready", 32, 0)],
          [],
          ["noncompliant", "compliant", "not_applicable"],
          [
            row(0, 0, [{1, 0, 1}, {0, 0, 1}]),
            row(1, 0, [{1, 0, 2}]),
            row(2, 1, [{1, 0, 1}, {0, 1, 1}])
          ],
          2
        )

      [
        vector(
          "deny_fire_wins_over_earlier_compliant",
          image,
          %{"ready" => 2, "amount" => 9},
          0,
          0
        ),
        vector("deny_compliant_when_no_fire", image, %{"ready" => 1, "amount" => 9}, 0, 1),
        vector("deny_not_applicable_default", image, %{"ready" => 9, "amount" => 9}, 0, 2)
      ]
    end

    defp maybe_unknown_case do
      image =
        image(
          [field("amount", 32, 0x80)],
          [],
          ["routine", "review"],
          [
            row(0, 1, [{0, 0, 5}]),
            row(1, 0, [{0, 1, 5}])
          ],
          0
        )

      [
        vector("maybe_absent_answers_unknown", image, %{}, 1, 0),
        vector("maybe_present_eq_matches", image, %{"amount" => 5}, 0, 1),
        vector("maybe_present_neq_matches", image, %{"amount" => 7}, 0, 0)
      ]
    end

    # Thirty-one booleans plus one enum: 47 value bits over two words and
    # exactly one full validity word (bit 31 = the enum).
    defp straddle_case do
      fields =
        Enum.map(1..31, fn i ->
          field("b" <> String.pad_leading(Integer.to_string(i), 2, "0"), 1, 1)
        end)

      fields = fields ++ [field("state", 16, 2)]
      b31 = 30

      image =
        image(
          fields,
          ["clear"],
          ["routine", "review"],
          [row(0, 1, [{b31, 0, 1}]), row(1, 0, [{b31, 1, 1}])],
          0
        )

      false_packet =
        Map.new(
          Enum.map(1..31, fn i ->
            {"b" <> String.pad_leading(Integer.to_string(i), 2, "0"), false}
          end)
        )

      true_packet = Map.put(false_packet, "b31", true)

      [
        vector("straddle_all_false_neq_matches", image, false_packet, 0, 0),
        vector("straddle_high_bool_eq_matches", image, true_packet, 0, 1)
      ]
    end

    defp default_only_case do
      image = image([field("flag", 1, 1)], [], ["routine", "review", "not_applicable"], [], 2)

      [
        vector("no_rows_answers_default", image, %{"flag" => true}, 0, 2),
        vector("no_rows_absent_answers_default", image, %{}, 0, 2)
      ]
    end

    # --- builders --------------------------------------------------------------

    defp image(fields, symbols, outcomes, rows, default_outcome) do
      fields
      |> Enum.with_index(fn f, i -> Map.put(f, :index, i) end)
      |> then(
        &%Wire{
          fields: &1,
          symbols: symbols,
          outcomes: outcomes,
          rows: rows,
          default_outcome: default_outcome
        }
      )
    end

    defp field(name, width, kind),
      do: %{index: 0, name: name, width: width, kind: kind, valid_index: 0}

    defp row(priority, outcome, comparators),
      do: %{priority: priority, outcome: outcome, comparators: comparators}

    defp neg32(n), do: n + (1 <<< 32)

    defp vector(name, image, packet, status, value) do
      {:ok, bytes} = Wire.encode_image(image)
      {:ok, words} = Wire.encode_packet(image, packet)
      {:ok, got_status, got_value} = Wire.eval_image(image, words)

      unless got_status == status and got_value == value do
        raise "golden case #{name}: implementation answers #{got_status}/#{got_value}, expected #{status}/#{value}"
      end

      %{
        "name" => name,
        "image_b64" => Base.encode64(bytes),
        "packet" => packet,
        "words" => words,
        "status" => status,
        "value" => value
      }
    end
  end
end
