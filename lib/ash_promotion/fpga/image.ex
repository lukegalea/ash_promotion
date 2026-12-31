defmodule AshPromotion.Fpga.Image do
  @moduledoc """
  Lowers an `AshRules.Ir.Bundle` into a wire v1 table image — a transcription
  of `AshRules.Evaluator.Direct`'s semantics, not a second evaluator.

  ## The supported subset, and why it is exactly this

  The image is a decision table: rows scanned by ascending priority, first
  match answers its outcome, a *maybe* (some comparator unknown, none false)
  answers status `1` only when nothing matched, else the image's default
  outcome answers. Direct evaluates rules in id order, each as the
  applicability conjunction then the failure-conditions conjunction, the
  first non-true comparator deciding (`:not_applicable` / `:compliant` /
  `:unknown` / the asserted outcome). The lowering is exact for:

    * `combining: :first_applicable` — Direct is literally the first
      non-`:not_applicable` rule outcome in id order. Each rule must assert
      `:noncompliant` when it fires (a rule firing `:unknown`/`:error`
      makes Direct's overall that outcome untouched — never mapped, I9 —
      which a first-match table cannot answer without coercion, so it is
      refused). Each rule lowers to a
      fire row (its applicability comparators, then its failure conditions,
      all `eq`, asserting the rule's outcome) followed by one compliant row
      per failure condition (applicability as guards, the failure condition
      as `neq`): the fire row matching = the rule fires, a compliant row
      matching = compliant, all dead = `:not_applicable` and the scan moves
      on to the next rule. Rows stay in rule order.
    * `combining: :deny_overrides` with every rule asserting the same
      outcome `O` — the overall is then "any fire answers `O`, else any
      compliant, else `:not_applicable`", lowered as all fire rows (rule
      order) ahead of all compliant rows (rule order), default outcome
      `:not_applicable`.

  On the wire the translation is literal: `has` is `eq`, `neg` is `neq` —
  for a valid field the same comparison, and for an absent field both sides
  apply the fact's `missing` setting through the comparator's invalid-field
  rule (`as_false`: only a boolean compared against `0` matches), never a
  silent default. With every fact's absence semantics `missing: :false` /
  `:no_fact` no probe is ever unknown, so the *maybe* branch is unreachable
  and the two semantics coincide on every packet. A `missing: :unknown` fact
  would make Direct's per-rule `:unknown` dominate later rules' answers — a
  first-match table cannot express that ordering (a maybe never beats a
  later match), so such facts are refused.

  Everything else is refused with `{:error, {:unsupported, reason}}`, never
  lowered approximately: variables in literals (a packet field is one ground
  value), facts the wire cannot encode (types other than integer / boolean /
  closed-vocabulary atoms and strings), field or outcome names that do not
  fit a 16-byte entry, images over one packet validity word (32 fields), and
  outcome codes that are not dense.

  The property test (`test/ash_promotion/fpga/image_property_test.exs`) is
  the arbiter: for every generated supported bundle and fact set, the device
  path answers exactly `AshRules.evaluate/3`'s overall outcome.
  """

  import Bitwise
  alias AshPromotion.Fpga.Wire
  alias AshRules.Ir.Bundle
  alias AshRules.Ir.Fact
  alias AshRules.Ir.OutcomeDeclaration
  alias AshRules.Ir.Predicate
  alias AshRules.Ir.Var

  @field_max_name 10
  @entry_max_string 15
  @max_packet_fields 32

  # Wire kind bytes.
  @kind_integer 0
  @kind_boolean 1
  @kind_enum 2

  # The outcomes the table always carries besides the fired ones.
  @compliant :compliant
  @not_applicable :not_applicable

  @spec lower(term(), keyword()) ::
          {:ok, binary()} | {:error, {:unsupported, term()}} | {:error, term()}
  def lower(bundle, opts \\ [])

  def lower(%Bundle{} = bundle, opts) when is_list(opts) do
    if Code.ensure_loaded?(AshRules.Ir) do
      lower_bundle(bundle, opts)
    else
      {:error, :ash_rules_not_loaded}
    end
  end

  def lower(_other, _opts), do: {:error, {:unsupported, :not_a_bundle}}

  @doc "The image's SHA-256 content hash, hex — what a candidate's artifact carries."
  @spec sha256(binary()) :: String.t()
  def sha256(image) when is_binary(image) do
    :crypto.hash(:sha256, image) |> Base.encode16(case: :lower)
  end

  # --- lowering --------------------------------------------------------------

  defp lower_bundle(bundle, opts) do
    schema = Map.new(bundle.fact_schema.facts, fn %Fact{name: name} = fact -> {name, fact} end)

    with :ok <- check_combining(bundle),
         {:ok, fields} <- lower_fields(schema),
         {:ok, symbols} <- lower_symbols(schema),
         {:ok, outcomes, codes} <- lower_outcomes(bundle, opts),
         {:ok, rows} <- lower_rows(bundle, schema, fields, symbols, codes) do
      image = %Wire{
        fields: fields,
        symbols: symbols,
        outcomes: outcomes,
        rows: rows,
        default_outcome: Map.fetch!(codes, Atom.to_string(@not_applicable))
      }

      Wire.encode_image(image)
    end
  end

  defp check_combining(%Bundle{combining: combining})
       when combining in [:first_applicable, :deny_overrides],
       do: :ok

  defp check_combining(%Bundle{combining: combining}),
    do: {:error, {:unsupported, {:combining, combining}}}

  defp lower_fields(schema) do
    facts =
      schema
      |> Map.values()
      |> Enum.sort_by(& &1.name)

    with {:ok, fields} <- fields_of(facts, 0, []) do
      if length(fields) > @max_packet_fields do
        {:error, {:unsupported, {:too_many_fields, length(fields)}}}
      else
        {:ok, fields}
      end
    end
  end

  defp fields_of([], _index, acc), do: {:ok, Enum.reverse(acc)}

  defp fields_of(
         [%Fact{name: name, type: type, one_of: one_of, missing: missing} | rest],
         index,
         acc
       ) do
    cond do
      byte_size(name) > @field_max_name ->
        {:error, {:unsupported, {:field_name_too_long, name}}}

      missing not in [false, :no_fact] ->
        {:error, {:unsupported, {:missing_unknown_fact, name}}}

      type == :integer ->
        fields_of(rest, index + 1, [field_entry(index, name, @kind_integer) | acc])

      type == :boolean ->
        fields_of(rest, index + 1, [field_entry(index, name, @kind_boolean) | acc])

      type in [:atom, :string] and is_list(one_of) and one_of != [] ->
        fields_of(rest, index + 1, [field_entry(index, name, @kind_enum) | acc])

      true ->
        {:error, {:unsupported, {:field_type, name, type}}}
    end
  end

  defp field_entry(index, name, kind),
    do: %{index: index, name: name, width: width_for(kind), kind: kind, valid_index: index}

  defp width_for(@kind_integer), do: 32
  defp width_for(@kind_boolean), do: 1
  defp width_for(@kind_enum), do: 16

  defp lower_symbols(schema) do
    symbols =
      schema
      |> Map.values()
      |> Enum.filter(fn %Fact{type: type, one_of: one_of} ->
        type in [:atom, :string] and is_list(one_of)
      end)
      |> Enum.flat_map(fn %Fact{one_of: one_of} -> Enum.map(one_of, &to_name/1) end)
      |> Enum.uniq()
      |> Enum.sort()

    over = Enum.find(symbols, fn symbol -> byte_size(symbol) > @entry_max_string end)

    if over do
      {:error, {:unsupported, {:symbol_name_too_long, over}}}
    else
      {:ok, symbols}
    end
  end

  defp lower_outcomes(bundle, opts) do
    distinct = bundle.rules |> Enum.map(fn rule -> rule.outcome.outcome end) |> Enum.uniq()


    cond do
      not declarations_valid?(bundle) ->
        {:error, {:unsupported, {:fired_outcome, bad_fired_outcomes(bundle)}}}

      bundle.combining == :deny_overrides and length(distinct) > 1 ->
        {:error, {:unsupported, {:mixed_fired_outcomes, distinct}}}

      true ->
        fired =
          bundle.rules
          |> Enum.map(fn rule -> rule.outcome.outcome end)
          |> Enum.uniq()

        needed = Enum.uniq([@not_applicable, @compliant | fired])
        outcomes_from(needed, opts)
    end
  end

  defp outcomes_from(needed, opts) do
    over =
      Enum.find(needed, fn name -> byte_size(Atom.to_string(name)) > @entry_max_string end)

    if over do
      {:error, {:unsupported, {:outcome_name_too_long, over}}}
    else
      assign_outcomes(needed, opts[:outcome_codes])
    end
  end

  # A rule that fires must assert `:noncompliant` — what almost every rule
  # asserts, and the only fired outcome a first-match table can carry: a
  # rule firing `:unknown`/`:error` makes Direct's overall that outcome
  # untouched (never mapped, I9), which the table cannot answer without
  # coercing it into a value. `:deny_overrides` is only first-match when no
  # two rules can fire differently — refused above.
  defp declarations_valid?(bundle) do
    Enum.all?(bundle.rules, fn rule ->
      match?(%OutcomeDeclaration{}, rule.outcome) and rule.outcome.outcome == :noncompliant
    end)
  end

  defp bad_fired_outcomes(bundle) do
    bundle.rules
    |> Enum.filter(fn rule ->
      not match?(%OutcomeDeclaration{}, rule.outcome) or rule.outcome.outcome != :noncompliant
    end)
    |> Enum.map(fn rule -> {rule.id, rule.outcome && rule.outcome.outcome} end)
  end

  defp assign_outcomes(needed, nil) do
    names = Enum.sort(needed, &(Atom.to_string(&1) <= Atom.to_string(&2)))
    codes = Map.new(Enum.with_index(names), fn {name, code} -> {Atom.to_string(name), code} end)
    {:ok, Enum.map(names, &Atom.to_string/1), codes}
  end

  defp assign_outcomes(needed, outcome_codes) when is_map(outcome_codes) do
    needed
    |> Enum.map(&Atom.to_string/1)
    |> collect_codes(outcome_codes)
    |> dense_or_error()
  end

  defp assign_outcomes(_needed, _other), do: {:error, {:bad_outcome_codes, :not_a_map}}

  defp collect_codes(names, outcome_codes) do
    Enum.reduce_while(names, {:ok, %{}}, fn name, {:ok, acc} ->
      case code_for(name, outcome_codes) do
        {:ok, code} -> {:cont, {:ok, Map.put(acc, name, code)}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp code_for(name, outcome_codes) do
    code = outcome_codes[name] || outcome_codes[safe_atom(name)]

    if is_integer(code) and code >= 0 do
      {:ok, code}
    else
      {:error, {:bad_outcome_codes, {:missing_code, name}}}
    end
  end

  defp dense_or_error({:ok, mapping}) do
    values = Map.values(mapping)

    if Enum.sort(values) == Enum.to_list(0..(length(values) - 1)) do
      by_code = Map.new(mapping, fn {name, code} -> {code, name} end)
      outcomes = Enum.map(Enum.sort(Map.keys(by_code)), &Map.fetch!(by_code, &1))
      {:ok, outcomes, mapping}
    else
      {:error, {:bad_outcome_codes, :not_dense}}
    end
  end

  defp dense_or_error({:error, _} = error), do: error

  defp safe_atom(name) when is_binary(name), do: String.to_atom(name)

  # Rows, per rule in bundle order (already id-sorted): the fire row, then one
  # compliant row per failure condition. Priorities depend on the combining:
  # :first_applicable keeps strict rule order (fire, then its compliant rows);
  # :deny_overrides runs all fire rows ahead of all compliant rows.
  defp lower_rows(bundle, schema, fields, symbols, codes) do
    field_indexes = Map.new(fields, fn field -> {field.name, field.index} end)
    symbol_ids = Map.new(Enum.with_index(symbols), fn {symbol, id} -> {symbol, id} end)

    with {:ok, per_rule} <-
           rules_rows(bundle.rules, schema, field_indexes, symbol_ids, codes) do
      {fires, compliants} = Enum.unzip(per_rule)

      ordered =
        if bundle.combining == :first_applicable do
          Enum.flat_map(per_rule, fn {fire, compliants} -> [fire | compliants] end)
        else
          fires ++ Enum.concat(compliants)
        end

      {rows, _next_priority} =
        Enum.map_reduce(ordered, 0, fn row, priority ->
          {Map.delete(%{row | priority: priority}, :outcome_decl), priority + 1}
        end)

      if length(rows) > 65_535 do
        {:error, {:unsupported, {:too_many_rows, length(rows)}}}
      else
        {:ok, rows}
      end
    end
  end

  defp rules_rows(rules, schema, field_indexes, symbol_ids, codes) do
    rules
    |> Enum.reduce_while({:ok, []}, fn rule, {:ok, acc} ->
      case rule_rows(rule, schema, field_indexes, symbol_ids, codes) do
        {:ok, rows} -> {:cont, {:ok, [rows | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      {:error, _} = error -> error
    end
  end

  defp rule_rows(rule, schema, field_indexes, symbol_ids, codes) do
    with {:ok, app} <-
           comparators(rule.applicability, :eq, rule, schema, field_indexes, symbol_ids),
         {:ok, fail} <-
           comparators(rule.failure_conditions, :eq, rule, schema, field_indexes, symbol_ids),
         {:ok, fail_neg} <-
           comparators(rule.failure_conditions, :neq, rule, schema, field_indexes, symbol_ids) do
      fire = %{
        priority: 0,
        outcome: Map.fetch!(codes, Atom.to_string(rule.outcome.outcome)),
        comparators: app ++ fail,
        outcome_decl: rule.outcome.outcome
      }

      compliant_code = Map.fetch!(codes, Atom.to_string(@compliant))

      compliants =
        fail_neg
        |> Enum.map(fn neg ->
          %{
            priority: 0,
            outcome: compliant_code,
            comparators: app ++ [neg],
            outcome_decl: @compliant
          }
        end)

      {:ok, {fire, compliants}}
    end
  end

  defp comparators(predicates, phase, rule, schema, field_indexes, symbol_ids) do
    predicates
    |> Enum.reduce_while({:ok, []}, fn predicate, {:ok, acc} ->
      case comparator(predicate, phase, rule, schema, field_indexes, symbol_ids) do
        {:ok, comp} -> {:cont, {:ok, [comp | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, comps} -> {:ok, Enum.reverse(comps)}
      {:error, _} = error -> error
    end
  end

  defp comparator(
         %Predicate{op: op, subject: subject, name: name, value: value},
         phase,
         rule,
         schema,
         field_indexes,
         symbol_ids
       ) do
    name = AshRules.Ir.name(name)

    cond do
      var?(subject) or var?(value) ->
        {:error, {:unsupported, {:variable_predicate, rule.id, name}}}

      op not in [:has, :neg] ->
        {:error, {:unsupported, {:op, rule.id, op}}}

      not is_map_key(field_indexes, name) ->
        {:error, {:unsupported, {:undeclared_predicate, rule.id, name}}}

      true ->
        lower_comparator(
          op,
          phase,
          Map.fetch!(field_indexes, name),
          Map.fetch!(schema, name),
          value,
          symbol_ids
        )
    end
  end

  defp comparator(_other, _phase, rule, _schema, _field_indexes, _symbol_ids),
    do: {:error, {:unsupported, {:bad_predicate, rule.id}}}

  # The fire row tests each literal as it stands; a compliant row tests the
  # complement - the clause is false exactly when the complement holds.
  defp lower_comparator(op, phase, field_index, fact, value, symbol_ids) do
    case literal_value(value, fact, symbol_ids) do
      {:ok, wire_value} -> {:ok, {field_index, wire_op(op, phase), wire_value}}
      {:error, _} = error -> error
    end
  end

  defp wire_op(:has, :eq), do: 0
  defp wire_op(:neg, :eq), do: 1
  defp wire_op(:has, :neq), do: 1
  defp wire_op(:neg, :neq), do: 0

  defp var?(%Var{}), do: true
  defp var?(_), do: false

  defp literal_value(value, %Fact{name: name, type: type} = fact, symbol_ids) do
    case type do
      :boolean ->
        boolean_literal(value, name)

      :integer ->
        integer_literal(value, name)

      atom_or_string when atom_or_string in [:atom, :string] ->
        enum_literal(value, fact, symbol_ids)

      _other ->
        {:error, {:unsupported, {:field_type, name, type}}}
    end
  end

  defp boolean_literal(value, name) do
    if is_boolean(value) do
      {:ok, if(value, do: 1, else: 0)}
    else
      {:error, {:unsupported, {:literal_not_boolean, name, value}}}
    end
  end

  defp integer_literal(value, name) do
    if is_integer(value) and not is_boolean(value) and value >= -(1 <<< 31) and
         value <= (1 <<< 31) - 1 do
      {:ok, value &&& 0xFFFFFFFF}
    else
      {:error, {:unsupported, {:literal_out_of_range, name, value}}}
    end
  end

  defp enum_literal(value, %Fact{name: name, one_of: one_of}, symbol_ids) do
    case to_name(value) do
      nil ->
        {:error, {:unsupported, {:literal_not_in_vocabulary, name, value}}}

      literal ->
        if literal in Enum.map(one_of, &to_name/1) do
          {:ok, Map.fetch!(symbol_ids, literal)}
        else
          {:error, {:unsupported, {:literal_not_in_vocabulary, name, literal}}}
        end
    end
  end

  defp to_name(value) when is_binary(value), do: value
  defp to_name(value) when is_atom(value) and not is_boolean(value), do: Atom.to_string(value)
  defp to_name(_other), do: nil
end
