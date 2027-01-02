defmodule AshPromotion.KindRegistryTest do
  @moduledoc """
  The kind vocabulary is open: the four shipped decoders resolve without
  configuration, a companion package registers its decoders through
  `config :ash_promotion, kinds: %{kind => module}`, and a candidate whose
  kind resolves to no decoder and names none of its own is refused at propose.
  """

  use Promotion.Test.DataCase, async: false

  alias AshPromotion.Kind

  describe "Kind.for/1" do
    test "resolves the four shipped decoders without configuration" do
      assert {:ok, AshPromotion.Kind.Rule} = Kind.for(:rule)
      assert {:ok, AshPromotion.Kind.Model} = Kind.for(:model)
      assert {:ok, AshPromotion.Kind.Beam} = Kind.for(:beam)
      assert {:ok, AshPromotion.Kind.Projection} = Kind.for(:projection)
      assert {:error, {:no_decoder, :nope}} = Kind.for(:nope)
    end

    test "resolves a registered companion kind, and the registration wins over a default" do
      original = Application.get_env(:ash_promotion, :kinds)

      on_exit(fn ->
        case original do
          nil -> Application.delete_env(:ash_promotion, :kinds)
          value -> Application.put_env(:ash_promotion, :kinds, value)
        end
      end)

      Application.put_env(:ash_promotion, :kinds, %{
        custom: Promotion.Test.Decoder,
        rule: Promotion.Test.Decoder
      })

      assert {:ok, Promotion.Test.Decoder} = Kind.for(:custom)
      assert {:ok, Promotion.Test.Decoder} = Kind.for(:rule)
      assert {:error, {:no_decoder, :unregistered}} = Kind.for(:unregistered)
    end
  end

  describe "propose validates the kind" do
    test "refuses a kind with no decoder and no explicit decoder" do
      slot = Acts.open_slot!(slot_key())

      assert {:error, error} =
               Ash.create(
                 Candidate,
                 %{
                   slot_id: slot.id,
                   kind: :unregistered_kind,
                   artifact: %{
                     "type" => "model_profile",
                     "key" => slot.key,
                     "version" => 1,
                     "content_hash" => "hash",
                     "locator" => %{}
                   },
                   claim: :equivalent,
                   decoder_opts: %{},
                   proposal: %{"resource" => "test.Proposal", "id" => "p-1", "digest" => "d-1"}
                 },
                 action: :propose,
                 authorize?: false
               )

      assert AshPromotion.Error.from({:error, error}) ==
               {:error, {:unknown_kind, :unregistered_kind}}
    end

    test "accepts any kind atom paired with an explicit decoder" do
      slot = Acts.open_slot!(slot_key())

      assert {:ok, candidate} =
               Ash.create(
                 Candidate,
                 %{
                   slot_id: slot.id,
                   kind: :host_private,
                   artifact: %{
                     "type" => "model_profile",
                     "key" => slot.key,
                     "version" => 1,
                     "content_hash" => "hash",
                     "locator" => %{}
                   },
                   claim: :equivalent,
                   decoder: Promotion.Test.Decoder,
                   decoder_opts: %{},
                   proposal: %{"resource" => "test.Proposal", "id" => "p-1", "digest" => "d-1"}
                 },
                 action: :propose,
                 authorize?: false
               )

      assert candidate.kind == :host_private
    end
  end

  defp slot_key, do: "kind.registry.#{System.unique_integer([:positive])}"
end
