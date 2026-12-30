defmodule AshPromotion.Result do
  @moduledoc """
  What one ask returned, and exactly what produced it.

  Every result names its `epoch` and the artifact digest that produced the
  value, so lineage reconstructs why a value counted without re-calling
  anything. `residual` is nil when the slot's current candidate settled the ask,
  and the residual route's reference when it did not.
  """

  @enforce_keys [:request_id, :slot_key, :epoch, :candidate_id, :artifact, :status]
  defstruct [
    :request_id,
    :slot_key,
    :epoch,
    :candidate_id,
    :artifact,
    :status,
    :value,
    :residual,
    :latency_us
  ]

  @type status :: :answered | :unknown | :refused
  @type t :: %__MODULE__{
          request_id: String.t(),
          slot_key: String.t(),
          epoch: non_neg_integer(),
          candidate_id: String.t(),
          artifact: map(),
          status: status(),
          value: term() | nil,
          residual: term() | nil,
          latency_us: non_neg_integer() | nil
        }
end
