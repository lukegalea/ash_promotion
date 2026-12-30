defmodule AshPromotion.Packet do
  @moduledoc """
  One ask, as the decoder receives it: who asked, what slot and epoch served,
  which candidate and artifact answered, and what the decoder declared it needs.
  """

  @enforce_keys [
    :request_id,
    :slot_key,
    :epoch,
    :candidate_id,
    :artifact_digest,
    :needs,
    :payload
  ]
  defstruct [:request_id, :slot_key, :epoch, :candidate_id, :artifact_digest, :needs, :payload]

  @type t :: %__MODULE__{
          request_id: String.t(),
          slot_key: String.t(),
          epoch: non_neg_integer(),
          candidate_id: String.t(),
          artifact_digest: String.t(),
          needs: [atom()],
          payload: map()
        }
end
