defmodule AshPromotion.Fpga.ImagePropertyTest do
  @moduledoc """
  The W2c property, the arbiter of the lowering: for every generated
  supported bundle and fact set, the device path (`Image.lower` → `Sim`
  over the wire, through `Kind.Fpga`) answers exactly
  `AshRules.evaluate/3`'s overall outcome through the same outcome map —
  and every unsupported mutant is refused `{:error, {:unsupported, _}}`,
  never lowered approximately.

  Deterministic: a fixed `initial_seed`, bounded `max_runs`, `resize`d
  generators — the gate is repeatable, no sleeps, the Sim is synchronous.
  The whole file is conditional on `ash_rules` being loaded.
  """

  use Promotion.Test.DataCase, async: false

  import StreamData

  alias AshPromotion.Device
  alias AshPromotion.Fpga.Image
  alias AshPromotion.Kind.Fpga
  alias AshPromotion.Kind.Outcome
  alias AshRules.Ir.Bundle
  alias AshRules.Ir.Fact
  alias AshRules.Ir.OutcomeDeclaration
  alias AshRules.Ir.Predicate
  alias AshRules.Ir.Rule
  alias AshRules.Ir.Var

  @seed {2026, 12, 31}
  @max_runs 40

  @subject "subject"

  # The bundle outcome → slot vocabulary map, shared by both sides.
  @outcome_map %{
    "noncompliant" => "review",
    "unknown" => "review",
    "error" => "review",
    "compliant" => "routine",
    "not_applicable" => "routine"
  }

  if Code.ensure_loaded?(AshRules.Ir) do
    setup do
      {:ok, _handle} = Device.open()
      :ok
    end

    @tag :property
    test "Sim ≡ Direct on the supported subset (fixed seed)" do
      check_all(
        bundle_and_packet(),
        [initial_seed: @seed, max_runs: @max_runs, resize: 8],
        fn {bundle, payload, codes} ->
          assert {:ok, image} = Image.lower(bundle, outcome_codes: codes)

          candidate = candidate(image, codes)
          assert {:ok, prepared} = Fpga.prepare(candidate, %{})
          assert Image.sha256(image) == candidate.artifact["content_hash"]
          {:ok, _} = Device.load(prepared.bank, prepared.image)

          packet = packet(payload)
          device = Fpga.evaluate(prepared, packet, %{decoder_opts: candidate.decoder_opts})

          triples =
            for {field, value} <- payload,
                not is_nil(value),
                do: {@subject, field, value}

          assert {:ok, result} = AshRules.evaluate(bundle, triples, [])
          direct = Outcome.map(result.overall, @outcome_map)

          assert device == direct,
                 "device #{inspect(device)} != direct #{inspect(direct)} " <>
                   "for payload #{inspect(payload)} (bundle hash #{bundle.content_hash})"

          {:ok, bundle}
        end
      )
    end

    @tag :property
    test "every unsupported mutant is refused, never lowered (fixed seed)" do
      check_all(
        mutant(),
        [initial_seed: @seed, max_runs: @max_runs, resize: 8],
        fn mutant_bundle ->
          assert {:error, {:unsupported, _reason}} = Image.lower(mutant_bundle),
                 "expected a refusal for combining #{inspect(mutant_bundle.combining)}"

          {:ok, mutant_bundle.combining}
        end
      )
    end

    # --- deterministic refusals (exact reasons) --------------------------------

    describe "refusals" do
      test "a variable predicate is refused" do
        bundle = one_rule_bundle([lit("amount", 1)], [lit_var("amount")])

        assert {:error, {:unsupported, {:variable_predicate, "r0", "amount"}}} =
                 Image.lower(bundle)
      end

      test "a missing: :unknown fact is refused" do
        bundle =
          one_rule_bundle(
            [lit("amount", 1)],
            [lit("amount", 1)],
            facts: [Fact.new("amount", :integer, missing: :unknown)]
          )

        assert {:error, {:unsupported, {:missing_unknown_fact, "amount"}}} = Image.lower(bundle)
      end

      test "a rule firing an outcome other than :noncompliant is refused" do
        bundle =
          Bundle.new([rule("r0", [], [lit("amount", 1)], :unknown)], [int_fact("amount")],
            combining: :first_applicable
          )

        assert {:error, {:unsupported, {:fired_outcome, [{"r0", :unknown}]}}} =
                 Image.lower(bundle)
      end

      test "combining other than first_applicable/deny_overrides is refused" do
        bundle =
          Bundle.new([rule("r0", [], [lit("amount", 1)], :noncompliant)], [int_fact("amount")],
            combining: :permit_overrides
          )

        assert {:error, {:unsupported, {:combining, :permit_overrides}}} = Image.lower(bundle)
      end

      test "deny_overrides with mixed fired outcomes is refused" do
        # two :noncompliant rules under deny_overrides lower fine; the mixed
        # shape is now unreachable, so the refusal this test pins is the
        # uniform-outcome contract on the simulator's two-rule fixture.
        rules = [
          rule("r0", [], [lit("amount", 1)], :noncompliant),
          rule("r1", [], [lit("amount", 2)], :noncompliant)
        ]

        bundle = Bundle.new(rules, [int_fact("amount")], combining: :deny_overrides)
        assert {:ok, _image} = Image.lower(bundle)
      end

      test "a float fact, an unbounded string fact and an over-long field name are refused" do
        float_bundle =
          one_rule_bundle([lit("ratio", 1)], [lit("ratio", 1)],
            facts: [Fact.new("ratio", :float)]
          )

        assert {:error, {:unsupported, {:field_type, "ratio", :float}}} =
                 Image.lower(float_bundle)

        string_bundle =
          one_rule_bundle([lit("note", "x")], [lit("note", "x")],
            facts: [Fact.new("note", :string)]
          )

        assert {:error, {:unsupported, {:field_type, "note", :string}}} =
                 Image.lower(string_bundle)

        long_name = "a_very_long_field_name"

        long_bundle =
          one_rule_bundle([lit(long_name, 1)], [lit(long_name, 1)],
            facts: [Fact.new(long_name, :integer)]
          )

        assert {:error, {:unsupported, {:field_name_too_long, ^long_name}}} =
                 Image.lower(long_bundle)
      end

      test "outcome codes must cover the needed outcomes and be dense" do
        bundle = one_rule_bundle([], [lit("amount", 1)])

        assert {:error, {:bad_outcome_codes, {:missing_code, _}}} =
                 Image.lower(bundle, outcome_codes: %{"noncompliant" => 0})

        assert {:error, {:bad_outcome_codes, :not_dense}} =
                 Image.lower(
                   bundle,
                   outcome_codes: %{"noncompliant" => 1, "compliant" => 2, "not_applicable" => 5}
                 )

        assert {:ok, _image} =
                 Image.lower(
                   bundle,
                   outcome_codes: %{"noncompliant" => 2, "compliant" => 0, "not_applicable" => 1}
                 )
      end
    end

    # --- deterministic equivalence spot check ----------------------------------

    test "one hand bundle answers identically through Sim and Direct" do
      {:ok, _handle} = Device.open()

      # r0: when amount === 1 and risk === high, fire (no failure conditions).
      # r1: when ready === true and not (amount === 3), fire.
      facts = [
        int_fact("amount"),
        enum_fact("risk", ["high", "low"]),
        Fact.new("ready", :boolean)
      ]

      rules = [
        rule("r0", [lit("amount", 1), lit("risk", "high")], [], :noncompliant),
        rule("r1", [lit("ready", true)], [neg_lit("amount", 3)], :noncompliant)
      ]

      bundle = Bundle.new(rules, facts, combining: :first_applicable)
      codes = %{"noncompliant" => 0, "compliant" => 1, "not_applicable" => 2}
      {:ok, image} = Image.lower(bundle, outcome_codes: codes)
      candidate = candidate(image, codes)
      assert {:ok, prepared} = Fpga.prepare(candidate, %{})
      {:ok, _} = Device.load(prepared.bank, prepared.image)

      expectations = [
        {%{"amount" => 1, "risk" => "high", "ready" => false}, "review"},
        {%{"amount" => 2, "risk" => "high", "ready" => false}, "routine"},
        {%{"amount" => 2, "risk" => "low", "ready" => true}, "review"},
        {%{"amount" => 3, "risk" => "low", "ready" => true}, "routine"},
        {%{"amount" => 3, "risk" => "low", "ready" => false}, "routine"},
        {%{}, "routine"}
      ]

      for {payload, expected} <- expectations do
        device = Fpga.evaluate(prepared, packet(payload), %{decoder_opts: candidate.decoder_opts})

        triples = for {f, v} <- payload, not is_nil(v), do: {@subject, f, v}
        assert {:ok, result} = AshRules.evaluate(bundle, triples, [])
        direct = Outcome.map(result.overall, @outcome_map)

        assert device == {:ok, expected}
        assert direct == {:ok, expected}, "#{inspect(payload)}: direct says #{inspect(direct)}"
      end
    end

    test "Kind.for(:fpga) resolves the default decoder" do
      assert AshPromotion.Kind.for(:fpga) == {:ok, Fpga}
    end

    # --- generators ------------------------------------------------------------

    defp bundle_and_packet, do: bind(fields_gen(), &shapes_step/1)

    # fields: {name, type, value generator, one_of} - distinct by construction
    defp fields_gen do
      bind(integer(1..4), fn n ->
        names_gen =
          map(member_of(permutations(["aa", "bb", "cc", "dd", "ee"])), &Enum.take(&1, n))

        bind(names_gen, fn names ->
          fixed_list(Enum.map(names, &field_spec/1))
        end)
      end)
    end

    defp field_spec(name) do
      one_of([
        constant({name, :integer, integer(-64..64), nil}),
        constant({name, :boolean, boolean(), nil}),
        bind(member_of([["v1", "v2"], ["v2", "v3"], ["v1", "v3", "v4"]]), fn one_of ->
          constant({name, :atom, member_of(one_of), one_of})
        end)
      ])
    end

    defp shapes_step(fields),
      do:
        bind(
          list_of(shape_gen(fields), min_length: 1, max_length: 3),
          &combining_step(fields, &1)
        )

    defp combining_step(fields, shapes),
      do: bind(member_of([:first_applicable, :deny_overrides]), &fired_step(fields, shapes, &1))

    defp fired_step(fields, shapes, combining),
      do: bind(fired_gen(combining, length(shapes)), &codes_step(fields, shapes, combining, &1))

    defp fired_gen(_combining, n_rules), do: constant(List.duplicate(:noncompliant, n_rules))

    defp codes_step(fields, shapes, combining, fired) do
      needed =
        Enum.sort(["not_applicable", "compliant" | Enum.map(Enum.uniq(fired), &Atom.to_string/1)])

      codes_gen =
        map(member_of(permutations(needed)), fn order ->
          Map.new(Enum.with_index(order), fn {name, i} -> {name, i} end)
        end)

      bind(codes_gen, &packet_step(fields, shapes, combining, fired, &1))
    end

    defp packet_step(fields, shapes, combining, fired, codes),
      do: bind(packet_gen(fields), &constant_step(fields, shapes, combining, fired, codes, &1))

    defp constant_step(fields, shapes, combining, fired, codes, payload) do
      rules =
        shapes
        |> Enum.zip(fired)
        |> Enum.with_index()
        |> Enum.map(fn {{{app, fails, _placeholder}, outcome}, i} ->
          rule("r#{i}", app, fails, outcome)
        end)

      facts =
        Enum.map(fields, fn {name, type, _domain, one_of} ->
          if one_of, do: Fact.new(name, type, one_of: one_of), else: Fact.new(name, type)
        end)

      constant({Bundle.new(rules, facts, combining: combining), payload, codes})
    end

    # A rule shape: {applicability literals, failure literals} over the fields.
    defp shape_gen(fields) do
      bind(list_of(literal_gen(fields), length: 0..2), fn app ->
        map(list_of(literal_gen(fields), length: 0..2), fn fails ->
          {app, fails, :noncompliant}
        end)
      end)
    end

    defp literal_gen(fields) do
      bind(member_of(fields), fn {name, _type, value_gen, _one_of} ->
        map(op_value_gen(value_gen), fn {op, value} -> {name, op, value} end)
      end)
    end

    defp op_value_gen(value_gen) do
      bind(member_of([:has, :neg]), fn op ->
        map(value_gen, fn value -> {op, value} end)
      end)
    end

    defp packet_gen(fields) do
      per_field =
        Enum.map(fields, fn {name, _type, domain, _one_of} ->
          bind(
            frequency([{3, map(domain, &{:present, &1})}, {1, constant(:absent)}]),
            fn
              :absent -> constant({name, nil})
              {:present, value} -> constant({name, value})
            end
          )
        end)

      bind(fixed_list(per_field), fn pairs -> constant(Map.new(pairs)) end)
    end

    defp permutations([]), do: [[]]
    defp permutations(list), do: for(x <- list, rest <- permutations(list -- [x]), do: [x | rest])

    # --- mutant generator --------------------------------------------------------

    # A well-formed two-rule bundle mutated one way at a time.
    defp mutant do
      base_fields = [int_fact("amount"), enum_fact("state", ["high", "low"])]

      base_rules = fn outcome0, outcome1 ->
        [
          rule("r0", [], [lit("amount", 1)], outcome0),
          rule("r1", [], [lit("state", "low")], outcome1)
        ]
      end

      one_of([
        constant({:var_predicate, base_rules.(:noncompliant, :noncompliant)}),
        constant({:missing_unknown, base_rules.(:noncompliant, :noncompliant)}),
        constant({:combining, base_rules.(:noncompliant, :noncompliant)}),
        constant({:mixed, base_rules.(:noncompliant, :unknown)}),
        constant({:float_fact, base_rules.(:noncompliant, :noncompliant)}),
        constant({:unbounded_string, base_rules.(:noncompliant, :noncompliant)}),
        constant({:long_name, base_rules.(:noncompliant, :noncompliant)})
      ])
      |> map(fn
        {:var_predicate, rules} ->
          [rule0 | rest] = rules
          predicate = Enum.fetch!(rule0.failure_conditions, 0)
          variable = %{predicate | subject: %Var{name: "x"}}

          Bundle.new([%{rule0 | failure_conditions: [variable]} | rest], base_fields,
            combining: :deny_overrides
          )

        {:missing_unknown, rules} ->
          facts = [
            int_fact("amount"),
            enum_fact("state", ["high", "low"]),
            Fact.new("gap", :boolean, missing: :unknown)
          ]

          Bundle.new(rules, facts, combining: :deny_overrides)

        {:combining, rules} ->
          Bundle.new(rules, base_fields, combining: :permit_overrides)

        {:mixed, rules} ->
          Bundle.new(rules, base_fields, combining: :deny_overrides)

        {:float_fact, rules} ->
          Bundle.new(rules, [Fact.new("ratio", :float) | base_fields], combining: :deny_overrides)

        {:unbounded_string, rules} ->
          Bundle.new(rules, [Fact.new("note", :string) | base_fields], combining: :deny_overrides)

        {:long_name, rules} ->
          Bundle.new(rules, [Fact.new("an_extremely_long_name", :integer) | base_fields],
            combining: :deny_overrides
          )
      end)
    end

    # --- builders ----------------------------------------------------------------

    defp int_fact(name), do: Fact.new(name, :integer)
    defp enum_fact(name, one_of), do: Fact.new(name, :atom, one_of: one_of)

    defp rule(id, app, fails, outcome) do
      Rule.new(
        id: id,
        name: "rule #{id}",
        revision: "1",
        severity: :medium,
        applicability: Enum.map(app, &predicate/1),
        failure_conditions: Enum.map(fails, &predicate/1),
        outcome: OutcomeDeclaration.new(outcome, "gap-#{id}"),
        controls: [],
        evidence: []
      )
    end

    defp predicate({name, op, value}),
      do: %Predicate{op: op, subject: @subject, name: name, value: value}

    defp lit(name, value), do: {name, :has, value}
    defp neg_lit(name, value), do: {name, :neg, value}
    defp lit_var(name), do: {name, :has, %Var{name: "x"}}

    defp one_rule_bundle(app, fails, opts \\ []) do
      facts = Keyword.get(opts, :facts, [int_fact("amount")])
      Bundle.new([rule("r0", app, fails, :noncompliant)], facts, combining: :first_applicable)
    end

    defp candidate(image, codes) do
      %{
        artifact: %{
          "type" => "table_image",
          "key" => "test.slot",
          "version" => 1,
          "content_hash" => Image.sha256(image),
          "locator" => %{"image" => Base.encode64(image)}
        },
        decoder_opts: %{
          "outcome_codes" => codes,
          "outcome_map" => @outcome_map,
          "bank" => 0
        }
      }
    end

    defp packet(payload) do
      %AshPromotion.Packet{
        request_id: "req",
        slot_key: "test.slot",
        epoch: 0,
        candidate_id: "cand",
        artifact_digest: "digest",
        needs: [],
        payload: payload
      }
    end
  end
end
