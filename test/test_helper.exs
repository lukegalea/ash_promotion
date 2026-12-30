ExUnit.start(exclude: [:slow])

{:ok, _} = Promotion.Test.Repo.ensure_started()
:ok = Promotion.Test.Repo.ensure_schema()
:ok = AshPromotion.Counters.init()

Ecto.Adapters.SQL.Sandbox.mode(Promotion.Test.Repo, :manual)
