import Config

config :ash_promotion,
  slot: Promotion.Test.Slot,
  candidate: Promotion.Test.Candidate,
  shadow_run: Promotion.Test.ShadowRun,
  seam_row: Promotion.Test.SeamRow,
  proposal: Promotion.Test.Proposals,
  residual: Promotion.Test.Residual

config :ash_promotion, Promotion.Test.Repo,
  hostname: System.get_env("PGHOST", "localhost"),
  port: String.to_integer(System.get_env("PGPORT", "5432")),
  username: System.get_env("PGUSER", "postgres"),
  password: System.get_env("PGPASSWORD", "postgres"),
  database: "ash_promotion_test",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 10

config :logger, level: :warning
