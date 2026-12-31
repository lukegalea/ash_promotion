alias AshPromotion.Fpga.Wire

image = %Wire{
  fields: [%{index: 0, name: "flag", width: 1, kind: 1, valid_index: 0}],
  symbols: [],
  outcomes: ["routine", "review"],
  rows: [%{priority: 0, outcome: 1, comparators: [{0, 0, 1}]}],
  default_outcome: 0
}

{:ok, bytes} = Wire.encode_image(image)
<<_magic::binary-size(4), _v::8, nf::8, nr::16, ns::16, no::8, _d::8, _z::16, rest::binary>> = bytes

{:ok, fields, r1} =
  decode_fields(rest, nf, 0, [])

IO.inspect(fields, label: "fields")
{:ok, syms, r2} = decode_entries(r1, ns, [])
{:ok, outs, r3} = decode_entries(r2, no, [])
IO.inspect(outs, label: "outcomes")
IO.inspect(byte_size(r3), label: "rows bytes")

case decode_rows(r3, nr, nf, no, []) do
  {:ok, rows, trailing} -> IO.inspect(rows, label: "rows"); IO.inspect(byte_size(trailing), label: "trailing")
  other -> IO.inspect(other, label: "rows FAILED")
end

defp decode_fields(binary, n, next_index, acc)
defp decode_fields(binary, 0, _next_index, acc), do: {:ok, Enum.reverse(acc), binary}

defp decode_fields(<<entry::binary-size(16), rest::binary>>, n, next_index, acc) do
  <<name_len::8, name::binary-size(name_len), width::16, kind::8, valid_index::16, _pad::binary>> = entry
  decode_fields(rest, n - 1, next_index + 1, [%{index: next_index, name: name, width: width, kind: kind, valid_index: valid_index} | acc])
end

defp decode_entries(binary, 0, acc), do: {:ok, Enum.reverse(acc), binary}

defp decode_entries(<<entry::binary-size(16), rest::binary>>, n, acc) do
  <<len::8, string::binary-size(len), _pad::binary>> = entry
  decode_entries(rest, n - 1, [string | acc])
end

defp decode_rows(binary, 0, _nf, _no, acc), do: {:ok, Enum.reverse(acc), binary}

defp decode_rows(<<priority::16, outcome::8, n::8, comparators::binary-size(n * 12), rest::binary>>, n_rows, nf, no, acc) do
  IO.puts("row: prio=#{priority} out=#{outcome} n=#{n} comps=#{byte_size(comparators)} rest=#{byte_size(rest)}")
  decode_rows(rest, n_rows - 1, nf, no, [%{priority: priority, outcome: outcome} | acc])
end
