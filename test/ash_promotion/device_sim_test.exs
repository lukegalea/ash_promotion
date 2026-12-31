defmodule AshPromotion.DeviceSimTest do
  @moduledoc """
  The simulated device: two banks over the wire encoder, epoch and
  generation on activate, the refused status on an unloaded bank (counted
  as dropped), release refused while an evaluation is parked in flight and
  :ok at zero — the behaviour contract the RTL testbench (W6a) and the
  bridge (W6b) must match register for register.
  """

  use ExUnit.Case, async: false

  alias AshPromotion.Device
  alias AshPromotion.Device.Sim
  alias AshPromotion.Fpga.Image
  alias AshRules.Ir.Bundle
  alias AshRules.Ir.Fact
  alias AshRules.Ir.OutcomeDeclaration
  alias AshRules.Ir.Predicate
  alias AshRules.Ir.Rule

  if Code.ensure_loaded?(AshRules.Ir) do
    setup do
      {:ok, handle} = Device.open()
      %{handle: handle}
    end

    test "capabilities name the double bank, the row bound and no tick source" do
      assert %{live_shadow?: true, banks: 2, max_rows: 65_535, tick_hz: nil} =
               Sim.capabilities()

      assert Device.capabilities() == Sim.capabilities()
    end

    test "generation names one boot and a fresh boot changes it" do
      %{generation: g1} = Device.status()
      assert String.starts_with?(g1, "sim-")

      {:ok, _handle} = Device.open()
      %{generation: g2} = Device.status()
      assert g1 != g2

      # the kept handle is the new boot
      assert {:ok, {_module, handle}} = Device.device()
      assert %{generation: ^g2} = Sim.status(handle)
    end

    test "loads and evaluates two banks independently" do
      assert {:ok, _} = Device.load(0, boolean_image(1))
      assert {:ok, _} = Device.load(1, boolean_image(0))

      words0 = packet_words()
      words1 = packet_words()

      assert {:ok, 0, 1, 1} = Device.evaluate(0, words0)
      assert {:ok, 0, 0, 2} = Device.evaluate(1, words1)

      # the same packet means different things per bank
      assert {:ok, 0, 1, 3} = Device.evaluate(0, words0)
    end

    test "evaluating an unloaded bank refuses with status 2 and counts a drop" do
      words = packet_words()

      assert {:ok, 2, 0, 1} = Device.evaluate(0, words)
      assert %{dropped: 1} = Device.status()
    end

    test "malformed packet words are an error, not a drop" do
      assert {:ok, _} = Device.load(0, boolean_image(1))

      assert {:error, {:bad_packet_words, 2, 3}} = Device.evaluate(0, [1, 2, 3])
      assert %{dropped: 0} = Device.status()
    end

    test "activate advances the epoch and names the generation; an empty bank refuses" do
      assert {:error, :bank_not_loaded} = Device.activate(0)

      assert {:ok, _} = Device.load(1, boolean_image(1))
      assert {:ok, 1, generation} = Device.activate(1)
      assert generation == Device.status().generation
      assert {:ok, 2, ^generation} = Device.activate(1)
      assert %{epoch: 2} = Device.status()
    end

    test "release clears the bank; a released bank refuses evaluations again" do
      assert {:ok, _} = Device.load(0, boolean_image(1))
      assert {:ok, 0, 1, 1} = Device.evaluate(0, packet_words())

      assert :ok = Device.release(0)
      assert {:ok, 2, 0, 2} = Device.evaluate(0, packet_words())
    end

    test "a parked evaluation holds in_flight, refusing release and load on that bank" do
      image = boolean_image(1)
      assert {:ok, _} = Device.load(0, image)
      {:ok, {_module, sim}} = Device.device()

      in_flight_during =
        Sim.park(sim, 0, fn ->
          %{in_flight: in_flight} = Device.status()
          assert in_flight == %{0 => 1, 1 => 0}
          assert {:error, :in_flight} = Device.release(0)
          assert {:error, :in_flight} = Device.load(0, image)

          # observable from another process, the way a real completion window is
          Task.async(fn -> Device.status() end) |> Task.await() |> Map.fetch!(:in_flight)
        end)

      assert in_flight_during == %{0 => 1, 1 => 0}
      assert %{in_flight: %{0 => 0, 1 => 0}} = Device.status()
      assert :ok = Device.release(0)
    end

    test "bad banks are refused everywhere" do
      assert {:error, :bad_bank} = Device.evaluate(5, [0, 0])
      assert {:error, :bad_bank} = Device.activate(5)
      assert {:error, :bad_bank} = Device.release(5)
    end

    # One boolean fact; the rule fires (noncompliant → `code`) when flag is
    # true, is compliant otherwise; not_applicable is never the default here.
    defp boolean_image(code) do
      facts = [Fact.new("flag", :boolean)]

      rule =
        Rule.new(
          id: "r0",
          name: "flag rule",
          revision: "1",
          severity: :medium,
          applicability: [],
          failure_conditions: [
            %Predicate{op: :has, subject: "subject", name: "flag", value: true}
          ],
          outcome: OutcomeDeclaration.new(:noncompliant, "gap"),
          controls: [],
          evidence: []
        )

      bundle = Bundle.new([rule], facts, combining: :first_applicable)

      {:ok, image} =
        Image.lower(bundle,
          outcome_codes: %{
            "noncompliant" => code,
            "compliant" => rem(code + 1, 2),
            "not_applicable" => rem(code + 1, 2)
          }
        )

      image
    end

    defp packet_words do
      # both banks' images are one boolean field, so the words share a shape
      {:ok, parsed} = AshPromotion.Fpga.Wire.decode_image(boolean_image(1))
      {:ok, words} = AshPromotion.Fpga.Wire.encode_packet(parsed, %{"flag" => true})
      words
    end
  end
end
