defmodule AshPromotion.KindBeamTest do
  @moduledoc """
  The Beam decoder against real fixture beams and a real `:peer` node
  (the strategy and its verified facts are documented in
  `Promotion.Test.Peers`; the OTP code-loading semantics the adapter leans
  on were probed on the gate host, OTP 27):

    * `prepare/2` verifies the peer holds the candidate's module at the
      artifact's md5, and refuses a `code_change/3` module — the kind is
      for stateless function seams.
    * `evaluate/3` answers from the peer; `:unknown` passes through (I9)
      and a dead peer is `{:error, :peer_down}`.
    * `activate/2` loads the bytes into the CURRENT node and retains them
      (`AshPromotion.Kind.Beam.Binaries`); with a process parked inside the
      old version, the load guard refuses `{:error, :old_code_held}`.
      `:code.module_status/1` cannot be that guard — it only compares the
      loaded code against an object file on disk — so the detector is
      `:code.soft_purge/1` itself, which removes old code when nothing
      holds it.
    * `references/2` counts old-code holders (`check_process_code/3`,
      `allow_gc: false`): a process parked in the CURRENT version is not
      one — it becomes one the moment a newer version loads over it.
    * `release/2` is soft purge only: `{:error, :in_flight}` while the
      parker lingers, `:ok` once it leaves; `:code.purge/1` is never
      called.

  The end-to-end test runs the whole lifecycle through a slot: propose →
  verify → build_shadow → replay → promote, then `ask/3` routes through the
  promoted module. The slot-level I7 refusal (a second promote while a
  retired candidate is unreleased) is `beam_two_version_test.exs` — this
  file does not duplicate it.
  """

  use Promotion.Test.DataCase, async: false

  require Ash.Query

  alias AshPromotion.Kind.Beam
  alias AshPromotion.Kind.Beam.Binaries
  alias AshPromotion.Packet
  alias AshPromotion.ShadowRunner
  alias Promotion.Test.Acts
  alias Promotion.Test.Peers

  @mod Promotion.Test.BeamFixture.Route
  @stateful Promotion.Test.BeamFixture.RouteStateful

  setup do
    Application.put_env(:ash_promotion, :beam_builder, Peers)
    on_exit(fn -> Application.delete_env(:ash_promotion, :beam_builder) end)
    :ok
  end

  # All fixture versions are compiled up front: compiling a version loads it
  # into this VM, and a compile arriving mid-test would load code under a
  # parked holder - the third instance the OTP code server then purges,
  # killing the holder (I7 exists so a slot never reaches that load). After
  # setup_all, the only version mutations are the tests' explicit activates.
  setup_all do
    Enum.each(~w(v1 v2 stateful_v1), &Peers.md5!/1)
    :ok
  end

  describe "the decoder registry" do
    test "the beam kind resolves to this module and never serves a live shadow" do
      assert Beam.kind() == :beam
      assert {:ok, Beam} = AshPromotion.Kind.for(:beam)
      refute Beam.live_shadow?()
    end
  end

  describe "prepare/2" do
    test "verifies the peer holds the module at the artifact's md5" do
      candidate = beam_candidate("v1")

      assert {:ok, prepared} = Beam.prepare(candidate, %{})
      assert prepared.mod == @mod
      assert prepared.function == :route
      assert prepared.arity == 1
      assert is_atom(prepared.node) and prepared.node != node()
      assert prepared.hash == Peers.md5!("v1")
      assert Beam.prepared_digest(prepared, %{}) == candidate.artifact["content_hash"]
    end

    test "an md5 the peer does not hold is refused, never remembered broken" do
      expected = Peers.md5!("v2")
      candidate = beam_candidate("v1", hash: expected)

      assert {:error, {:prepared_hash_mismatch, ^expected, actual}} =
               Beam.prepare(candidate, %{})

      assert actual == Peers.md5!("v1")
    end

    test "a stateful module (code_change/3) is refused at prepare" do
      candidate = stateful_candidate()

      assert {:error, {:stateful_module, @stateful}} = Beam.prepare(candidate, %{})
    end

    test "a module the peer does not hold is refused" do
      candidate = beam_candidate("v1", module: "Promotion.Test.BeamFixture.Nope")

      assert {:error, {:module_not_loaded, mod}} = Beam.prepare(candidate, %{})
      assert mod == Promotion.Test.BeamFixture.Nope
    end

    test "a locator without module/function/arity is refused" do
      candidate = beam_candidate("v1", locator: %{})

      assert {:error, {:artifact_missing_locator, "module/function/arity"}} =
               Beam.prepare(candidate, %{})
    end

    test "an arity other than 1 is refused" do
      candidate = beam_candidate("v1", arity: 2)

      assert {:error, {:bad_arity, 2}} = Beam.prepare(candidate, %{})
    end

    test "an unconfigured builder refuses every prepare" do
      Application.delete_env(:ash_promotion, :beam_builder)

      assert {:error, :beam_builder_not_configured} = Beam.prepare(beam_candidate("v1"), %{})
    after
      Application.put_env(:ash_promotion, :beam_builder, Peers)
    end
  end

  describe "evaluate/3" do
    test "answers from the peer and passes the module's :unknown through (I9)" do
      prepared = prepared!("v1")

      assert {:ok, :routine} = Beam.evaluate(prepared, packet(%{"amount_cents" => 5_000}), %{})
      assert {:ok, :review} = Beam.evaluate(prepared, packet(%{"amount_cents" => 50_000}), %{})
      assert :unknown = Beam.evaluate(prepared, packet(%{}), %{})
    end

    test "a dead peer is {:error, :peer_down}, never a crash" do
      prepared = prepared!("v1")
      Peers.stop("v1")

      assert {:error, :peer_down} = Beam.evaluate(prepared, packet(%{"amount_cents" => 1}), %{})
    end
  end

  describe "activate/2" do
    test "loads the bytes into the current node and retains them for a peerless rollback" do
      prepared = prepared!("v1")
      assert :ok = Beam.activate(prepared, %{})

      assert :code.which(@mod) == String.to_charlist(prepared.source_path)

      {loaded, path} = Binaries.lookup(@mod, prepared.hash)
      assert Base.encode16(:crypto.hash(:md5, loaded), case: :lower) == prepared.hash
      assert Path.basename(path) == Path.basename(prepared.source_path)

      # The loaded module answers v1: no fast path, the high amount is review.
      assert @mod.route(%{"amount_cents" => 500_000, "lane" => "fast"}) == :review
    end

    test "old code a lingering process holds refuses the cutover until it leaves" do
      prepared1 = prepared!("v1")
      assert :ok = Beam.activate(prepared1, %{})

      holder = park_holder()
      holder_ref = Process.monitor(holder)

      # A parker in the CURRENT version is not an old-code reference.
      assert Beam.references(prepared1, %{}) == 0

      prepared2 = prepared!("v2")
      assert {:error, :old_code_held} = Beam.activate(prepared2, %{})

      # Parked inside v1, the holder became an old-code holder the moment
      # v2 loaded over it — and the release refuses while it lingers.
      assert Beam.references(prepared1, %{}) == 1
      assert {:error, :in_flight} = Beam.release(prepared1, %{})

      send(holder, :go)

      assert_receive {:DOWN, ^holder_ref, :process, ^holder, _}, 5_000

      assert :ok = Beam.release(prepared1, %{})
      assert Beam.references(prepared1, %{}) == 0

      # The retry is clean: the cutover lands, v2 answers with its fast path.
      assert :ok = Beam.activate(prepared2, %{})
      assert @mod.route(%{"amount_cents" => 500_000, "lane" => "fast"}) == :routine
    end

    test "release at zero holders is :ok" do
      prepared = prepared!("v1")
      assert :ok = Beam.activate(prepared, %{})

      assert :ok = Beam.release(prepared, %{})
      assert Beam.references(prepared, %{}) == 0
    end
  end

  describe "agree?/3" do
    test "semantic equality of the answers" do
      assert Beam.agree?(:routine, :routine, %{})
      refute Beam.agree?(:routine, :review, %{})
      refute Beam.agree?(:routine, "routine", %{})
    end
  end

  describe "through a slot" do
    test "propose → verify → shadow → replay → promote → ask routes through the module" do
      slot = Acts.open_slot!(slot_key())
      candidate = beam_candidate_in(slot, "v2")

      Proposals.set(candidate.proposal["id"], :passed, :approved)
      {:ok, _verified} = Acts.verify(candidate)

      seam_row(slot, candidate, 1, %{"amount_cents" => 5_000}, ":routine")
      seam_row(slot, candidate, 2, %{"amount_cents" => 50_000}, ":review")
      seam_row(slot, candidate, 3, %{"amount_cents" => 9_999}, ":routine")

      {:ok, shadowed} = Acts.build_shadow(slot, candidate)

      run = shadow_run_for(candidate.id)
      assert {:ok, run} = ShadowRunner.replay(run)
      assert run.complete == true
      assert run.counts["n"] == 3
      assert run.counts["agree"] == 3
      assert run.counts["diverge"] == 0
      assert run.gate == :pass

      {:ok, promoted} = Acts.promote(shadowed, candidate)
      assert promoted.epoch == 1
      assert promoted.current_candidate_id == candidate.id
      assert candidate_row(candidate.id).status == :active

      # The current VM serves the promoted module (v2 answers its fast path).
      assert @mod.route(%{"amount_cents" => 500_000, "lane" => "fast"}) == :routine

      {bytes, source_path} = Binaries.lookup(@mod, Peers.md5!("v2"))
      assert :code.which(@mod) == String.to_charlist(source_path)
      assert Base.encode16(:crypto.hash(:md5, bytes), case: :lower) == Peers.md5!("v2")

      assert {:ok,
              %AshPromotion.Result{
                status: :answered,
                value: :routine,
                epoch: 1,
                candidate_id: candidate_id
              }} = AshPromotion.ask(slot.key, %{"amount_cents" => 5_000}, record?: false)

      assert candidate_id == candidate.id
    end
  end

  # --- helpers -----------------------------------------------------------------

  defp slot_key, do: "beam.kind.#{System.unique_integer([:positive])}"

  defp beam_candidate(ref, overrides \\ []) do
    beam_candidate_in(Acts.open_slot!(slot_key()), ref, overrides)
  end

  defp beam_candidate_in(slot, ref, overrides \\ []) do
    Acts.propose!(slot,
      kind: :beam,
      type: "module",
      artifact_key: overrides[:module] || "Promotion.Test.BeamFixture.Route",
      hash: overrides[:hash] || Peers.md5!(ref),
      locator:
        overrides[:locator] ||
          %{
            "repo" => "promotion/beam_fixture",
            "ref" => ref,
            "path" => "lib/route.ex",
            "module" => overrides[:module] || "Promotion.Test.BeamFixture.Route",
            "function" => "route",
            "arity" => overrides[:arity] || 1
          },
      decoder: Beam
    )
  end

  defp stateful_candidate do
    beam_candidate("stateful_v1", module: "Promotion.Test.BeamFixture.RouteStateful")
  end

  defp prepared!(ref) do
    candidate = beam_candidate(ref)
    {:ok, prepared} = Beam.prepare(candidate, %{})
    prepared
  end

  defp park_holder do
    pid = spawn(fn -> @mod.park() end)

    wait_until(fn ->
      match?({:current_function, {@mod, :park, 0}}, Process.info(pid, :current_function))
    end)

    pid
  end

  defp wait_until(fun, tries \\ 250)

  defp wait_until(_fun, 0), do: raise("park_holder: the process never parked")

  defp wait_until(fun, tries) do
    if fun.() do
      :ok
    else
      Process.sleep(20)
      wait_until(fun, tries - 1)
    end
  end

  defp packet(payload) do
    %Packet{
      request_id: Ash.UUID.generate(),
      slot_key: "beam.kind.test",
      epoch: 0,
      candidate_id: nil,
      artifact_digest: "test",
      needs: [],
      payload: payload
    }
  end

  defp seam_row(slot, candidate, seq, request, value) do
    Ash.create!(
      SeamRow,
      %{
        slot_id: slot.id,
        epoch: 0,
        seq: seq,
        request_id: Ash.UUID.generate(),
        request: request,
        result: %{"status" => "answered", "value" => value, "residual" => nil},
        candidate_id: candidate.id,
        latency_us: 100
      },
      action: :record,
      authorize?: false
    )
  end

  defp shadow_run_for(candidate_id) do
    ShadowRun |> Ash.Query.filter(candidate_id: candidate_id) |> Ash.read_one!(authorize?: false)
  end

  defp candidate_row(candidate_id) do
    Candidate |> Ash.Query.filter(id: candidate_id) |> Ash.read_one!(authorize?: false)
  end
end
