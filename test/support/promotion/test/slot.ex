defmodule Promotion.Test.Slot do
  @moduledoc false

  use Ash.Resource,
    domain: Promotion.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    fragments: [AshPromotion.Slot]

  postgres do
    table "test_slots"
    repo Promotion.Test.Repo
  end

  attributes do
    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end
end
