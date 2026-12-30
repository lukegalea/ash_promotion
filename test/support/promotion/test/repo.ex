defmodule Promotion.Test.Repo do
  @moduledoc """
  The test host's repository, plus the one-time schema bring-up CI needs:
  connect, create the database if missing, and run the host's DDL.
  """

  use AshPostgres.Repo,
    otp_app: :ash_promotion,
    adapter: Ecto.Adapters.Postgres

  @ddl Path.join(__DIR__, "ddl.sql")

  @impl true
  def min_pg_version do
    %Version{major: 18, minor: 0, patch: 0}
  end

  @impl true
  def installed_extensions do
    ["ash-functions"]
  end

  def ensure_started do
    config = Application.get_env(:ash_promotion, __MODULE__, [])
    start_opts = [name: __MODULE__] ++ config

    if started?() do
      {:ok, nil}
    else
      ensure_database(config)

      Supervisor.start_link([{__MODULE__, start_opts}],
        strategy: :one_for_one,
        name: __MODULE__.Sup
      )
    end
  end

  def ensure_schema do
    ddl =
      case File.read(@ddl) do
        {:ok, text} -> text
        _ -> File.read!("ddl.sql")
      end

    Enum.each(String.split(ddl, ";\n", trim: true), fn statement ->
      query!(statement, [])
    end)

    :ok
  end

  defp started? do
    match?({:ok, _pid}, Process.whereis(__MODULE__) && {:ok, nil})
  end

  defp ensure_database(config) do
    db = Keyword.fetch!(config, :database)
    admin = Keyword.put(config, :database, "postgres")

    {:ok, pid} =
      Postgrex.start_link(
        hostname: Keyword.fetch!(admin, :hostname),
        port: Keyword.fetch!(admin, :port),
        username: Keyword.fetch!(admin, :username),
        password: Keyword.fetch!(admin, :password),
        database: "postgres"
      )

    exists =
      Postgrex.query!(
        pid,
        "SELECT 1 FROM pg_database WHERE datname = $1",
        [db]
      )

    if exists.num_rows == 0 do
      Postgrex.query!(pid, "CREATE DATABASE #{db}", [])
    end

    GenServer.stop(pid)
  rescue
    _ -> :ok
  end
end
