files = [
  "lib/ash_promotion/device.ex",
  "lib/ash_promotion/device/sim.ex",
  "lib/ash_promotion/fpga/wire.ex",
  "lib/ash_promotion/fpga/image.ex",
  "lib/ash_promotion/kind/fpga.ex",
  "lib/ash_promotion/kind/outcome.ex",
  "lib/ash_promotion/kind.ex",
  "lib/ash_promotion/info.ex",
  "lib/ash_promotion/kind/rule.ex",
  "lib/mix/tasks/ash_promotion.wire_golden.ex",
  "test/ash_promotion/fpga/wire_test.exs",
  "test/ash_promotion/fpga/image_property_test.exs",
  "test/ash_promotion/device_sim_test.exs",
  "test/ash_promotion/kind/fpga_test.exs"
]

bad =
  Enum.filter(files, fn f ->
    case Code.string_to_quoted(File.read!(f)) do
      {:ok, _forms} ->
        IO.puts("PARSE OK: #{f}")
        false

      {:error, {line, column, msg, _}} ->
        IO.puts("PARSE FAIL #{f}:#{line}:#{column} #{msg}")
        true
    end
  end)

if bad == [], do: IO.puts("ALL PARSE"), else: exit({:shutdown, 1})
