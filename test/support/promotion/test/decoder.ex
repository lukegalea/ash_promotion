defmodule Promotion.Test.Decoder do
  @moduledoc """
  A scripted `AshPromotion.Kind`: the artifact's locator carries the answer
  table (`answers`, keyed by the canonical JSON of the payload) plus an
  optional `"__unknown__"` key. `:park_ms` in the locator parks the evaluation
  so a purge can race it (I6).
  """

  @behaviour AshPromotion.Kind

  @impl true
  def kind, do: :model

  @impl true
  def prepare(candidate, _ctx) do
    {:ok,
     %{
       hash: candidate.artifact["content_hash"],
       answers: candidate.artifact["locator"]["answers"] || %{}
     }}
  end

  @impl true
  def evaluate(prepared, packet, ctx) do
    park = Map.get(ctx[:decoder_opts] || %{}, "park_ms") || 0
    if park > 0, do: Process.sleep(park)

    key = Jcs.encode(packet.payload)

    cond do
      Map.has_key?(prepared.answers, key) -> {:ok, Map.fetch!(prepared.answers, key)}
      Map.has_key?(prepared.answers, "__unknown__") -> :unknown
      true -> {:error, :no_answer}
    end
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

  @doc false
  def prepared_digest(%{hash: hash}, _ctx), do: hash
end
