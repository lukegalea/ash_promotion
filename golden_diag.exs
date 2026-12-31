defmodule Diag do
  def run(bytes) do
    <<_magic::binary-size(4), _v::8, nf::8, nr::16, ns::16, no::8, _d::8, _z::16, rest::binary>> = bytes
    {:ok, fields, r1} = fields(rest, nf, 0, [])
    IO.inspect(fields, label: "fields")
    {:ok, syms, r2} = entries(r1, ns, [])
    {:ok, outs, r3} = entries(r2, no, [])
    IO.inspect(outs, label: "outcomes")
    IO.puts("rows bytes: #{byte_size(r3)}")

    case rows(r3, nr, nf, no, []) do
      {:ok, rows, trailing} ->
        IO.inspect(rows, label: "rows")
        IO.puts("trailing: #{byte_size(trailing)}")

      other ->
        IO.inspect(other, label: "rows FAILED")
    end
  end

  defp fields(binary, 0, _i, acc), do: {:ok, Enum.reverse(acc), binary}

  defp fields(<<entry::binary-size(16), rest::binary>>, n, i, acc) do
    <<nl::8, name::binary-size(nl), w::16, k::8, vi::16, _pad::binary>> = entry
    fields(rest, n - 1, i + 1, [%{index: i, name: name, width: w, kind: k, valid_index: vi} | acc])
  end

  defp entries(binary, 0, acc), do: {:ok, Enum.reverse(acc), binary}

  defp entries(<<entry::binary-size(16), rest::binary>>, n, acc) do
    <<len::8, s::binary-size(len), _pad::binary>> = entry
    entries(rest, n - 1, [s | acc])
  end

  defp rows(binary, 0, _nf, _no, acc), do: {:ok, Enum.reverse(acc), binary}

  defp rows(<<p::16, o::8, n::8, comps::binary-size(n * 12), rest::binary>>, n_rows, nf, no, acc) do
    IO.puts("row: prio=#{p} out=#{o} n=#{n} comps=#{byte_size(comps)} rest=#{byte_size(rest)}")
    rows(rest, n_rows - 1, nf, no, [%{priority: p, outcome: o} | acc])
  end
alias AshPromotion.Fpga.Wire

image = %Wire{
  fields: [%{index: 0, name: "flag", width: 1, kind: 1, valid_index: 0}],
  symbols: [],
  outcomes: ["routine", "review"],
  rows: [%{priority: 0, outcome: 1, comparators: [{0, 0, 1}]}],
  default_outcome: 0
}

{:ok, bytes} = Wire.encode_image(image)
IO.inspect(Wire.decode_image(bytes), label: "real decode")

alias AshPromotion.Fpga.Wire

image = %Wire{
  fields: [%{index: 0, name: "flag", width: 1, kind: 1, valid_index: 0}],
  symbols: [],
  outcomes: ["routine", "review"],
  rows: [%{priority: 0, outcome: 1, comparators: [{0, 0, 1}]}],
  default_outcome: 0
}

{:ok, bytes} = Wire.encode_image(image)
IO.inspect(Wire.decode_image(bytes), label: "real decode")

Diag.run(bytes)
