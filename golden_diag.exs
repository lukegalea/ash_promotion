"test/support/fpga/wire_golden.jsonl"
|> File.read!()
|> String.split("\n", trim: true)
|> Enum.each(fn line ->
  json = Jason.decode!(line)
  bytes = Base.decode64!(json["image_b64"])

  case AshPromotion.Fpga.Wire.decode_image(bytes) do
    {:ok, parsed} ->
      words = AshPromotion.Fpga.Wire.encode_packet(parsed, json["packet"])

      if words != {:ok, json["words"]} do
        IO.puts("WORDS FAIL #{json["name"]}: got #{inspect(words)}")
      end

      result = AshPromotion.Fpga.Wire.eval_image(parsed, elem(words, 1))

      if result != {:ok, json["status"], json["value"]} do
        IO.puts("EVAL FAIL #{json["name"]}: got #{inspect(result)} want #{json["status"]}/#{json["value"]}")
      end

    {:error, reason} ->
      IO.puts("DECODE FAIL #{json["name"]}: #{inspect(reason)}")
  end
end)

IO.puts("DIAG DONE")
