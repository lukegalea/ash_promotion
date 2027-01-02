defmodule AshPromotion.Validations.KnownKind do
  @moduledoc """
  A candidate's `kind` must resolve: either the candidate names its own
  `decoder` module, or `AshPromotion.Kind.for(kind)` finds one — a shipped
  decoder or one registered in `config :ash_promotion, kinds: %{kind => module}`.
  The vocabulary is open to companion packages and host-private decoders; a
  kind with no decoder is refused at propose.
  """

  use Ash.Resource.Validation

  alias AshPromotion.Kind

  @impl true
  def validate(changeset, _opts, _ctx) do
    kind = Ash.Changeset.get_attribute(changeset, :kind)
    decoder = Ash.Changeset.get_attribute(changeset, :decoder)

    cond do
      is_nil(kind) -> :ok
      not is_atom(kind) -> refuse({:unknown_kind, kind})
      not is_nil(decoder) -> :ok
      match?({:ok, _module}, Kind.for(kind)) -> :ok
      true -> refuse({:unknown_kind, kind})
    end
  end

  defp refuse(reason), do: {:error, AshPromotion.Error.exception(reason: reason)}
end
