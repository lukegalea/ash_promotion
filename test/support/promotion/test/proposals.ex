defmodule Promotion.Test.Proposals do
  @moduledoc """
  A scripted `AshPromotion.Proposal`: tests set a candidate reference's check
  and disposition; `record_check/5` appends to a log the test asserts on.
  """

  @behaviour AshPromotion.Proposal

  def set(key, check, disposition, code \\ nil) do
    :persistent_term.put({__MODULE__, key}, %{check: check, disposition: disposition, code: code})
  end

  def clear(key) do
    :persistent_term.erase({__MODULE__, key})
    :persistent_term.put({__MODULE__, :log}, [])
  end

  def log do
    :persistent_term.get({__MODULE__, :log}, []) |> Enum.reverse()
  end

  @impl true
  def check(ref, _ctx) do
    case :persistent_term.get({__MODULE__, ref_key(ref)}, :unset) do
      %{check: check, code: code} -> {:ok, check, code}
      :unset -> {:ok, :unchecked, nil}
    end
  end

  @impl true
  def disposition(ref, _ctx) do
    case :persistent_term.get({__MODULE__, ref_key(ref)}, :unset) do
      %{disposition: disposition} -> {:ok, disposition}
      :unset -> {:ok, :proposed}
    end
  end

  @impl true
  def record_check(ref, check, code, evidence, _ctx) do
    :persistent_term.put({__MODULE__, :log}, [{ref_key(ref), check, code, evidence} | log()])
    :ok
  end

  defp ref_key(%{} = ref), do: ref["id"] || ref[:id] || ref
  defp ref_key(ref), do: ref
end
