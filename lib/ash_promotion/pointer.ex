defmodule AshPromotion.Pointer do
  @moduledoc """
  The per-slot serving position, cached in `:persistent_term`.

  Every act (`build_shadow`, `promote`, `rollback`, `demote_by_guard`, `purge`)
  refreshes the pointer in its `after_action`; an ask that finds no pointer
  (fresh boot, or an act on another node) falls back to reading the slot row and
  caches it. The pointer holds the prepared artifacts, decoder modules and
  decoder options for the current and shadow candidates, so an ask never
  re-prepares a decoder.

  A shadow candidate that no longer prepares never blocks serving: it drops out
  of the pointer and the shadow lane stays silent until the next act. A current
  candidate that stopped preparing is a hard error for the pointer build — the
  slot cannot serve until an act fixes it, and asks refuse rather than guess.
  """

  alias AshPromotion.Info

  require Ash.Query

  @enforce_keys [:slot_key, :slot_id, :epoch, :candidate_id]
  defstruct slot_key: nil,
            slot_id: nil,
            epoch: 0,
            candidate_id: nil,
            kind: nil,
            artifact: nil,
            prepared: nil,
            decoder: nil,
            decoder_opts: %{},
            shadow_candidate_id: nil,
            shadow_prepared: nil,
            shadow_decoder: nil,
            shadow_decoder_opts: %{},
            live_shadow?: false,
            journal: %{"record" => true, "sample" => 1.0, "max_rows" => 5000},
            residual_route: %{"kind" => :none, "target" => nil}

  @type t :: %__MODULE__{}

  @doc "The cached pointer for `slot_key`, or :error (the caller loads the row)."
  @spec get(String.t()) :: {:ok, t()} | :error
  def get(slot_key) do
    case :persistent_term.get({__MODULE__, slot_key}, :error) do
      %__MODULE__{} = pointer -> {:ok, pointer}
      :error -> :error
    end
  end

  @doc "Loads the slot row by key and builds a pointer. Caches with `put/1`."
  @spec load(String.t()) :: {:ok, t()} | {:error, term()}
  def load(slot_key) do
    slot_resource = Info.slot()

    slot_resource
    |> Ash.Query.new()
    |> Ash.Query.filter(key: slot_key)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, nil} -> {:error, {:unknown_slot, slot_key}}
      {:ok, slot} -> from_slot(slot)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Builds a pointer from a slot record (no caching)."
  @spec from_slot(Ash.Resource.record()) :: {:ok, t()} | {:error, term()}
  def from_slot(slot) do
    current = prepared(slot, slot.current_candidate_id)
    shadow = shadow_prepared(slot)

    pointer = %__MODULE__{
      slot_key: slot.key,
      slot_id: slot.id,
      epoch: slot.epoch,
      candidate_id: slot.current_candidate_id,
      kind: part(current, :kind),
      artifact: part(current, :artifact),
      prepared: part(current, :prepared),
      decoder: part(current, :decoder),
      decoder_opts: decoder_opts(current),
      shadow_candidate_id: slot.shadow_candidate_id,
      shadow_prepared: part(shadow, :prepared),
      shadow_decoder: part(shadow, :decoder),
      shadow_decoder_opts: decoder_opts(shadow),
      live_shadow?: live_shadow(shadow),
      journal: slot.journal,
      residual_route: normalize_route(slot.residual_route)
    }

    case current do
      nil -> {:ok, pointer}
      %{error: reason} -> {:error, reason}
      _ -> {:ok, pointer}
    end
  end

  @doc "Caches `pointer` for its slot key."
  @spec put(t()) :: :ok
  def put(%__MODULE__{slot_key: slot_key} = pointer) do
    :persistent_term.put({__MODULE__, slot_key}, pointer)
  end

  @doc "Drops the cached pointer."
  @spec drop(String.t()) :: :ok
  def drop(slot_key) do
    :persistent_term.erase({__MODULE__, slot_key})
  end

  @doc "Refreshes the pointer after an act; never raises — an ask falls back to `load/1`."
  @spec refresh(Ash.Resource.record()) :: :ok
  def refresh(slot) do
    case from_slot(slot) do
      {:ok, pointer} -> put(pointer)
      _ -> drop(slot.key)
    end
  end

  # jsonb round-trips atoms to strings: the residual route's `kind` speaks the
  # fixed vocabulary, so map it back (never a new atom).
  defp normalize_route(route) when is_map(route) do
    kind = Map.get(route, "kind")
    if is_atom(kind) do
      route
    else
      atom = String.to_existing_atom(kind)
      Map.put(route, "kind", atom)
    end
  end

  defp normalize_route(route), do: route

  # The current candidate, prepared and resolved, or %{error: reason} — a slot
  # whose current candidate no longer prepares cannot serve.
  defp prepared(_slot, nil), do: nil

  defp prepared(slot, candidate_id) do
    with {:ok, candidate} <- Ash.get(Info.candidate(), candidate_id, authorize?: false),
         {:ok, prepared} <- AshPromotion.Kind.prepare(candidate, slot: slot),
         {:ok, decoder} <- AshPromotion.Kind.decoder(candidate) do
      %{
        candidate: candidate,
        prepared: prepared,
        kind: candidate.kind,
        artifact: candidate.artifact,
        decoder: decoder,
        decoder_opts: candidate.decoder_opts || %{}
      }
    else
      {:error, reason} -> %{error: reason}
    end
  end

  # The shadow candidate, prepared and resolved; nil (silent shadow lane) when
  # it does not prepare.
  defp shadow_prepared(%{shadow_candidate_id: nil}), do: nil

  defp shadow_prepared(slot) do
    with {:ok, shadow_candidate} <-
           Ash.get(Info.candidate(), slot.shadow_candidate_id, authorize?: false),
         %{prepared: prepared, decoder: decoder} <- prepared(slot, slot.shadow_candidate_id) do
      live? = decoder && function_exported?(decoder, :live_shadow?, 0) && decoder.live_shadow?()

      %{
        prepared: prepared,
        decoder: decoder,
        live_shadow?: live? || false,
        decoder_opts: shadow_candidate.decoder_opts || %{}
      }
    else
      _ -> nil
    end
  end

  defp part(nil, _key), do: nil
  defp part(map, key), do: Map.get(map, key)

  defp decoder_opts(nil), do: %{}
  defp decoder_opts(map), do: Map.get(map, :decoder_opts) || %{}

  defp live_shadow(nil), do: nil
  defp live_shadow(shadow), do: Map.get(shadow, :live_shadow?, false)
end
