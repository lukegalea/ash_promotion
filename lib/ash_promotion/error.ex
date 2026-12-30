defmodule AshPromotion.Error do
  @moduledoc """
  The refusal carrier: wraps the invariant refusal tuple (I1–I7) verbatim so a
  caller can read the reason. `from/1` pulls the refusal out of an `Ash.Error`
  class returned by a failed act.
  """

  use Splode.Error, fields: [:reason], class: :invalid

  def message(%{reason: reason}), do: inspect(reason)

  @doc "The refusal tuple from a failed act's Ash error, or the error as-is."
  @spec from(term()) :: term()
  def from({:error, ash_error}) do
    case from(ash_error) do
      {:refusal, reason} -> {:error, reason}
      :none -> {:error, ash_error}
    end
  end

  def from(%__MODULE__{reason: reason}), do: {:refusal, reason}

  def from(%Ash.Error.Invalid{errors: errors}) do
    errors
    |> Enum.find_value(:none, fn
      %__MODULE__{reason: reason} -> {:refusal, reason}
      _ -> nil
    end)
  end

  def from(_), do: :none
end
