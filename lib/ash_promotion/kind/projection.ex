defmodule AshPromotion.Kind.Projection do
  @moduledoc """
  The projection decoder (host-supplied dependency `ash_events_projections`).

  This adapter exists to prove that the generic protocol drives the house's
  existing shadow-then-promote convention — `AshEvents.Projections.Promotion`
  and its `AshEvents.Projections.Operations.Verify` — UNCHANGED. It invents
  nothing: every callback delegates, and the convention's refusal tuples
  (`{:unexpected_status, ..}`, `{:shadow_behind, ..}`, `{:shadow_drift, ..}`,
  `{:differs_from_live, ..}`) pass through unmapped.

  ## No mix dependency

  Upstream `ash_events` is split (the hex release vs the projection fork this
  convention lives on), so one app cannot carry both. The dependency is
  host-supplied and **every dispatch is load-guarded**: without it each
  callback refuses `{:error, :ash_events_projections_not_loaded}`. This
  package's CI therefore compiles the guarded tests to zero cases; the full
  delegation proof (real projectors through `build_shadow!/1`, `promote/3`
  and `rollback/2` over the convention's own Registry) is W3's workbench
  proof, where both deps coexist — it is deliberately not repeated here.

  ## The slot is an operations slot

  A projection is not a per-request answerer. The value a projection
  candidate serves is the convention's own serving answer:
  `%{"serving" => version, "status" => status}` — the Registry row of the
  projector `Promotion.serving/1` resolves for the family — and `:unknown`
  when that projector is not the one serving. A slot carrying this kind says
  *which projection build serves*, not a judgment about a request.

  ## Artifact

      %{"type" => "projection", "key" => "usage", "version" => 2,
        "content_hash" => <projector beam md5>,
        "locator" => %{"projector" => "MyApp.Projectors.UsageV2",
                       "family" => "usage"}}

  `locator["family"]` is optional; `Promotion.family/1` derives it from the
  projector's own name, and a locator that disagrees is refused.

  ## Callback mapping

    * `prepare/2` — load the projector, confirm it is one (`__projector_name__/0`
      is every call the convention makes on it), check the family, md5 the
      compiled beam against the artifact's content hash (I3), and mirror
      `Promotion.build_shadow!/1`'s own precondition as a refusal: a candidate
      that may still become a shadow (`:draft` / `:shadow`) must not already
      be the family's serving projector. The serving projector itself is
      re-prepared on every pointer refresh, so the check is scoped to those
      statuses. No effects — prepare never promotes.
    * `evaluate/3` — the serving answer above, else `:unknown`, never coerced.
    * `agree?/3` — the same serving version.
    * `activate/2` — `Promotion.promote/3` (shadow → active) with
      `accept_differences?: false`; the live module is the slot's *current*
      candidate's projector (the convention swaps two projectors of one
      family, so there is no promote without one), the direction comes from
      the Registry status the convention itself requires (`:shadow` promotes,
      `:retired` rolls back), and the refusal tuples map through unchanged.
      A candidate that differs from live is refused by the convention's own
      `{:differs_from_live, _}` — the adapter never widens it.
    * `references/2` — 0; the convention keeps its own drain semantics.
    * `release/2` — `:ok`; "retire for real by omission" is the convention's
      rule, and the retired candidate is left to it.
    * `live_shadow?/0` — false; the convention's shadow is its own build
      (its Registry `:shadow` status), not this decoder's lane.
  """

  @behaviour AshPromotion.Kind

  alias AshEvents.Projections.Promotion
  alias AshEvents.Projections.Registry

  # The dependency is host-supplied and absent from this package's deps BY
  # DESIGN; the compiler's undefined-module warnings for its calls are
  # silenced here — the load guard at every dispatch is the real check.
  @compile {:no_warn_undefined, Promotion}

  @impl true
  def kind, do: :projection

  @impl true
  def prepare(candidate, _ctx) do
    locator = candidate.artifact["locator"] || %{}

    cond do
      is_nil(locator["projector"]) ->
        {:error, {:artifact_missing_locator, "projector"}}

      not loaded?(Promotion) ->
        {:error, :ash_events_projections_not_loaded}

      true ->
        prepare_loaded(candidate, locator)
    end
  end

  defp prepare_loaded(candidate, locator) do
    with {:ok, module} <- projector_module(locator["projector"]),
         :ok <- projector?(module),
         name = module.__projector_name__(),
         family = Promotion.family(name),
         :ok <- family_matches(locator, family),
         {:ok, hash} <- loaded_hash(module),
         :ok <- prepared_hash_matches(candidate, hash) do
      can_build_shadow(candidate, module, name, family, hash)
    end
  end

  # The projector module: an atom as the host wrote it, or a dotted module
  # string from storage (locator is artifact data, stored) — `Module.concat`
  # builds the module atom and the load check refuses a name that names
  # nothing.
  defp projector_module(name) when is_atom(name), do: {:ok, name}

  defp projector_module(name) when is_binary(name) do
    module = Module.concat(String.split(name, "."))

    if Code.ensure_loaded?(module),
      do: {:ok, module},
      else: {:error, {:projector_not_loaded, name}}
  rescue
    ArgumentError -> {:error, {:projector_not_loaded, name}}
  end

  defp projector_module(other), do: {:error, {:projector_not_loaded, other}}

  # "Is an AshEvents projector" is the convention's own generated API: a
  # module the Projector DSL compiled answers `__projector_name__/0`.
  defp projector?(module) do
    if function_exported?(module, :__projector_name__, 0) do
      :ok
    else
      {:error, {:not_a_projector, module}}
    end
  end

  defp family_matches(locator, family) do
    case locator["family"] do
      nil -> :ok
      ^family -> :ok
      given -> {:error, {:family_mismatch, given, family}}
    end
  end

  # What prepare actually loads, as a digest: the projector's compiled beam,
  # md5'd exactly as the Beam decoder names module bytes.
  defp loaded_hash(module) do
    case :code.get_object_code(module) do
      {^module, binary, _path} when is_binary(binary) ->
        {:ok, md5(binary)}

      _ ->
        {:error, {:object_code_missing, module}}
    end
  end

  defp md5(binary), do: Base.encode16(:crypto.hash(:md5, binary), case: :lower)

  defp prepared_hash_matches(candidate, hash) do
    if hash == candidate.artifact["content_hash"] do
      :ok
    else
      {:error, {:prepared_hash_mismatch, candidate.artifact["content_hash"], hash}}
    end
  end

  # build_shadow!/1's own precondition, mirrored as a refusal (prepare never
  # promotes): the family's serving projector cannot become a shadow.
  defp can_build_shadow(candidate, module, name, family, hash) do
    if candidate.status in [:draft, :shadow] and Promotion.serving(family) == module do
      {:error, {:serving_projector, name}}
    else
      {:ok, %{projector: module, name: name, family: family, hash: hash}}
    end
  end

  @doc "What `prepare/2` actually loaded, as a digest (the projector beam's md5)."
  @spec prepared_digest(term(), map()) :: String.t() | nil
  def prepared_digest(%{hash: hash}, _ctx) when is_binary(hash), do: hash
  def prepared_digest(_, _ctx), do: nil

  @impl true
  def evaluate(prepared, _packet, _ctx) do
    if loaded?(Promotion) do
      serving_value(prepared)
    else
      {:error, :ash_events_projections_not_loaded}
    end
  end

  # `serving/2`'s own answer, as data: the projector the convention resolves
  # for the family, reported through its Registry row. Anything else —
  # another projector serving, none serving, no row — is :unknown, never
  # coerced (I9).
  defp serving_value(prepared) do
    if Promotion.serving(prepared.family) == prepared.projector do
      case Ash.get(Registry, prepared.name, authorize?: false) do
        {:ok, %{version: version, status: status}} ->
          {:ok, %{"serving" => version, "status" => status}}

        _ ->
          :unknown
      end
    else
      :unknown
    end
  end

  @impl true
  def agree?(value, other, _ctx) do
    is_map(value) and is_map(other) and value["serving"] == other["serving"]
  end

  @impl true
  def activate(prepared, ctx) do
    if loaded?(Promotion) do
      swap(prepared, ctx)
    else
      {:error, :ash_events_projections_not_loaded}
    end
  end

  # The generic protocol's promote drives the convention's promote. The live
  # side is the slot's current candidate's projector; the direction is the
  # Registry status the convention itself requires; the refusal tuples pass
  # through unchanged.
  defp swap(prepared, ctx) do
    with {:ok, live} <- live_module(ctx, prepared.family),
         :ok <- projector?(live),
         :ok <- live_family(prepared, live) do
      convention_act(prepared, live)
    end
  end

  # There is no promote without a live side: the convention swaps an :active
  # projector for the shadow one (and back). A slot whose current candidate
  # is not a projection of this family has nothing to swap — refused, never
  # guessed.
  defp live_module(ctx, family) do
    case ctx[:slot] && ctx[:slot].current_candidate_id do
      nil ->
        {:error, {:no_live_projector, family}}

      candidate_id ->
        with {:ok, candidate} <-
               Ash.get(AshPromotion.Info.candidate(), candidate_id, authorize?: false),
             {:ok, projector} <- live_locator(candidate, family) do
          projector_module(projector)
        end
    end
  end

  defp live_locator(candidate, family) do
    case (candidate.artifact["locator"] || %{})["projector"] do
      nil -> {:error, {:no_live_projector, family}}
      locator -> {:ok, locator}
    end
  end

  # The convention raises ArgumentError off-family; the adapter refuses with
  # a tuple instead — a projection candidate replaces another projection
  # candidate of the same family, never a cross-kind incumbent.
  defp live_family(prepared, live) do
    live_family = Promotion.family(live.__projector_name__())

    if live_family == prepared.family do
      :ok
    else
      {:error, {:family_mismatch, live_family, prepared.family}}
    end
  end

  defp convention_act(prepared, live) do
    case registry_status(prepared.name) do
      :shadow ->
        promote_result(Promotion.promote(prepared.projector, live, accept_differences?: false))

      :retired ->
        promote_result(Promotion.rollback(prepared.projector, live))

      status ->
        {:error, {:unexpected_status, prepared.name, status}}
    end
  end

  # The comparison is the convention's own evidence and stays in its Registry;
  # the slot's receipt is the candidate flip and the epoch.
  defp promote_result({:ok, _comparison}), do: :ok
  defp promote_result(:ok), do: :ok
  defp promote_result({:error, _reason} = refusal), do: refusal

  defp registry_status(name) do
    case Ash.get(Registry, name, authorize?: false) do
      {:ok, %{status: status}} -> status
      _ -> nil
    end
  end

  # The convention keeps its own drain semantics; the slot's counters are the
  # only in-flight accounting this protocol needs.
  @impl true
  def references(_prepared, _ctx), do: 0

  # "Retire for real by omission" is the convention's rule: the retired
  # projector stays warm (the Server still drains it) until the host leaves
  # it out of `Config.projectors()`. The soft purge records the release and
  # touches nothing else.
  @impl true
  def release(_prepared, _ctx), do: :ok

  # The convention's shadow is its own build (its Registry :shadow status),
  # not this decoder's lane beside current.
  @impl true
  def live_shadow?, do: false

  defp loaded?(module), do: Code.ensure_loaded?(module)
end
