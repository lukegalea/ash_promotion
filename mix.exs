defmodule AshPromotion.MixProject do
  use Mix.Project

  @version "0.1.0"

  def project do
    [
      app: :ash_promotion,
      version: @version,
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      description:
        "One promotion lifecycle for any versioned implementation: a slot serves one current candidate and changes only by promotion.",
      package: [
        licenses: ["MIT"],
        files: ~w(lib mix.exs README.md CHANGELOG.md usage-rules.md LICENSE)
      ],
      docs: [main: "readme", extras: ["README.md", "usage-rules.md"]]
    ]
  end

  def application do
    [extra_applications: [:logger, :crypto]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      {:spark, "~> 2.7"},
      {:ash, "~> 3.42"},
      {:ash_state_machine, "~> 0.2"},
      {:ash_oban, "~> 0.10"},
      {:jason, "~> 1.4"},
      # RFC 8785 canonical JSON, for the contract digest and journal digests.
      {:jcs, "~> 0.2"},
      # Optional integrations. A host that instantiates the fragments without
      # them compiles and tests with none of these loaded. The Projection
      # decoder carries none: its `ash_events_projections` is host-supplied
      # (upstream the convention is split between the hex release and the
      # projection fork, so one app cannot carry both) and every dispatch is
      # load-guarded — the Beam decoder needs none (its bits are OTP), and
      # the Device decoders are in-package.
      # A parent may not narrow a child's :only, so each arrives with the
      # constraint its dependency declares.
      {:ash_rules, github: "lukegalea/ash_rules", optional: true},
      {:ash_judgments, github: "lukegalea/ash_judgments", optional: true},
      {:ash_postgres, "~> 2.16", only: :test},
      {:oban, "~> 2.24"},
      {:stream_data, "~> 1.1"},
      {:ex_doc, "~> 0.38", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      # the Spark formatter plugin and mix spark.formatter need it
      {:sourceror, "~> 1.7", only: [:dev, :test], runtime: false},
      # mix spark.cheat_sheets (pre-ci) needs it
      {:igniter, "~> 0.6", only: [:dev, :test], runtime: false}
    ]
  end
end
