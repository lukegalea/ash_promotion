defmodule AshPromotion.Validations.ZeroInFlight do
  @moduledoc """
  I6: `:purge` only at zero in-flight references — the slot's own counters plus
  whatever the decoder reports beyond them (`Kind.references/2`). Never a
  brutal purge.
  """

  use Ash.Resource.Validation

  alias AshPromotion.Counters
  alias AshPromotion.Validations.Common
  alias AshPromotion.Validations.ShadowFree, as: Refuse

  @impl true
  def validate(changeset, _opts, _ctx) do
    slot = changeset.data

    with {:ok, retired} <- Common.candidate!(slot, slot.retired_candidate_id),
         {:ok, prepared} <- AshPromotion.Kind.prepare(retired, slot: slot),
         {:ok, decoder} <- AshPromotion.Kind.decoder(retired) do
      external = external_references(decoder, retired, prepared, slot)
      in_flight = Counters.in_flight(retired.id)

      if in_flight + external == 0 do
        :ok
      else
        Refuse.refuse({:in_flight, in_flight + external})
      end
    else
      {:error, reason} -> Refuse.refuse(reason)
    end
  end

  defp external_references(decoder, retired, prepared, slot) do
    if function_exported?(decoder, :references, 2) do
      decoder.references(prepared, %{
        slot: slot,
        candidate: retired,
        decoder_opts: retired.decoder_opts
      })
    else
      0
    end
  end
end
