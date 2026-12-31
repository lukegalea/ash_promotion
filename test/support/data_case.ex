defmodule Promotion.Test.DataCase do
  @moduledoc "Sandbox-checked data setup for the invariant tests."

  use ExUnit.CaseTemplate

  using do
    quote do
      alias AshPromotion.Error
      alias Ecto.Adapters.SQL.Sandbox
      alias Promotion.Test.{Acts, Candidate, Proposals, Residual, SeamRow, ShadowRun, Slot}

      setup do
        :ok = Sandbox.checkout(Promotion.Test.Repo)
        Proposals.clear("default")
        Residual.clear()
        AshPromotion.Pointer.drop("never-opened")
        :ok
      end
    end
  end
end
