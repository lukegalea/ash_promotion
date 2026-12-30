defmodule Promotion.Test.SeamRow do
  @moduledoc false

  use Ash.Resource,
    domain: Promotion.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    fragments: [AshPromotion.SeamRow]

  postgres do
    table "test_seam_rows"
    repo Promotion.Test.Repo
  end

  relationships do
    belongs_to :slot, Promotion.Test.Slot do
      define_attribute?(false)
    end
  end

  attributes do
    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end
end
