defmodule AshPromotion.Kind.Model do
  @moduledoc """
  The model decoder (optional dependency `:ash_judgments`).

  The artifact names a declared question and the instrument the candidate was
  proposed under: `%{"type" => "question_version", "key" => question_id,
  "version" => n, "content_hash" => question_hash, "locator" => %{"profile" =>
  name, "model_digest" => digest}}` with `needs: [:llm]`.

  `prepare/2` loads the declared question through the registry
  (`AshJudgments.Registry.Info.questions/1` — the artifact's hash must be the
  declaration's, I3), then demands the profile report its digest: the profile
  must be `pin: :required` (a floating instrument never feeds admission), and
  `AshJudgments.Profile.Digest.fetch/1` (the profile's `digest_source` when it
  names one, else the runtime's model-listing endpoint) must report a digest
  that matches the locator's under the package's prefix rule
  (`AshJudgments.Profile.Digest.digest_match?/2`). A refusal here is never
  remembered broken.

  `evaluate/3` runs the question's generated `judge_<name>` action with
  `packet.payload` as its `input` argument, and the lane picks the cache mode:
  `ctx[:shadow]` truthy is a shadow evaluation — cache mode `:shadow` with the
  locator's profile as the candidate (`candidate_profile`), which records a
  `mode: :shadow` row with `shadow_of`, never banded, never materialised —
  while the current lane is cache mode `:live`, the question's own declared
  instrument. `ctx[:replay]` (the ShadowRun's re-evaluation of recorded
  requests) is cache mode `:replay`: the ledger only, never a call — a re-run
  of inference would be a new observation, not a replay (usage-rules law 2).

  The decoder opts name the question-bearing resource (`"resource"`, module or
  string) and may script the transport (`"req_llm"`, module or string — the
  judge's documented test seam; normally unset, the default capturing wrapper
  owns the wire).

  `agree?/3` is `AshJudgments.Cache.diff/2`: the answers agree when
  `value_changed` is false.
  """

  @behaviour AshPromotion.Kind

  alias AshJudgments.Profile.Digest
  alias AshJudgments.Registry.Info

  @impl true
  def kind, do: :model

  @impl true
  def prepare(candidate, _ctx) do
    artifact = candidate.artifact
    locator = artifact["locator"] || %{}

    cond do
      is_nil(locator["profile"]) or is_nil(locator["model_digest"]) ->
        {:error, {:artifact_missing_locator, "profile/model_digest"}}

      not loaded?(AshJudgments) ->
        {:error, :ash_judgments_not_loaded}

      true ->
        prepare_verified(artifact, locator, candidate)
    end
  end

  defp prepare_verified(artifact, locator, candidate) do
    with {:ok, resource} <- question_resource(candidate),
         {:ok, question} <- declared_question(resource, artifact),
         {:ok, profile} <- fetch_profile(locator["profile"]),
         :ok <- pinned(profile),
         {:ok, reported} <- reported_digest(profile),
         :ok <- digest_matches(locator, reported) do
      {:ok, %{resource: resource, question: question, profile: profile}}
    end
  end

  # The question-bearing resource is host wiring, not artifact data: a host
  # declares its questions on its own resource and names it in the decoder
  # opts (module or string — `decoder_opts` round-trips through storage).
  defp question_resource(candidate) do
    case module((candidate.decoder_opts || %{})["resource"]) do
      nil -> {:error, {:decoder_opts_missing, "resource"}}
      resource -> {:ok, resource}
    end
  end

  defp module(name) when is_atom(name), do: name

  # A dotted module string: `Module.concat` builds the module atom (decoder
  # opts are host-written data, the same trust level as the `decoder`
  # attribute), and the load check refuses a name that names nothing.
  defp module(name) when is_binary(name) do
    module = Module.concat(String.split(name, "."))

    if Code.ensure_loaded?(module), do: module, else: nil
  rescue
    ArgumentError -> nil
  end

  defp module(_), do: nil

  # The artifact names the question by its registry identity
  # (`judgment:v0:<module>#judgments/<name>`); what prepare loads must be the
  # declaration the artifact names, at its hash.
  defp declared_question(resource, artifact) do
    questions = Info.questions(resource)

    case Enum.find(questions, &(&1.question_id == artifact["key"])) do
      nil ->
        {:error, {:unknown_question, artifact["key"]}}

      %{question_hash: hash} = question ->
        if hash == artifact["content_hash"] do
          {:ok, question}
        else
          {:error, {:question_hash_mismatch, artifact["content_hash"], hash}}
        end
    end
  end

  # The registry names profiles with atoms; a locator's profile (artifact
  # data) arrives as a string from storage.
  defp fetch_profile(name) do
    case profile_atom(name) do
      nil ->
        {:error, {:profile_not_found, name}}

      atom ->
        case AshJudgments.Profile.fetch(atom) do
          {:ok, profile} -> {:ok, profile}
          {:error, _} -> {:error, {:profile_not_found, name}}
        end
    end
  end

  defp profile_atom(name) when is_atom(name), do: name

  defp profile_atom(name) when is_binary(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> nil
  end

  # A profile that cannot feed admission never serves a slot (the floating
  # instrument is a silent policy change).
  defp pinned(%{pin: :required}), do: :ok
  defp pinned(profile), do: {:error, {:pin_not_required, profile.name}}

  # The digest the instrument REPORTS: the profile's digest_source when it
  # names one, else the runtime's model-listing endpoint.
  defp reported_digest(profile) do
    case Digest.fetch(profile) do
      {:ok, digest} -> {:ok, digest}
      {:error, exception} -> {:error, {:digest_unavailable, profile.name, exception.reason}}
    end
  end

  # The locator's digest is compared as the runtime reports digests: prefix
  # rules apply, never string equality alone.
  defp digest_matches(locator, reported) do
    if Digest.digest_match?(locator["model_digest"], reported) do
      :ok
    else
      {:error, {:model_digest_mismatch, locator["model_digest"], reported}}
    end
  end

  @impl true
  def evaluate(prepared, packet, ctx) do
    if loaded?(AshJudgments) do
      run_judge(prepared, packet, ctx)
    else
      {:error, :ash_judgments_not_loaded}
    end
  end

  # The judge's execution modes resolve per call from the judge context's
  # `judgments` map; the lane picks the mode. The shadow lane names the
  # candidate profile (`candidate_profile`); the current lane runs the
  # question's own declared instrument, so a question_version that moves the
  # instrument is a new candidate whose content hash differs.
  defp run_judge(prepared, packet, ctx) do
    judgments =
      cond do
        ctx[:shadow] -> %{mode: :shadow, candidate_profile: prepared.profile.name}
        ctx[:replay] -> %{mode: :replay}
        true -> %{mode: :live}
      end

    judgments =
      case module((ctx[:decoder_opts] || %{})["req_llm"]) do
        nil -> judgments
        req_llm -> Map.put(judgments, :req_llm, req_llm)
      end

    input =
      Ash.ActionInput.for_action(
        prepared.resource,
        :"judge_#{prepared.question.name}",
        %{"input" => packet.payload}
      )

    Ash.run_action(input, context: %{judgments: judgments})
  end

  @impl true
  def agree?(value, other, _ctx) do
    if loaded?(AshJudgments.Cache) do
      AshJudgments.Cache.diff(value, other).value_changed == false
    else
      # No comparator, no agreement: a shadow gate never passes on missing
      # evidence.
      false
    end
  end

  @impl true
  def activate(_prepared, _ctx), do: :ok

  @impl true
  def references(_prepared, _ctx), do: 0

  @impl true
  def release(_prepared, _ctx), do: :ok

  @impl true
  def live_shadow?, do: true

  @doc """
  What `prepare/2` actually loaded, as a digest: the declared question's hash.
  The locator's model digest is instrument identity — prepare verified it
  against the runtime's report, and it stays in the locator where it entered
  the cache key.
  """
  @spec prepared_digest(term(), map()) :: String.t() | nil
  def prepared_digest(%{question: %{question_hash: hash}}, _ctx) when is_binary(hash),
    do: hash

  def prepared_digest(_, _ctx), do: nil

  defp loaded?(module), do: Code.ensure_loaded?(module)
end
