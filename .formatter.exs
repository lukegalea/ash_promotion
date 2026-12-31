spark_locals_without_parens = []

[
  import_deps: [:ash, :spark, :ash_state_machine, :ash_oban, :ash_postgres],
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"],
  plugins: [Spark.Formatter],
  locals_without_parens: spark_locals_without_parens
]
