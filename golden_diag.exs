alias AshPromotion.Fpga.Wire

image = %Wire{
  fields: [%{index: 0, name: "flag", width: 1, kind: 1, valid_index: 0}],
  symbols: [],
  outcomes: ["routine", "review"],
  rows: [%{priority: 0, outcome: 1, comparators: [{0, 0, 1}]}],
  default_outcome: 0
}

{:ok, bytes} = Wire.encode_image(image)
IO.puts("size=#{byte_size(bytes)}")
IO.puts(Base.encode16(bytes, case: :lower))
{:error, {:bad_image, :malformed}} = Wire.decode_image(bytes)

# step through manually
<<magic::binary-size(4), ver::8, nf::8, nr::16, ns::16, no::8, defo::8, z::16, rest::binary>> = bytes
IO.puts("magic=#{magic} ver=#{ver} nf=#{nf} nr=#{nr} ns=#{ns} no=#{no} def=#{defo} z=#{z} rest=#{byte_size(rest)}")
