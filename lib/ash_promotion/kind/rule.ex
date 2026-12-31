defmodule AshPromotion.Kind.Rule do
  @moduledoc """
  The rule-set decoder (optional dependency `:ash_rules`).

  The artifact carries the encoded bundle as its locator
  (`locator.bundle_json`); `prepare/2` decodes it through the IR's own
  checker — a bundle that does not decode is refused here, never remembered
  broken — and double-checks the decoded bundle's content hash against the
  artifact's.

  `evaluate/3` builds fact triples `{subject, name, value}` from the packet:
  the subject comes from `decoder_opts["subject"]` (default `"subject"`), the
  name is the packet field, and absent fields are simply not supplied — absence
  semantics belong to the bundle's own fact schema (`missing: :unknown` keeps a
  gap unknown; the default counts it false). The bundle's overall outcome maps
  through `decoder_opts["outcome_map"]` into the slot contract's vocabulary;
  an unknown passes through untouched (I9) and an unmapped known outcome is
  refused, never coerced to a default.
  """

  @behaviour AshPromotion.Kind

  alias AshRules.Ir.Bundle

  @impl true
  def kind, do: :rule

  @impl true
  def prepare(candidate, _ctx) do
    artifact = candidate.artifact
    encoded = artifact["locator"]["bundle_json"]

    cond do
      is_nil(encoded) ->
        {:error, {:artifact_missing_locator, "bundle_json"}}

      not Code.ensure_loaded?(AshRules.Ir) ->
        {:error, :ash_rules_not_loaded}

      true ->
        decode_and_check(artifact, encoded)
    end
  end

  defp decode_and_check(artifact, encoded) do
    case AshRules.Ir.decode(encoded) do
      {:ok, bundle} ->
        hash = Bundle.content_hash(bundle)

        if hash == artifact["content_hash"] do
          {:ok, %{bundle: bundle, hash: hash}}
        else
          {:error, {:prepared_hash_mismatch, artifact["content_hash"], hash}}
        end

      other ->
        other
    end
  end

  @impl true
  def evaluate(prepared, packet, ctx) do
    decoder_opts = ctx[:decoder_opts] || %{}
    outcome_map = Map.get(decoder_opts, "outcome_map") || %{}
    subject = Map.get(decoder_opts, "subject") || "subject"
    bundle = prepared.bundle

    triples =
      packet.payload
      |> Enum.reject(fn {_field, value} -> is_nil(value) end)
      |> Enum.map(fn {field, value} -> {subject, to_string(field), value} end)

    with {:ok, result} <- AshRules.evaluate(bundle, triples, []) do
      map_outcome(result.overall, outcome_map)
    end
  rescue
    e -> {:error, Exception.format(:error, e)}
  end

  @impl true
  def agree?(value, other, _ctx), do: value == other

  @impl true
  def activate(_prepared, _ctx), do: :ok

  @impl true
  def references(_prepared, _ctx), do: 0

  @impl true
  def release(_prepared, _ctx), do: :ok

  @impl true
  def live_shadow?, do: true

  @doc "What `prepare/2` actually loaded, as a digest (the bundle's content hash)."
  @spec prepared_digest(term(), map()) :: String.t() | nil
  def prepared_digest(%{hash: hash}, _ctx), do: hash
  def prepared_digest(_, _ctx), do: nil

  defp map_outcome(:unknown, _outcome_map), do: :unknown
  defp map_outcome(nil, _outcome_map), do: :unknown

  defp map_outcome(overall, outcome_map) when is_atom(overall) do
    case outcome_map[Atom.to_string(overall)] || outcome_map[overall] do
      nil -> {:error, {:unmapped_outcome, overall}}
      value -> {:ok, value}
    end
  end

  defp map_outcome(other, _outcome_map), do: {:error, {:bad_overall, other}}
end
