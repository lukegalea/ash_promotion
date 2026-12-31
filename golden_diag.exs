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
