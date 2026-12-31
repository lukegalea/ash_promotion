defmodule AshPromotion.Kind.Beam.Binaries do
  @moduledoc """
  The retained beam bytes per `{module, md5}`, in one ETS table.

  `activate/2` of the Beam decoder writes here what it pulled from the peer
  before it loads the bytes with `:code.load_binary/3`: the promotion's
  receipt, and the copy a host's rollback reloads without a peer. Keyed by
  md5, one row per version of a module — the same content-hash naming as the
  artifact itself.
  """

  @table __MODULE__

  @spec init() :: :ok
  def init do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    end

    :ok
  end

  @doc "Retains `binary` as the bytes of `{mod, hash}`, loaded from `source_path`."
  @spec insert(module(), String.t(), binary(), String.t()) :: true
  def insert(mod, hash, binary, source_path) do
    init()
    :ets.insert(@table, {{mod, hash}, binary, source_path})
  end

  @doc "The retained `{binary, source_path}` for `{mod, hash}`, or nil."
  @spec lookup(module(), String.t()) :: {binary(), String.t()} | nil
  def lookup(mod, hash) do
    init()

    case :ets.lookup(@table, {mod, hash}) do
      [{{^mod, ^hash}, binary, source_path}] -> {binary, source_path}
      [] -> nil
    end
  end
end
