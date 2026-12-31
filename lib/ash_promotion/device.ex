defmodule AshPromotion.Device do
  @moduledoc """
  The device contract (W2c): one behaviour every backend implements — the
  same one for the software simulation, the RTL testbench and the board.

  A device is double-banked. An image is `load`ed into a bank (bytes of
  `AshPromotion.Fpga.Wire` format v1), `evaluate` runs packed packet words
  against one bank without making it the serving bank (that is what the
  inactive bank is for — shadow), and `activate` switches the device over to
  a bank, advancing the epoch. `release` is the soft purge: refused while
  that bank still has evaluations in flight, never brutal.

  Result status codes: `0` answered (value is an outcome code from the
  image's outcome table), `1` unknown (three-valued: a row was maybe), `2`
  refused (no image loaded, stale epoch, queue full). Anything the device
  cannot even parse comes back as `{:error, reason}`.

  `generation` names one boot of the device fabric ("sim-" plus a boot id on
  the `Sim`): a candidate prepared under one generation and answered by
  another was never executed — the drift the slot catches, never retries.

  The device is configured, not chosen at the call site:
  `config :ash_promotion, device: {MyApp.Device, opts}`; the default is
  `{AshPromotion.Device.Sim, []}`. `open/1` boots it once into
  `:persistent_term`; the `AshPromotion.Kind.Fpga` decoder reads it through
  the wrapper functions below.
  """

  @type bank :: 0 | 1
  @type handle :: term()
  @type status_code :: 0 | 1 | 2

  @doc false
  @callback init(opts :: keyword()) :: {:ok, handle} | {:error, reason :: term()}

  @doc false
  @callback capabilities() :: %{
              live_shadow?: boolean(),
              banks: pos_integer(),
              max_rows: pos_integer(),
              tick_hz: pos_integer() | nil
            }

  @doc false
  @callback load(handle, bank, image :: binary()) :: {:ok, handle} | {:error, reason :: term()}

  @doc false
  @callback evaluate(handle, bank, packet_words :: [non_neg_integer()]) ::
              {:ok, status :: status_code(), value :: non_neg_integer(),
               tick :: non_neg_integer()}
              | {:error, reason :: term()}

  @doc false
  @callback activate(handle, bank) ::
              {:ok, epoch :: pos_integer(), generation :: String.t()} | {:error, reason :: term()}

  @doc false
  @callback status(handle) :: %{
              epoch: non_neg_integer(),
              in_flight: %{optional(bank) => non_neg_integer()},
              dropped: non_neg_integer(),
              generation: String.t()
            }

  @doc false
  @callback release(handle, bank) :: :ok | {:error, :in_flight | reason :: term()}

  @device_key {AshPromotion, :device}

  @doc "Boots the configured device once and keeps the handle in `:persistent_term`."
  @spec open(keyword()) :: {:ok, handle} | {:error, term()}
  def open(opts \\ []) do
    {module, module_opts} = AshPromotion.Info.device!()

    with {:ok, handle} <- module.init(Keyword.merge(module_opts, opts)) do
      :persistent_term.put(@device_key, {module, handle})
      {:ok, handle}
    end
  end

  @doc "Forgets the kept handle. The device process itself belongs to whoever booted it."
  @spec close() :: :ok
  def close do
    :persistent_term.erase(@device_key)
    :ok
  end

  @doc "The kept {module, handle}, opening the configured device on first use."
  @spec device() :: {:ok, {module(), handle()}} | {:error, term()}
  def device do
    case :persistent_term.get(@device_key, :not_open) do
      :not_open ->
        case open() do
          {:ok, _handle} -> {:ok, :persistent_term.get(@device_key)}
          other -> other
        end

      pair ->
        {:ok, pair}
    end
  end

  @doc "The configured device's static capabilities (no handle needed)."
  @spec capabilities() :: %{
          live_shadow?: boolean(),
          banks: pos_integer(),
          max_rows: pos_integer(),
          tick_hz: pos_integer() | nil
        }
  def capabilities do
    {module, _opts} = AshPromotion.Info.device!()
    module.capabilities()
  end

  @doc "Loads image bytes into `bank`."
  @spec load(bank(), binary()) :: {:ok, handle()} | {:error, term()}
  def load(bank, image), do: dispatch(:load, [bank, image])

  @doc "Evaluates packed packet words against `bank`."
  @spec evaluate(bank(), [non_neg_integer()]) ::
          {:ok, status_code(), non_neg_integer(), non_neg_integer()} | {:error, term()}
  def evaluate(bank, packet_words), do: dispatch(:evaluate, [bank, packet_words])

  @doc "Switches the device over to `bank`: the epoch advances and the device answers with its generation."
  @spec activate(bank()) :: {:ok, pos_integer(), String.t()} | {:error, term()}
  def activate(bank), do: dispatch(:activate, [bank])

  @doc "The device's epoch, per-bank in-flight counts, drops and generation."
  @spec status() :: %{
          epoch: non_neg_integer(),
          in_flight: %{optional(bank()) => non_neg_integer()},
          dropped: non_neg_integer(),
          generation: String.t()
        }
  def status, do: dispatch(:status, [])

  @doc "Soft-purges `bank`: refused `{:error, :in_flight}` while evaluations are outstanding."
  @spec release(bank()) :: :ok | {:error, :in_flight | term()}
  def release(bank), do: dispatch(:release, [bank])

  defp dispatch(fun, args) do
    case device() do
      {:ok, {module, handle}} -> apply(module, fun, [handle | args])
      {:error, reason} -> {:error, reason}
    end
  end
end
