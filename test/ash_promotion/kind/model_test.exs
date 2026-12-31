defmodule AshPromotion.KindModelTest do
  @moduledoc """
  The model decoder: prepare loads the declared question at its hash and
  demands the pinned profile report the locator's digest; evaluate runs the
  generated `judge_<name>` action with the lane's cache mode (:live current,
  :shadow beside it, :replay for a ShadowRun), and `agree?/3` is
  `AshJudgments.Cache.diff/2`.

  The whole file is conditional on `ash_judgments` being loaded: the package's
  optional dependencies are optional, and a host without them still compiles
  and tests the rest of the suite.
  """
  use Promotion.Test.DataCase, async: false

  require Ash.Query

  alias AshPromotion.Kind.Model
  alias AshPromotion.ShadowRunner
  alias Promotion.Test.Acts
  alias Promotion.Test.Judgments.{DigestSource, FakeLLM, Ledger, Question}

  if Code.ensure_loaded?(AshJudgments) do
    @model_digest "1111111111111111111111111111111111111111111111111111111111111111"
    @candidate_digest "2222222222222222222222222222222222222222222222222222222222222222"
    @other_digest "9999999999999999999999999999999999999999999999999999999999999999"

    @profiles [
      [
        name: :ap_model,
        model: "ap-incumbent",
        base_url: {:system, "AP_JUDGE_BASE_URL"},
        api_key: {:system, "AP_JUDGE_API_KEY"},
        residency: :in_cluster,
        region: :ca,
        pin: :required,
        digest: {:system, "AP_MODEL_DIGEST"},
        digest_source: {DigestSource, []}
      ],
      [
        name: :ap_candidate,
        model: "ap-candidate",
        base_url: {:system, "AP_JUDGE_BASE_URL"},
        api_key: {:system, "AP_JUDGE_API_KEY"},
        residency: :in_cluster,
        region: :ca,
        pin: :required,
        digest: {:system, "AP_CANDIDATE_DIGEST"},
        digest_source: {DigestSource, []}
      ]
    ]

    # The pin-free variant: the profile class prepare must refuse (a floating
    # instrument never feeds admission).
    @unpinned_profiles [
      [
        name: :ap_model,
        model: "ap-incumbent",
        base_url: {:system, "AP_JUDGE_BASE_URL"},
        api_key: {:system, "AP_JUDGE_API_KEY"},
        residency: :in_cluster,
        region: :ca,
        digest_source: {DigestSource, []}
      ]
    ]

    setup do
      Application.put_env(:ash_judgments, :profiles, @profiles)
      Application.put_env(:ash_judgments, :region, :ca)
      Application.put_env(:ash_judgments, :ledger, Ledger)
      System.put_env("AP_JUDGE_BASE_URL", "http://127.0.0.1:9")
      System.put_env("AP_JUDGE_API_KEY", "ap-test")
      System.put_env("AP_MODEL_DIGEST", @model_digest)
      System.put_env("AP_CANDIDATE_DIGEST", @candidate_digest)
      DigestSource.set_digests(%{ap_model: @model_digest, ap_candidate: @candidate_digest})
      Ledger.clear()
      FakeLLM.reset()

      on_exit(fn ->
        Enum.each([:profiles, :region, :ledger], &Application.delete_env(:ash_judgments, &1))

        Enum.each(
          ~w(AP_JUDGE_BASE_URL AP_JUDGE_API_KEY AP_MODEL_DIGEST AP_CANDIDATE_DIGEST),
          &System.delete_env/1
        )
      end)

      :ok
    end

    describe "prepare/2" do
      test "loads the declared question and matches the locator's digest" do
        assert {:ok, prepared} = Model.prepare(candidate(), %{})

        assert prepared.question.name == :route
        assert prepared.profile.name == :ap_model
        assert Model.prepared_digest(prepared, %{}) == question().question_hash
        assert Model.prepared_digest(prepared, %{}) == candidate().artifact["content_hash"]
      end

      test "a locator digest the profile does not report is refused" do
        locator = %{"profile" => "ap_model", "model_digest" => @other_digest}

        assert {:error, {:model_digest_mismatch, @other_digest, @model_digest}} =
                 Model.prepare(candidate(locator: locator), %{})
      end

      test "a profile that cannot report a digest is refused, never guessed" do
        DigestSource.set_digests(%{})

        assert {:error, {:digest_unavailable, :ap_model, :no_reported_digest}} =
                 Model.prepare(candidate(), %{})
      end

      test "a profile without the digest pin is refused (a floating instrument)" do
        Application.put_env(:ash_judgments, :profiles, @unpinned_profiles)

        assert {:error, {:pin_not_required, :ap_model}} = Model.prepare(candidate(), %{})
      end

      test "a question hash that is not the artifact's content_hash is refused" do
        assert {:error, {:question_hash_mismatch, "stale", actual}} =
                 Model.prepare(candidate(hash: "stale"), %{})

        assert actual == question().question_hash
      end

      test "an unknown question key is refused" do
        assert {:error, {:unknown_question, key}} = Model.prepare(candidate(key: "nope"), %{})
        assert key == "nope"
      end

      test "a locator without profile and digest is refused" do
        assert {:error, {:artifact_missing_locator, "profile/model_digest"}} =
                 Model.prepare(candidate(locator: %{}), %{})
      end

      test "decoder opts without the question-bearing resource are refused" do
        bare = candidate() |> Map.put(:decoder_opts, %{})

        assert {:error, {:decoder_opts_missing, "resource"}} = Model.prepare(bare, %{})
      end
    end

    describe "evaluate/3" do
      test "the current lane routes :live to the declared instrument" do
        {:ok, prepared} = Model.prepare(candidate(), %{})
        payload = %{"event_type" => "repeat", "source_version" => 1}

        assert {:ok, %AshAi.Evaluate.Choice{value: "routine"}} =
                 Model.evaluate(prepared, packet(payload), live_ctx())

        assert_received {:judge_call, model_spec, state, _questions}
        assert %{id: "ap-incumbent"} = model_spec
        assert state == payload

        assert [
                 %{
                   mode: :live,
                   shadow_of: nil,
                   value: "routine",
                   profile: "ap_model",
                   model_digest: @model_digest
                 } = record
               ] = Ledger.rows()

        assert is_binary(record.cache_key)
      end

      test "a repeated ask answers from the recorded row and writes no observation" do
        {:ok, prepared} = Model.prepare(candidate(), %{})
        payload = %{"event_type" => "repeat", "source_version" => 1}

        assert {:ok, first} = Model.evaluate(prepared, packet(payload), live_ctx())
        assert to_string(first.value) == "routine"
        assert FakeLLM.calls() == 1

        assert {:ok, second} = Model.evaluate(prepared, packet(payload), live_ctx())

        # A cache hit rebuilds the recorded answer (rebuild_value recovers the
        # atom), so the answers agree on the value, not on the struct.
        assert to_string(second.value) == to_string(first.value)
        assert FakeLLM.calls() == 1
        assert length(Ledger.rows()) == 1
      end

      test "the shadow lane routes :shadow to the candidate profile, with shadow_of" do
        {:ok, incumbent} = Model.prepare(candidate(), %{})
        {:ok, challenger} = Model.prepare(candidate(locator: challenger_locator()), %{})
        payload = %{"event_type" => "repeat", "source_version" => 1}

        assert {:ok, _} = Model.evaluate(incumbent, packet(payload), live_ctx())
        [live_row] = Ledger.rows()

        # The incumbent's wire capture is drained, so what remains names the
        # candidate the shadow lane routed to.
        drain_wire()

        # The shadow caller receives the live answer (the recorded row
        # rebuilds its value as an atom — Cache.rebuild_answer); the
        # candidate's answer lives only in the shadow row.
        assert {:ok, %AshAi.Evaluate.Choice{value: :routine}} =
                 Model.evaluate(challenger, packet(payload), shadow_ctx())

        assert [shadow_row, _live] = Ledger.rows()
        assert shadow_row.mode == :shadow
        assert shadow_row.shadow_of == live_row.id
        assert shadow_row.value == "review"
        assert shadow_row.profile == "ap_candidate"
        assert shadow_row.model_digest == nil
        # The recorder renders the requested spec with the provider's
        # namespace; the candidate model is what it names.
        assert shadow_row.model_spec_requested =~ "ap-candidate"
        assert_received {:judge_call, candidate_spec, _state, _questions}
        assert %{id: "ap-candidate"} = candidate_spec
      end

      test "a shadow evaluation with no live row records shadow_of nil" do
        {:ok, challenger} = Model.prepare(candidate(locator: challenger_locator()), %{})

        # No live row exists: the caller receives the candidate's answer.
        assert {:ok, %AshAi.Evaluate.Choice{value: "review"}} =
                 Model.evaluate(challenger, packet(%{"event_type" => "x"}), shadow_ctx())

        assert [shadow_row] = Ledger.rows()
        assert shadow_row.mode == :shadow
        assert shadow_row.shadow_of == nil
      end

      test "the replay lane answers from the ledger and never calls the model" do
        {:ok, prepared} = Model.prepare(candidate(), %{})

        assert {:error, error} =
                 Model.evaluate(prepared, packet(%{"event_type" => "x"}), replay_ctx())

        assert Exception.message(error) =~ "replay miss"
        assert Ledger.rows() == []
        refute_received {:judge_call, _, _, _}
      end
    end

    describe "agree?/3" do
      test "answers with the same value agree (Cache.diff value_changed false)" do
        assert Model.agree?(answer("routine"), answer("routine"), %{})
      end

      test "answers with different values disagree" do
        refute Model.agree?(answer("routine"), answer("review"), %{})
      end
    end

    describe "through a slot" do
      test "a promoted model candidate serves :live and a shadow candidate records the diff" do
        slot = Acts.open_slot!("model.slot")

        opts = [
          kind: :model,
          decoder: AshPromotion.Kind.Model,
          decoder_opts: %{
            "resource" => "Promotion.Test.Judgments.Question",
            "req_llm" => "Promotion.Test.Judgments.FakeLLM"
          },
          type: "question_version",
          artifact_key: question().question_id,
          hash: question().question_hash,
          needs: [:llm]
        ]

        current =
          Acts.propose!(
            slot,
            Keyword.put(opts, :locator, model_locator("ap_model", @model_digest))
          )

        assert {:ok, current} = Acts.verify(current)
        Proposals.set(current.proposal["id"], :passed, :approved)
        {:ok, slot} = Acts.build_shadow(slot, current)
        {:ok, run} = ShadowRunner.replay(shadow_run_for(current.id))
        assert run.gate == :pass
        {:ok, slot} = Acts.promote(slot, current)

        shadow_candidate =
          Acts.propose!(
            slot,
            Keyword.put(opts, :locator, model_locator("ap_candidate", @candidate_digest))
          )

        assert {:ok, shadow_candidate} = Acts.verify(shadow_candidate)
        Proposals.set(shadow_candidate.proposal["id"], :passed, :approved)
        {:ok, _slot} = Acts.build_shadow(slot, shadow_candidate)

        payload = %{"event_type" => "repeat", "source_version" => 1}
        assert {:ok, result} = AshPromotion.ask("model.slot", payload)

        assert result.status == :answered
        assert %AshAi.Evaluate.Choice{value: "routine"} = result.value
        assert result.epoch == 1
        assert result.candidate_id == current.id
        assert is_nil(result.residual)

        {:ok, [seam_row]} =
          AshPromotion.Info.seam_row()
          |> Ash.Query.filter(slot_id == ^slot.id)
          |> Ash.read(authorize?: false)

        assert seam_row.epoch == 1
        assert seam_row.shadow["candidate_id"] == shadow_candidate.id
        assert seam_row.shadow["result"]["status"] == "answered"
        assert seam_row.shadow["result"]["diff"] == false

        # The cache-mode rows are as documented: one live row under the
        # declared instrument, one shadow row under the candidate, pointing
        # back at the live row; the agree? re-read was a cache hit.
        assert [shadow_row, live_row] = Ledger.rows()
        assert live_row.mode == :live
        assert live_row.profile == "ap_model"
        assert live_row.value == "routine"
        assert shadow_row.mode == :shadow
        assert shadow_row.profile == "ap_candidate"
        assert shadow_row.value == "review"
        assert shadow_row.shadow_of == live_row.id
      end
    end

    defp question do
      AshJudgments.Registry.Info.question(Question, :route)
    end

    defp challenger_locator do
      %{"profile" => "ap_candidate", "model_digest" => @candidate_digest}
    end

    defp model_locator(profile, digest) do
      %{"profile" => profile, "model_digest" => digest}
    end

    defp drain_wire do
      receive do
        {:judge_call, _, _, _} -> drain_wire()
      after
        0 -> :drained
      end
    end

    defp candidate(opts \\ []) do
      locator = opts[:locator] || %{"profile" => "ap_model", "model_digest" => @model_digest}

      %{
        artifact: %{
          "type" => "question_version",
          "key" => opts[:key] || question().question_id,
          "version" => 1,
          "content_hash" => opts[:hash] || question().question_hash,
          "locator" => locator
        },
        decoder_opts: %{
          "resource" => Question,
          "req_llm" => FakeLLM
        }
      }
    end

    defp answer(value) do
      %AshAi.Evaluate.Choice{value: value, probabilities: %{}, confidence: nil}
    end

    defp live_ctx do
      %{decoder_opts: %{"req_llm" => FakeLLM}}
    end

    defp shadow_ctx do
      %{shadow: true, decoder_opts: %{"req_llm" => FakeLLM}}
    end

    defp replay_ctx do
      %{replay: true, decoder_opts: %{"req_llm" => FakeLLM}}
    end

    defp packet(payload) do
      %AshPromotion.Packet{
        request_id: Ash.UUID.generate(),
        slot_key: "model.slot",
        epoch: 1,
        candidate_id: Ash.UUID.generate(),
        artifact_digest: "digest",
        needs: [:llm],
        payload: payload
      }
    end

    defp shadow_run_for(candidate_id) do
      AshPromotion.Info.shadow_run()
      |> Ash.Query.filter(candidate_id: candidate_id)
      |> Ash.read_one!(authorize?: false)
    end
  end
end
