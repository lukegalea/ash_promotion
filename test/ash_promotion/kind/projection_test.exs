defmodule AshPromotion.KindProjectionTest do
  @moduledoc """
  The projection decoder: prepare loads the host-supplied convention's
  projector and mirrors `Promotion.build_shadow!/1`'s precondition, evaluate
  answers the family's serving state (`%{"serving" => version, "status" =>
  status}`) or `:unknown`, agree? is the same serving version, and activate
  drives `Promotion.promote/3` / `rollback/2` through unchanged.

  The package carries NO mix dependency on `ash_events_projections` (upstream
  the convention is split between the hex release and the projection fork, so
  one app cannot carry both): the dep is host-supplied and every dispatch is
  load-guarded. The tests inside `Code.ensure_loaded?` therefore compile to
  zero cases in this package's CI BY DESIGN — they run where the convention is
  loaded (W3's workbench host) and stop at prepare's pure validation; the full
  delegation proof (real projectors through build_shadow!/promote/rollback
  over the convention's Registry) is W3's workbench proof, not this package's.
  The guard-contract tests outside the guard run everywhere and pin what the
  adapter answers without the dep.
  """

  use Promotion.Test.DataCase, async: false

  alias AshPromotion.Kind
  alias AshPromotion.Kind.Projection

  describe "the guard contract (runs everywhere)" do
    test ":projection maps to the Projection decoder" do
      assert {:ok, Projection} = Kind.for(:projection)
    end

    test "the decoder resolves for a projection candidate without the dep" do
      assert {:ok, Projection} =
               Kind.decoder(%{decoder: nil, kind: :projection, decoder_opts: %{}})
    end

    test "a locator without a projector is refused before anything loads" do
      candidate = projection_candidate(locator: %{"family" => "usage"})

      assert {:error, {:artifact_missing_locator, "projector"}} =
               Projection.prepare(candidate, %{})
    end
  end

  describe "callbacks without the convention (runs where the dep is absent)" do
    unless Code.ensure_loaded?(AshEvents.Projections.Promotion) do
      test "prepare refuses :ash_events_projections_not_loaded" do
        assert {:error, :ash_events_projections_not_loaded} =
                 Projection.prepare(projection_candidate(), %{})
      end

      test "evaluate refuses the same guard, never a guess" do
        prepared = %{projector: :missing, name: "usage_v2", family: "usage", hash: "abc"}

        assert {:error, :ash_events_projections_not_loaded} =
                 Projection.evaluate(prepared, packet(), %{})
      end

      test "activate refuses the same guard" do
        prepared = %{projector: :missing, name: "usage_v2", family: "usage", hash: "abc"}

        assert {:error, :ash_events_projections_not_loaded} = Projection.activate(prepared, %{})
      end
    end
  end

  describe "the pure callbacks (no dep involved)" do
    test "kind, live_shadow?, references and release" do
      assert Projection.kind() == :projection
      refute Projection.live_shadow?()
      assert Projection.references(%{}, %{}) == 0
      assert Projection.release(%{}, %{}) == :ok
    end

    test "agree? is the same serving version" do
      active = %{"serving" => 2, "status" => :active}

      assert Projection.agree?(active, %{"serving" => 2, "status" => :retired}, %{})
      refute Projection.agree?(active, %{"serving" => 3, "status" => :active}, %{})
    end

    test "agree? never agrees on a non-answer" do
      refute Projection.agree?(nil, nil, %{})
      refute Projection.agree?(%{"serving" => 2}, "2", %{})
      refute Projection.agree?("2", "2", %{})
    end
  end

  if Code.ensure_loaded?(AshEvents.Projections.Promotion) do
    defmodule StubProjector do
      def __projector_name__, do: "stub_usage_v2"
    end

    defmodule NotAProjector do
    end

    @stub "AshPromotion.KindProjectionTest.StubProjector"
    @stub_family "stub_usage"

    describe "prepare/2 (host-side shape checks)" do
      test "loads the named projector: module, name, family and beam digest" do
        hash = stub_hash()

        assert {:ok, prepared} =
                 Projection.prepare(
                   projection_candidate(
                     locator: %{"projector" => @stub, "family" => @stub_family},
                     hash: hash
                   ),
                   %{}
                 )

        assert prepared.projector == StubProjector
        assert prepared.name == "stub_usage_v2"
        assert prepared.family == @stub_family
        assert prepared.hash == hash
      end

      test "a locator family that disagrees with the projector's own is refused" do
        candidate =
          projection_candidate(
            locator: %{"projector" => @stub, "family" => "other"},
            hash: stub_hash()
          )

        assert {:error, {:family_mismatch, "other", @stub_family}} =
                 Projection.prepare(candidate, %{})
      end

      test "a locator family is derived from the projector name when omitted" do
        candidate = projection_candidate(locator: %{"projector" => @stub}, hash: stub_hash())

        assert {:ok, prepared} = Projection.prepare(candidate, %{})
        assert prepared.family == @stub_family
      end

      test "a projector whose beam differs from the artifact's hash is refused, never loaded" do
        candidate =
          projection_candidate(
            locator: %{"projector" => @stub, "family" => @stub_family},
            hash: "stale-hash"
          )

        assert {:error, {:prepared_hash_mismatch, "stale-hash", actual}} =
                 Projection.prepare(candidate, %{})

        assert stub_hash() != "stale-hash"
        assert is_binary(actual)
      end

      test "a locator naming nothing is refused" do
        candidate =
          projection_candidate(
            locator: %{"projector" => "AshPromotion.KindProjectionTest.Missing"},
            hash: "x"
          )

        assert {:error, {:projector_not_loaded, "AshPromotion.KindProjectionTest.Missing"}} =
                 Projection.prepare(candidate, %{})
      end

      test "a loaded module that is not a projector is refused" do
        candidate =
          projection_candidate(
            locator: %{"projector" => "AshPromotion.KindProjectionTest.NotAProjector"},
            hash: "x"
          )

        assert {:error, {:not_a_projector, NotAProjector}} = Projection.prepare(candidate, %{})
      end

      test "prepared_digest is the beam digest prepare verified" do
        candidate =
          projection_candidate(
            locator: %{"projector" => @stub, "family" => @stub_family},
            hash: stub_hash()
          )

        assert {:ok, prepared} = Projection.prepare(candidate, %{})
        assert Projection.prepared_digest(prepared, %{candidate: candidate}) == stub_hash()
      end
    end

    defp stub_hash do
      {StubProjector, binary, _path} = :code.get_object_code(StubProjector)
      Base.encode16(:crypto.hash(:md5, binary), case: :lower)
    end
  end

  defp projection_candidate(opts \\ []) do
    %{
      artifact: %{
        "type" => "projection",
        "key" => "usage",
        "version" => 2,
        "content_hash" => opts[:hash] || "beams-md5-hex",
        "locator" => opts[:locator] || %{"projector" => "MyApp.Projectors.UsageV2"}
      },
      decoder_opts: %{},
      status: opts[:status] || :draft
    }
  end

  defp packet do
    %AshPromotion.Packet{
      request_id: Ash.UUID.generate(),
      slot_key: "projection.usage",
      epoch: 1,
      candidate_id: Ash.UUID.generate(),
      artifact_digest: "digest",
      needs: [],
      payload: %{}
    }
  end
end
