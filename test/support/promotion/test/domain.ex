defmodule Promotion.Test.Domain do
  @moduledoc "The test host's Ash domain."

  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource Promotion.Test.Slot
    resource Promotion.Test.Candidate
    resource Promotion.Test.ShadowRun
    resource Promotion.Test.SeamRow
  end
end
