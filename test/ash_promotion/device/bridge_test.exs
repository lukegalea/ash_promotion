defmodule AshPromotion.DeviceBridgeTest do
  @moduledoc """
  The board bridge backend over its scripted daemon (loopback only): the
  Device behaviour the W6b board half serves — the hello that pins one
  daemon boot's generation, base64 load, eval round trips over the same
  `AshPromotion.Fpga.Wire` bytes the board runs (the golden corpus), activate
  epoch/generation with the empty-bank refusal, release at zero in flight
  (a parked window refused locally, a daemon refusal mapped to the same
  atom), connection loss `{:error, :bridge_down}` with a fresh generation
  once the daemon answers again, protocol corruption kept distinct, and the
  configured-device seam.
  """

  use ExUnit.Case, async: false

  alias AshPromotion.Device
  alias AshPromotion.Device.Bridge
  alias Promotion.Test.ScriptedBridge

  setup do
    {:ok, daemon} = ScriptedBridge.start_link()
    {:ok, handle} = Bridge.init(url: "127.0.0.1:#{ScriptedBridge.port(daemon)}")

    %{daemon: daemon, handle: handle}
  end

  test "capabilities name the double bank, the engine's row bound and the fabric clock" do
    assert %{live_shadow?: true, banks: 2, max_rows: 256, tick_hz: 50_000_000} =
             Bridge.capabilities()
  end

  test "init greets the daemon; a fresh boot answers a new generation", ctx do
    {:ok, daemon2} = ScriptedBridge.start_link()
    {:ok, handle2} = Bridge.init(url: "127.0.0.1:#{ScriptedBridge.port(daemon2)}")

    %{generation: gen1} = Bridge.status(ctx.handle)
    %{generation: gen2} = Bridge.status(handle2)

    assert is_binary(gen1) and String.starts_with?(gen1, "scripted-")
    assert gen1 != gen2, "each daemon boot carries its own generation"
  end

  test "loads and evaluates the golden corpus; two banks answer independently", ctx do
    [v0, v1 | _] = vectors()

    assert {:ok, _} = Bridge.load(ctx.handle, 0, image(v0))
    assert {:ok, _} = Bridge.load(ctx.handle, 1, image(v1))

    s0 = v0["status"]
    val0 = v0["value"]
    s1 = v1["status"]
    val1 = v1["value"]

    assert {:ok, ^s0, ^val0, 1} = Bridge.evaluate(ctx.handle, 0, v0["words"])
    assert {:ok, ^s1, ^val1, 2} = Bridge.evaluate(ctx.handle, 1, v1["words"])
  end

  test "evaluating an unloaded bank answers the refused status and counts a drop", ctx do
    assert {:ok, 2, 0, 1} = Bridge.evaluate(ctx.handle, 1, [1, 1])
    assert %{dropped: 1} = Bridge.status(ctx.handle)
  end

  test "activate advances the epoch and names the generation; an empty bank refuses", ctx do
    assert {:error, :bank_not_loaded} = Bridge.activate(ctx.handle, 0)

    [v | _] = vectors()
    {:ok, _} = Bridge.load(ctx.handle, 0, image(v))

    assert {:ok, 1, gen} = Bridge.activate(ctx.handle, 0)
    assert String.starts_with?(gen, "scripted-")
    assert {:ok, 2, ^gen} = Bridge.activate(ctx.handle, 0)
    assert %{epoch: 2} = Bridge.status(ctx.handle)
  end

  test "release clears the bank; a released bank refuses evaluations again", ctx do
    [v | _] = vectors()
    {:ok, _} = Bridge.load(ctx.handle, 0, image(v))
    assert :ok = Bridge.release(ctx.handle, 0)

    assert {:ok, 2, 0, 1} = Bridge.evaluate(ctx.handle, 0, v["words"])
    assert %{dropped: 1} = Bridge.status(ctx.handle)
  end

  test "a parked evaluation holds in_flight, refusing release and load on that bank", ctx do
    [v | _] = vectors()

    Bridge.park(ctx.handle, 0, fn ->
      assert %{in_flight: %{0 => 1, 1 => 0}} = Bridge.status(ctx.handle)
      assert {:error, :in_flight} = Bridge.release(ctx.handle, 0)
      assert {:error, :in_flight} = Bridge.load(ctx.handle, 0, image(v))
    end)

    assert %{in_flight: %{0 => 0, 1 => 0}} = Bridge.status(ctx.handle)
    assert :ok = Bridge.release(ctx.handle, 0)
  end

  test "the daemon's own release refusal maps to {:error, :in_flight}", ctx do
    GenServer.stop(ctx.daemon)

    {:ok, daemon} = ScriptedBridge.start_link(refuse: %{"release" => "in_flight"})
    {:ok, handle} = Bridge.init(url: "127.0.0.1:#{ScriptedBridge.port(daemon)}")

    assert {:error, :in_flight} = Bridge.release(handle, 0)
  end

  test "connection loss answers {:error, :bridge_down}; a rebooted daemon answers under a new generation",
       ctx do
    port = ScriptedBridge.port(ctx.daemon)
    %{generation: gen_before} = Bridge.status(ctx.handle)

    GenServer.stop(ctx.daemon)
    assert {:error, :bridge_down} = Bridge.evaluate(ctx.handle, 0, [1, 1])

    # the daemon comes back on the same port: the backend reconnects and
    # re-greets, and the reboot is a new generation — the drift signal
    {:ok, _rebooted} = ScriptedBridge.start_on(port)
    assert %{generation: gen_after} = Bridge.status(ctx.handle)
    assert gen_before != gen_after
    assert {:ok, 2, 0, 1} = Bridge.evaluate(ctx.handle, 0, [1, 1])
  end

  test "a garbage line is a protocol error, not a crash", ctx do
    GenServer.stop(ctx.daemon)
    {:ok, daemon} = ScriptedBridge.start_link(garbage_on: ["status"])
    {:ok, handle} = Bridge.init(url: "127.0.0.1:#{ScriptedBridge.port(daemon)}")
    assert {:error, {:bridge_protocol, _reason}} = Bridge.status(handle)

    # the backend survives: the next call reconnects cleanly (a fresh
    # connection is a fresh boot — epoch 0, the bank empty), and the
    # garbaged command answers protocol-corrupt again
    assert {:ok, 2, 0, 1} = Bridge.evaluate(handle, 0, [1, 1])
    assert {:error, {:bridge_protocol, _reason}} = Bridge.status(handle)
  end

  test "bad banks are refused everywhere, locally", ctx do
    assert {:error, :bad_bank} = Bridge.load(ctx.handle, 2, <<>>)
    assert {:error, :bad_bank} = Bridge.evaluate(ctx.handle, 3, [1])
    assert {:error, :bad_bank} = Bridge.activate(ctx.handle, -1)
    assert {:error, :bad_bank} = Bridge.release(ctx.handle, 9)
  end

  test "the configured device can be the Bridge", ctx do
    original = Application.get_env(:ash_promotion, :device)

    Application.put_env(:ash_promotion, :device, {
      Bridge,
      url: "127.0.0.1:#{ScriptedBridge.port(ctx.daemon)}"
    })

    on_exit(fn ->
      case original do
        nil -> Application.delete_env(:ash_promotion, :device)
        other -> Application.put_env(:ash_promotion, :device, other)
      end

      Device.close()
    end)

    Device.close()
    assert {:ok, _handle} = Device.open()
    assert Device.capabilities() == Bridge.capabilities()

    [v | _] = vectors()
    status = v["status"]
    value = v["value"]

    assert {:ok, _} = Device.load(0, image(v))
    assert {:ok, ^status, ^value, _tick} = Device.evaluate(0, v["words"])
    assert {:ok, 1, _gen} = Device.activate(0)
    assert %{epoch: 1} = Device.status()
    assert :ok = Device.release(0)
  end

  # --- helpers ---------------------------------------------------------------

  defp vectors do
    path = Path.expand("../../support/fpga/wire_golden.jsonl", __DIR__)

    path
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  defp image(vector), do: Base.decode64!(vector["image_b64"])
end
