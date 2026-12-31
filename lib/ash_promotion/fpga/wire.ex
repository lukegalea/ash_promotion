defmodule AshPromotion.Fpga.Wire do
  @moduledoc """
  Wire format v1 — the single source for Elixir, the RTL testbench (W6a) and
  the board bridge (W6b): image bytes, packet words, result words.

  ## Image bytes

      <<"APTI", version::8, n_fields::8, n_rows::16, n_symbols::16,
        n_outcomes::8, default_outcome::8, 0::16>>

  (The plan's reserved `0::24` tail carries the image's default outcome code
  in its first byte; the rest stays zero.) Then, in order:

    * one field entry per field, exactly 16 bytes:
      `name_len::8, name, width::16, kind::8, valid_index::16, zero padding`.
      Field kind: `0` integer (32 bits, two's complement), `1` boolean
      (1 bit), `2` enum (16-bit symbol id). Bit `0x80` on the kind byte
      marks a fact whose absence semantics are `missing: :unknown` — a
      comparator on an invalid such field is unknown; without the flag,
      absence behaves as the value `false` (a boolean field compared against
      `0` matches, anything else mismatches), exactly
      `AshRules.Facts.absence/2`.
    * one symbol entry per symbol, 16 bytes: `len::8, bytes, zero padding` —
      the enum vocabulary; a value's symbol id is its index.
    * one outcome entry per outcome, 16 bytes, same shape — an outcome code
      is its index.
    * one row per row: `priority::16, outcome::8, n::8`, then n comparators
      of 12 bytes: `field::16, op::8 (0 eq, 1 neq), 0::8, value::32`, the
      trailing 32 bits of each comparator reserved.

  ## Packet words

  One validity word (bit i = the field whose `valid_index` is i is present)
  followed by the field values packed little-endian, LSB-first in declared
  field order, into `ceil(total_bits/32)` words. A missing packet field is
  *invalid* — its bit unset — never zero. One validity word bounds a packet
  at 32 validity bits.

  ## Result words

  Two words: `(value::30 <<< 2) + status::2`, then the tick. Statuses:
  `0` answered (value = outcome code), `1` unknown, `2` refused.

  ## Evaluation

  A comparator on a valid field is `w == v` (eq) or `w != v` (neq) over the
  field's bits; on an invalid field it is unknown when the kind carries the
  `0x80` flag, else it matches only `v == 0` on a boolean field under eq —
  the `as_false` absence rule. A row matches iff every comparator is true;
  it is *maybe* iff none is false and some are unknown. Rows are scanned by
  ascending priority (stable by storage order): the first match answers its
  outcome code, else any maybe answers status `1`, else the image's default
  outcome answers.
  """

  import Bitwise

  @magic "APTI"
  @version 1

  @max_fields 255
  @max_rows 65_535
  @max_symbols 65_535
  @max_outcomes 255
  @max_row_comparators 255
  @packet_validity_bits 32
  @entry_bytes 16
  @entry_max_string 15
  @field_max_name 10

  @kind_integer 0
  @kind_boolean 1
  @kind_enum 2
  @missing_unknown_flag 0x80

  @op_eq 0
  @op_neq 1

  defstruct version: @version, fields: [], symbols: [], outcomes: [], rows: [], default_outcome: 0

  @type field :: %{
          required(:index) => non_neg_integer(),
          required(:name) => String.t(),
          required(:width) => pos_integer(),
          required(:kind) => non_neg_integer(),
          required(:valid_index) => non_neg_integer()
        }

  @type comparator ::
          {field_index :: non_neg_integer(), op :: 0 | 1, value :: non_neg_integer()}

  @type row :: %{
          required(:priority) => non_neg_integer(),
          required(:outcome) => non_neg_integer(),
          required(:comparators) => [comparator()]
        }

  @type t :: %__MODULE__{
          version: 1,
          fields: [field()],
          symbols: [String.t()],
          outcomes: [String.t()],
          rows: [row()],
          default_outcome: non_neg_integer()
        }

  # --- image bytes -----------------------------------------------------------

  @doc "Serializes a builder's image struct to wire v1 bytes."
  @spec encode_image(t()) :: {:ok, binary()} | {:error, {:bad_image, term()}}
  def encode_image(%__MODULE__{} = image) do
    case image_problem(image) do
      nil ->
        build_image(image)

      problem ->
        {:error, {:bad_image, problem}}
    end
  end

  def encode_image(_other), do: {:error, {:bad_image, :not_a_wire_struct}}

  defp image_problem(image) do
    n_fields = length(image.fields)
    n_outcomes = length(image.outcomes)

    cond do
      n_fields < 1 or n_fields > @max_fields ->
        {:bad_n_fields, n_fields}

      length(image.rows) > @max_rows ->
        {:too_many_rows, length(image.rows)}

      length(image.symbols) > @max_symbols ->
        {:too_many_symbols, length(image.symbols)}

      n_outcomes < 1 or n_outcomes > @max_outcomes ->
        {:bad_n_outcomes, n_outcomes}

      true ->
        shape_problem(image, n_fields, n_outcomes)
    end
  end

  defp shape_problem(image, n_fields, n_outcomes) do
    cond do
      MapSet.new(Enum.map(image.fields, & &1.index)) != MapSet.new(0..(n_fields - 1)) ->
        :field_indexes_not_dense

      image.default_outcome >= n_outcomes ->
        :default_outcome_out_of_range

      true ->
        nil
    end
  end

  defp build_image(image) do
    n_fields = length(image.fields)
    n_rows = length(image.rows)
    n_symbols = length(image.symbols)
    n_outcomes = length(image.outcomes)

    with :ok <- check_fields(image.fields),
         :ok <- check_strings(image.symbols),
         :ok <- check_strings(image.outcomes),
         :ok <- check_rows(image.rows, n_fields, n_outcomes) do
      header =
        <<@magic::binary, @version::8, n_fields::8, n_rows::16, n_symbols::16, n_outcomes::8,
          image.default_outcome::8, 0::16>>

      fields =
        image.fields
        |> Enum.sort_by(& &1.index)
        |> Enum.map(&encode_field/1)

      rows =
        image.rows
        |> Enum.sort_by(& &1.priority)
        |> Enum.map(&encode_row/1)

      {:ok,
       IO.iodata_to_binary([
         header,
         fields,
         Enum.map(image.symbols, &encode_entry/1),
         Enum.map(image.outcomes, &encode_entry/1),
         rows
       ])}
    end
  end

  @doc "Decodes wire v1 image bytes; rows come back in ascending priority order."
  @spec decode_image(binary()) :: {:ok, t()} | {:error, {:bad_image, term()}}
  def decode_image(binary) when is_binary(binary) do
    with <<@magic::binary, @version::8, n_fields::8, n_rows::16, n_symbols::16, n_outcomes::8,
           default_outcome::8, 0::16, rest::binary>> <- binary,
         :ok <- check_bounds(n_fields, n_rows, n_symbols, n_outcomes, default_outcome),
         {:ok, fields, rest} <- decode_fields(rest, n_fields),
         {:ok, symbols, rest} <- decode_entries(rest, n_symbols),
         {:ok, outcomes, rest} <- decode_entries(rest, n_outcomes),
         {:ok, rows, rest} <- decode_rows(rest, n_rows, n_fields, n_outcomes),
         :ok <- check_trailing(rest) do
      rows =
        rows
        |> Enum.with_index()
        |> Enum.sort_by(fn {row, i} -> {row.priority, i} end)
        |> Enum.map(&elem(&1, 0))

      {:ok,
       %__MODULE__{
         fields: fields,
         symbols: symbols,
         outcomes: outcomes,
         rows: rows,
         default_outcome: default_outcome
       }}
    else
      {:error, _} = error -> error
      _mismatch -> {:error, {:bad_image, {:step_mismatch, :diagnostic}}}
    end
  end

  def decode_image(_other), do: {:error, {:bad_image, :not_a_binary}}

  # --- packet words ----------------------------------------------------------

  @doc "Packs a payload (field name => value | nil; absent key = invalid) into packet words."
  @spec encode_packet(t(), map()) :: {:ok, [non_neg_integer()]} | {:error, term()}
  def encode_packet(%__MODULE__{} = image, payload) when is_map(payload) do
    with :ok <- packet_fits_validity_word(image),
         :ok <- check_payload_keys(image, payload),
         {:ok, {valid_bits, value_bits}} <- pack_fields(image, normalize_payload(payload)) do
      {:ok, [valid_bits | to_words(value_bits, ceil(total_bits(image) / 32))]}
    end
  end

  def encode_packet(_image, _payload), do: {:error, :payload_not_a_map}

  defp pack_fields(image, normalized) do
    offsets = bit_offsets(image)

    Enum.reduce_while(image.fields, {:ok, {0, 0}}, fn field, {:ok, acc} ->
      place_field(image, offsets, field, Map.get(normalized, field.name), acc)
    end)
  end

  defp place_field(_image, _offsets, _field, nil, acc), do: {:cont, {:ok, acc}}

  defp place_field(image, offsets, field, value, {valid, values}) do
    case field_bits(image, field, value) do
      {:ok, bits} ->
        {:cont,
         {:ok,
          {valid ||| 1 <<< field.valid_index,
           values + (bits <<< Map.fetch!(offsets, field.index))}}}

      {:error, _} = error ->
        {:halt, error}
    end
  end

  @doc "The packet words for a payload where every field is invalid."
  @spec all_invalid_words(t()) :: [non_neg_integer()]
  def all_invalid_words(%__MODULE__{} = image) do
    [0 | List.duplicate(0, ceil(total_bits(image) / 32))]
  end

  # --- evaluation ------------------------------------------------------------

  @doc """
  Evaluates packet words against a decoded image: `{:ok, status, value}`.
  The tick is the device's business (`AshPromotion.Device.Sim` adds it).
  """
  @spec eval_image(t(), [non_neg_integer()]) ::
          {:ok, 0 | 1 | 2, non_neg_integer()} | {:error, term()}
  def eval_image(%__MODULE__{} = image, words) when is_list(words) do
    expected = 1 + ceil(total_bits(image) / 32)

    if length(words) != expected do
      {:error, {:bad_packet_words, expected, length(words)}}
    else
      [valid_bits | value_words] = words
      rows = sorted_rows(image)
      row_statuses = row_statuses(image, rows, valid_bits, from_words(value_words))
      match = first_match(rows, row_statuses)

      cond do
        match != nil -> {:ok, 0, match.outcome}
        Enum.any?(row_statuses, &(&1 == :maybe)) -> {:ok, 1, 0}
        true -> {:ok, 0, image.default_outcome}
      end
    end
  end

  def eval_image(_image, _words), do: {:error, :words_not_a_list}

  defp row_statuses(image, rows, valid_bits, value_bits) do
    offsets = bit_offsets(image)

    Enum.map(rows, fn row ->
      statuses =
        Enum.map(
          row.comparators,
          &comparator_status(image, valid_bits, value_bits, offsets, &1)
        )

      cond do
        Enum.any?(statuses, &(&1 == false)) -> false
        Enum.any?(statuses, &(&1 == :unknown)) -> :maybe
        true -> :match
      end
    end)
  end

  defp first_match(rows, row_statuses) do
    Enum.find_value(Enum.zip(rows, row_statuses), fn
      {row, :match} -> row
      _other -> nil
    end)
  end

  # --- result words ----------------------------------------------------------

  @doc "The two result words: status::2 in the low bits of value::30, then tick::32."
  @spec encode_result(0 | 1 | 2, non_neg_integer(), non_neg_integer()) :: [non_neg_integer()]
  def encode_result(status, value, tick)
      when status in [0, 1, 2] and is_integer(value) and value >= 0 and value <= 0x3FFFFFFF and
             is_integer(tick) and tick >= 0 do
    [(value <<< 2) + status, tick]
  end

  def encode_result(_status, _value, _tick), do: {:error, {:bad_result, :out_of_range}}

  @doc "Undoes `encode_result/3`: `{:ok, status, value, tick}`."
  @spec decode_result([non_neg_integer()]) ::
          {:ok, 0 | 1 | 2, non_neg_integer(), non_neg_integer()} | {:error, term()}
  def decode_result([word1, word2]) when is_integer(word1) and is_integer(word2),
    do: {:ok, word1 &&& 3, word1 >>> 2, word2}

  def decode_result(other), do: {:error, {:bad_result_words, other}}

  # --- image internals -------------------------------------------------------

  defp check_fields(fields) do
    Enum.reduce_while(fields, :ok, fn field, :ok ->
      bad =
        cond do
          base_kind(field.kind) not in [@kind_integer, @kind_boolean, @kind_enum] ->
            {:bad_kind, field.name}

          byte_size(field.name) > @field_max_name ->
            {:name_too_long, field.name}

          field.valid_index >= @packet_validity_bits ->
            {:valid_index_out_of_range, field.name}

          field.width != width_for_kind(field.kind) ->
            {:bad_width, field.name}

          true ->
            nil
        end

      if bad, do: {:halt, {:error, {:bad_image, bad}}}, else: {:cont, :ok}
    end)
  end

  defp check_strings(strings) do
    Enum.reduce_while(strings, :ok, fn string, :ok ->
      if byte_size(string) > @entry_max_string,
        do: {:halt, {:error, {:bad_image, {:string_too_long, string}}}},
        else: {:cont, :ok}
    end)
  end

  defp check_rows(rows, n_fields, n_outcomes) do
    Enum.reduce_while(rows, :ok, fn row, :ok ->
      case row_problem(row, n_fields, n_outcomes) do
        nil -> {:cont, :ok}
        bad -> {:halt, {:error, {:bad_image, bad}}}
      end
    end)
  end

  defp row_problem(row, n_fields, n_outcomes) do
    cond do
      row.outcome >= n_outcomes -> {:outcome_out_of_range, row.outcome}
      length(row.comparators) > @max_row_comparators -> {:too_many_comparators, row.priority}
      true -> comparator_problem(row.comparators, n_fields)
    end
  end

  defp comparator_problem(comparators, n_fields) do
    Enum.find_value(comparators, fn {field_index, op, value} ->
      cond do
        field_index >= n_fields -> {:field_out_of_range, field_index}
        op not in [@op_eq, @op_neq] -> {:bad_op, op}
        not is_integer(value) or value < 0 or value >= 1 <<< 32 -> {:value_out_of_range, value}
        true -> nil
      end
    end)
  end

  defp check_bounds(n_fields, n_rows, n_symbols, n_outcomes, default_outcome) do
    cond do
      n_fields < 1 or n_fields > @packet_validity_bits ->
        {:error, {:bad_image, {:bad_n_fields, n_fields}}}

      n_outcomes < 1 ->
        {:error, {:bad_image, {:bad_n_outcomes, n_outcomes}}}

      default_outcome >= n_outcomes ->
        {:error, {:bad_image, :default_outcome_out_of_range}}

      n_rows > @max_rows ->
        {:error, {:bad_image, {:too_many_rows, n_rows}}}

      n_symbols > @max_symbols ->
        {:error, {:bad_image, {:too_many_symbols, n_symbols}}}

      true ->
        :ok
    end
  end

  defp encode_field(field) do
    prefix =
      <<byte_size(field.name)::8, field.name::binary, field.width::16, field.kind::8,
        field.valid_index::16>>

    <<prefix::binary, 0::size((@entry_bytes - byte_size(prefix)) * 8)>>
  end

  defp encode_entry(string) do
    prefix = <<byte_size(string)::8, string::binary>>
    <<prefix::binary, 0::size((@entry_bytes - byte_size(prefix)) * 8)>>
  end

  defp encode_row(row) do
    comparators =
      Enum.map(row.comparators, fn {field_index, op, value} ->
        # 12 bytes: field::16, op::8, 0::8, value::32, then 32 reserved bits
        <<field_index::16, op::8, 0::8, value::32, 0::32>>
      end)

    IO.iodata_to_binary([
      <<row.priority::16, row.outcome::8, length(row.comparators)::8>>,
      comparators
    ])
  end

  defp decode_fields(binary, n), do: decode_fields(binary, n, 0, [])

  defp decode_fields(binary, 0, _next_index, acc), do: {:ok, Enum.reverse(acc), binary}

  defp decode_fields(<<entry::binary-size(@entry_bytes), rest::binary>>, n, next_index, acc) do
    case decode_field_entry(entry, next_index) do
      {:ok, field} -> decode_fields(rest, n - 1, next_index + 1, [field | acc])
      {:error, _} = error -> error
    end
  end

  defp decode_fields(_rest, _n, _next_index, _acc), do: {:error, {:bad_image, :fields_bad}}

  defp decode_field_entry(
         <<name_len::8, name::binary-size(name_len), width::16, kind::8, valid_index::16,
           _pad::binary>>,
         index
       ) do
    {:ok,
     %{
       index: index,
       name: name,
       width: width,
       kind: kind,
       valid_index: valid_index
     }}
  end

  defp decode_field_entry(_other, _index), do: {:error, {:bad_image, :field_entry_bad}}

  defp decode_entries(binary, 0), do: {:ok, [], binary}
  defp decode_entries(binary, n), do: decode_entries(binary, n, [])

  defp decode_entries(<<entry::binary-size(16), rest::binary>>, n, acc) do
    IO.puts("entries: n=#{n} entry=#{byte_size(entry)} rest=#{byte_size(rest)}")

    case entry do
      <<len::8, string::binary-size(len), _pad::binary>> when len <= @entry_max_string ->
        IO.puts("entries ok len=#{len}")
        decode_entries(rest, n - 1, [string | acc])

      other ->
        IO.inspect(other, label: "entries BAD inner")
        {:error, {:bad_image, :entries_inner_bad}}
    end
  end

  defp decode_entries(_rest, _n, _acc), do: {:error, {:bad_image, :entries_bad}}

  defp decode_rows(binary, n, n_fields, n_outcomes),
    do: decode_rows(binary, n, n_fields, n_outcomes, [])

  defp decode_rows(rest, 0, _n_fields, _n_outcomes, acc), do: {:ok, Enum.reverse(acc), rest}

  defp decode_rows(
         <<priority::16, outcome::8, n::8, comparators::binary-size(n * 12), rest::binary>>,
         n_rows,
         n_fields,
         n_outcomes,
         acc
       )
       when outcome < n_outcomes do
    case decode_comparators(comparators, n, n_fields, []) do
      {:ok, comps} ->
        decode_rows(rest, n_rows - 1, n_fields, n_outcomes, [
          %{priority: priority, outcome: outcome, comparators: comps} | acc
        ])

      {:error, _} = error ->
        error
    end
  end

  defp decode_rows(_rest, _n_rows, _n_fields, _n_outcomes, _acc),
    do: {:error, {:bad_image, :rows_bad}}

  defp decode_comparators(_binary, 0, _n_fields, acc), do: {:ok, Enum.reverse(acc)}

  defp decode_comparators(
         <<field_index::16, op::8, 0::8, value::32, 0::32, rest::binary>>,
         n,
         n_fields,
         acc
       )
       when field_index < n_fields and op in [@op_eq, @op_neq] do
    decode_comparators(rest, n - 1, n_fields, [{field_index, op, value} | acc])
  end

  defp decode_comparators(_rest, _n, _n_fields, _acc), do: {:error, {:bad_image, :comparators_bad}}

  defp check_trailing(<<>>), do: :ok
  defp check_trailing(_rest), do: {:error, {:bad_image, :trailing_bytes}}

  # --- packet internals ------------------------------------------------------

  defp packet_fits_validity_word(image) do
    if length(image.fields) > @packet_validity_bits,
      do: {:error, :fields_over_one_validity_word},
      else: :ok
  end

  defp check_payload_keys(image, payload) do
    known = MapSet.new(Enum.map(image.fields, & &1.name))

    Enum.reduce_while(payload, :ok, fn {key, _value}, :ok ->
      if MapSet.member?(known, key_name(key)),
        do: {:cont, :ok},
        else: {:halt, {:error, {:unknown_field, key}}}
    end)
  end

  defp normalize_payload(payload),
    do: Map.new(payload, fn {key, value} -> {key_name(key), value} end)

  defp key_name(key) when is_atom(key) and not is_boolean(key), do: Atom.to_string(key)
  defp key_name(key) when is_binary(key), do: key

  defp bit_offsets(image) do
    {offsets, _total} =
      image.fields
      |> Enum.sort_by(& &1.index)
      |> Enum.map_reduce(0, fn field, acc -> {{field.index, acc}, acc + field.width} end)

    Map.new(offsets)
  end

  defp total_bits(image), do: image.fields |> Enum.map(& &1.width) |> Enum.sum()

  defp field_bits(image, field, value) do
    case base_kind(field.kind) do
      @kind_integer -> integer_bits(field, value)
      @kind_boolean -> boolean_bits(field, value)
      @kind_enum -> enum_bits(image, field, value)
    end
  end

  defp integer_bits(field, value) do
    cond do
      not is_integer(value) or is_boolean(value) ->
        {:error, {:bad_value_type, field.name, value}}

      value < -(1 <<< 31) or value > (1 <<< 31) - 1 ->
        {:error, {:value_out_of_range, field.name, value}}

      true ->
        {:ok, value &&& 0xFFFFFFFF}
    end
  end

  defp boolean_bits(field, value) do
    if is_boolean(value) do
      {:ok, if(value, do: 1, else: 0)}
    else
      {:error, {:bad_value_type, field.name, value}}
    end
  end

  defp enum_bits(image, field, value) do
    case enum_name(value) do
      nil -> {:error, {:bad_value_type, field.name, value}}
      name -> symbol_id(image, field, name)
    end
  end

  defp symbol_id(image, field, name) do
    case Enum.find_index(image.symbols, &(&1 == name)) do
      nil -> {:error, {:unknown_symbol, name, field.name}}
      id -> {:ok, id &&& 0xFFFF}
    end
  end

  defp enum_name(value) when is_binary(value), do: value
  defp enum_name(value) when is_atom(value) and not is_boolean(value), do: Atom.to_string(value)
  defp enum_name(_other), do: nil

  defp comparator_status(image, valid_bits, value_bits, offsets, {field_index, op, v}) do
    field = Enum.fetch!(image.fields, field_index)
    valid = (valid_bits >>> field.valid_index &&& 1) == 1

    cond do
      valid ->
        w = value_bits >>> Map.fetch!(offsets, field.index) &&& (1 <<< field.width) - 1

        if op == @op_eq, do: w == v, else: w != v

      missing_unknown?(field.kind) ->
        :unknown

      base_kind(field.kind) == @kind_boolean and v == 0 ->
        op == @op_eq

      true ->
        op != @op_eq
    end
  end

  defp sorted_rows(image) do
    image.rows
    |> Enum.with_index()
    |> Enum.sort_by(fn {row, i} -> {row.priority, i} end)
    |> Enum.map(&elem(&1, 0))
  end

  defp to_words(value, n),
    do: Enum.map(0..(n - 1), fn i -> value >>> (i * 32) &&& 0xFFFFFFFF end)

  defp from_words(words),
    do:
      words
      |> Enum.with_index()
      |> Enum.reduce(0, fn {word, i}, acc -> acc + ((word &&& 0xFFFFFFFF) <<< (i * 32)) end)

  defp base_kind(kind), do: band(kind, 0x7F)
  defp missing_unknown?(kind), do: band(kind, @missing_unknown_flag) != 0

  defp width_for_kind(kind) do
    case base_kind(kind) do
      @kind_integer -> 32
      @kind_boolean -> 1
      @kind_enum -> 16
    end
  end
end
