defmodule AshPromotion.Kind.Outcome do
  @moduledoc """
  The outcome mapping every decoder shares (I9): an `unknown` passes through
  untouched, never coerced to a default; a known outcome maps through
  `decoder_opts["outcome_map"]` by its string name or its atom; an unmapped
  known outcome is refused.
  """

  @spec map(term(), map()) ::
          {:ok, term()} | :unknown | {:error, {:unmapped_outcome | :bad_overall, term()}}
  def map(:unknown, _outcome_map), do: :unknown
  def map(nil, _outcome_map), do: :unknown

  def map(overall, outcome_map) when is_atom(overall) and not is_boolean(overall) do
    case outcome_map[Atom.to_string(overall)] || outcome_map[overall] do
      nil -> {:error, {:unmapped_outcome, overall}}
      value -> {:ok, value}
    end
  end

  def map(overall, outcome_map) when is_binary(overall) do
    case outcome_map[overall] do
      nil -> {:error, {:unmapped_outcome, overall}}
      value -> {:ok, value}
    end
  end

  def map(other, _outcome_map), do: {:error, {:bad_overall, other}}
end
