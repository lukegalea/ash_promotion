if Code.ensure_loaded?(AshJudgments) do
  # The scripted judgments stack for the Model decoder's tests, conditional on
  # `ash_judgments` being loaded (the package's optional dependencies are
  # optional — the same guard shape kind_rule_test.exs uses). No network and
  # no Postgres tables: the wire is the judge's documented `req_llm` seam, the
  # digests come from a `digest_source`, and the ledger is the recorder's
  # duck-type surface capturing rows into `:persistent_term`.
  defmodule Promotion.Test.Judgments.Domain do
    @moduledoc "The scripted judgments stack's Ash domain."

    use Ash.Domain, validate_config_inclusion?: false

    resources do
      resource Promotion.Test.Judgments.Ledger
      resource Promotion.Test.Judgments.Question
    end
  end

  defmodule Promotion.Test.Judgments.DigestSource do
    @moduledoc """
    The scripted digest source: reports the digest a test parked under the
    profile's name (`set_digests/1`), so `prepare/2`'s pin check runs against
    a reported digest with no runtime.
    """

    @behaviour AshJudgments.Profile.DigestSource

    @key {__MODULE__, :digests}

    @impl true
    def compute(profile, _opts) do
      name = profile.name

      case :persistent_term.get(@key, %{}) do
        %{^name => digest} -> {:ok, digest}
        _ -> {:error, :no_reported_digest}
      end
    end

    @doc "Parks the digests the runtime reports, per profile name."
    def set_digests(map), do: :persistent_term.put(@key, map)
  end

  defmodule Promotion.Test.Judgments.FakeLLM do
    @moduledoc """
    The req_llm stand-in (the judge's documented scripting seam): captures
    what would go over the wire and answers a canned Choice keyed on the
    resolved model id — the incumbent answers `routine`, the candidate
    `review` — so a test can see which instrument a lane routed to.
    """

    @calls {__MODULE__, :calls}

    def evaluate(model_spec, state, questions, _opts) do
      :persistent_term.put(@calls, :persistent_term.get(@calls, 0) + 1)
      send(self(), {:judge_call, model_spec, state, questions})
      answer = if model_id(model_spec) =~ "candidate", do: "review", else: "routine"

      object =
        Map.new(questions, fn {key, _question} ->
          {key, %{"choice" => answer, "probabilities" => %{answer => 0.9}, "confidence" => 0.9}}
        end)

      {:ok, %{object: object}}
    end

    @doc "Wire calls since the last reset/0."
    def calls, do: :persistent_term.get(@calls, 0)

    @doc "Zeroes the wire-call counter."
    def reset, do: :persistent_term.put(@calls, 0)

    defp model_id(%{id: id}) when is_binary(id), do: id
    defp model_id({_provider, id, _opts}) when is_binary(id), do: id
    defp model_id(id) when is_binary(id), do: id
    defp model_id(_), do: ""
  end

  defmodule Promotion.Test.Judgments.Ledger do
    @moduledoc """
    The scripted host ledger (the recorder's duck-type surface on the Simple
    data layer): `:record` captures every observation into `:persistent_term`
    and `:by_cache_key` returns the newest match, so the rows a test asserts
    on are the rows the recorder actually wrote.
    """
    use Ash.Resource,
      domain: Promotion.Test.Judgments.Domain,
      data_layer: Ash.DataLayer.Simple

    @rows_key {__MODULE__, :rows}

    attributes do
      attribute :id, :uuid, primary_key?: true, allow_nil?: false, public?: true
      attribute :question_id, :string, allow_nil?: false, public?: true
      attribute :question_hash, :string, allow_nil?: false, public?: true
      attribute :question_version, :integer, allow_nil?: false, public?: true
      attribute :family, :string, allow_nil?: false, public?: true
      attribute :subject_type, :string, public?: true
      attribute :subject_id, :string, public?: true
      attribute :state_digest, :string, allow_nil?: false, public?: true
      attribute :state_ref, :map, public?: true
      attribute :answer_kind, :atom, allow_nil?: false, public?: true
      attribute :atom_ids, {:array, :string}, public?: true
      attribute :value, :string, public?: true
      attribute :probabilities, :map, public?: true
      attribute :confidence, :decimal, public?: true
      attribute :model_spec_requested, :string, allow_nil?: false, public?: true
      attribute :model_version, :string, public?: true
      attribute :model_digest, :string, public?: true
      attribute :model_digest_kind, :atom, public?: true
      attribute :runtime_version, :string, public?: true
      attribute :profile, :string, allow_nil?: false, public?: true
      attribute :residency, :atom, public?: true
      attribute :latency_us, :integer, public?: true
      attribute :cache_key, :string, public?: true
      attribute :wire_question_hash, :string, public?: true
      attribute :shadow_of, :uuid, public?: true
      attribute :mode, :atom, public?: true
      attribute :region, :string, public?: true
      attribute :record_hash, :string, public?: true
      attribute :envelope, :map, public?: true
      attribute :correlation_id, :uuid, public?: true
      attribute :valid_until, :utc_datetime_usec, public?: true
      attribute :run_id, :string, public?: true
      attribute :step_id, :string, public?: true
      attribute :tool_call_id, :string, public?: true
      attribute :invocation_id, :string, public?: true
      attribute :release_manifest, :string, public?: true
      attribute :recorded_at, :utc_datetime_usec, public?: true
    end

    actions do
      create :record do
        accept [:*]
        # The fragment's derived fields: region, cache_key and record_hash are
        # pure functions of the inputs and the stack config — the same
        # computation the host fragment runs.
        change {AshJudgments.Ledger.Changes.DeriveRecord, []}
        manual __MODULE__.Capture
      end

      read :by_cache_key do
        get?(true)
        argument :cache_key, :string, allow_nil?: false, public?: true
        filter expr(cache_key == ^arg(:cache_key))
        manual __MODULE__.ByCacheKey
      end

      read :read do
        primary?(true)
      end
    end

    @doc "Every captured observation, newest first."
    def rows, do: :persistent_term.get(@rows_key, [])

    def clear, do: :persistent_term.put(@rows_key, [])

    defmodule Capture do
      @moduledoc false
      alias Promotion.Test.Judgments.Ledger

      use Ash.Resource.ManualCreate

      @impl true
      def create(changeset, _opts, _context) do
        record = struct(Ledger, changeset.attributes)
        record = %{record | recorded_at: DateTime.utc_now()}

        rows = [record | Ledger.rows()]
        :persistent_term.put({Ledger, :rows}, rows)

        {:ok, record}
      end
    end

    defmodule ByCacheKey do
      @moduledoc false
      alias Promotion.Test.Judgments.Ledger

      use Ash.Resource.ManualRead

      @impl true
      def read(query, _data_layer_query, _opts, _context) do
        key = query.arguments[:cache_key]

        rows =
          Ledger.rows()
          |> Enum.filter(&(&1.cache_key == key))
          |> Enum.take(1)

        {:ok, rows}
      end
    end
  end

  defmodule Promotion.Test.Judgments.Projection do
    @moduledoc "The route question's projection: the model sees the payload, nothing else."

    @behaviour AshJudgments.Registry.StateProjection

    @impl true
    def project(input, _context), do: input.arguments.input
  end

  defmodule Promotion.Test.Judgments.Question do
    @moduledoc """
    The scripted question: a Choice over `routine`/`review` whose declared
    instrument is the `ap_model` profile. The judge action it generates is the
    exact surface the Model decoder calls.
    """

    use Ash.Resource,
      domain: Promotion.Test.Judgments.Domain,
      data_layer: Ash.DataLayer.Simple,
      extensions: [AshAi, AshJudgments.Registry]

    judgments do
      question :route do
        type AshAi.Evaluate.Choice
        constraints(of: [:routine, :review])
        instructions("Should this event route to routine handling or review?")

        criteria(%{
          routine: "The event is unambiguous enough for routine handling",
          review: "The event needs a person's review"
        })

        version(1)
        family(:ap_promotion_test)
        profile(:ap_model)
        pii(:minimised)
        state_projection(Promotion.Test.Judgments.Projection)
        state_shape(%{"payload" => "map"})
        ttl(3600)
      end
    end
  end
end
