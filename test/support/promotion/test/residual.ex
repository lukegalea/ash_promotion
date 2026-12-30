defmodule Promotion.Test.Residual do
  @moduledoc """
  A scripted `AshPromotion.Residual`: `mode/0` decides what the route answers;
  every routing decision is logged for the test to assert on.
  """

  @behaviour AshPromotion.Residual

  def set_mode(mode, value \\ nil) do
    :persistent_term.put({__MODULE__, :mode}, {mode, value})
  end

  def log do
    :persistent_term.get({__MODULE__, :log}, []) |> Enum.reverse()
  end

  def clear do
    :persistent_term.put({__MODULE__, :mode}, {{:unknown, nil}, nil})
    :persistent_term.put({__MODULE__, :log}, [])
  end

  @impl true
  def route(_route, packet, _ctx) do
    {mode, value} = :persistent_term.get({__MODULE__, :mode}, {{:unknown, nil}, nil})

    answer =
      case mode do
        :answered -> {:answered, value, {:verdict, packet.request_id}}
        :unknown -> {:unknown, {:verdict, packet.request_id}}
        :error -> {:error, :residual_refused}
      end

    :persistent_term.put({__MODULE__, :log}, [{packet.request_id, answer} | log()])
    answer
  end
end
