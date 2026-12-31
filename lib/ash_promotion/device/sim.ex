defmodule AshPromotion.Device.Sim do
  @moduledoc """
  The simulated device: a pure Elixir double-banked engine over the *same*
  `AshPromotion.Fpga.Wire` encoder the RTL testbench and the board bridge
  read, so the software path exercises the bytes.

  Two banks; each holds one decoded image or nothing. `evaluate/3` runs the
  bank's image on the packed words and answers one completion; `activate/2`
  switches the device over and advances the epoch; `release/2` clears a bank
  at zero in flight. `generation` is `"sim-" <> boot id`: it changes only
  when the sim process is booted again, which is exactly the drift signal
  the device contract carries. The tick counter advances once per packet.

  The sim is synchronous — one `handle_call` at a time, no sleeps, no
  queues — so `in_flight` is observable only through `park/3`, the hook
  that holds one evaluation window open (the pipeline delay a real device
  has and a synchronous sim otherwise cannot show). Tests and the I6 purge
  drill use it; nothing in the serving path does.
  """

  @behaviour AshPromotion.Device

  alias AshPromotion.Fpga.Wire

  defstruct [:pid, :generation, :images, :epoch, :tick, :in_flight, :dropped]

  @impl AshPromotion.Device
  def init(_opts) do
    generation = "sim-" <> Integer.to_string(:erlang.unique_integer([:positive, :monotonic]))

    state = %__MODULE__{
      pid: nil,
      generation: generation,
      images: %{0 => nil, 1 => nil},
      epoch: 0,
      tick: 0,
      in_flight: %{0 => 0, 1 => 0},
      dropped: 0
    }

    GenServer.start_link(__MODULE__.Engine, state)
  end

  @impl AshPromotion.Device
  def capabilities do
    %{live_shadow?: true, banks: 2, max_rows: 65_535, tick_hz: nil}
  end

  @impl AshPromotion.Device
  def load(handle, bank, image) do
    GenServer.call(handle, {:load, bank, image})
  end

  @impl AshPromotion.Device
  def evaluate(handle, bank, packet_words) do
    GenServer.call(handle, {:evaluate, bank, packet_words})
  end

  @impl AshPromotion.Device
  def activate(handle, bank) do
    GenServer.call(handle, {:activate, bank})
  end

  @impl AshPromotion.Device
  def status(handle) do
    GenServer.call(handle, :status)
  end

  @impl AshPromotion.Device
  def release(handle, bank) do
    GenServer.call(handle, {:release, bank})
  end

  @doc """
  Holds one evaluation window open on `bank` while `fun/0` runs: `in_flight`
  is observable from other processes for the duration, and the bank refuses
  `load/3` and `release/2` while held. Always releases, even when `fun/0` raises.
  """
  @spec park(GenServer.server(), AshPromotion.Device.bank(), (-> term())) :: term()
  def park(handle, bank, fun) when is_function(fun, 0) do
    :ok = GenServer.call(handle, {:park, bank})

    try do
      fun.()
    after
      :ok = GenServer.call(handle, {:unpark, bank})
    end
  end

  # --- GenServer -------------------------------------------------------------

  defmodule Engine do
    @moduledoc false

    use GenServer

    alias AshPromotion.Fpga.Wire

    @impl GenServer
    def init(state), do: {:ok, %{state | pid: self()}}

    @impl GenServer
    def handle_call({:load, bank, image}, _from, state) do
      cond do
        bad_bank?(state, bank) ->
          {:reply, {:error, :bad_bank}, state}

        in_flight?(state, bank) ->
          {:reply, {:error, :in_flight}, state}

        true ->
          case Wire.decode_image(image) do
            {:ok, parsed} ->
              {:reply, {:ok, state.pid}, %{state | images: Map.put(state.images, bank, parsed)}}

            {:error, reason} ->
              {:reply, {:error, reason}, state}
          end
      end
    end

    def handle_call({:evaluate, bank, packet_words}, _from, state) do
      cond do
        bad_bank?(state, bank) ->
          {:reply, {:error, :bad_bank}, state}

        is_nil(Map.get(state.images, bank)) ->
          tick = state.tick + 1

          {:reply, {:ok, 2, 0, tick}, %{state | tick: tick, dropped: state.dropped + 1}}

        true ->
          tick = state.tick + 1

          case Wire.eval_image(Map.fetch!(state.images, bank), packet_words) do
            {:ok, status, value} ->
              {:reply, {:ok, status, value, tick}, %{state | tick: tick}}

            {:error, reason} ->
              {:reply, {:error, reason}, %{state | tick: tick}}
          end
      end
    end

    def handle_call({:activate, bank}, _from, state) do
      cond do
        bad_bank?(state, bank) ->
          {:reply, {:error, :bad_bank}, state}

        is_nil(Map.get(state.images, bank)) ->
          {:reply, {:error, :bank_not_loaded}, state}

        true ->
          epoch = state.epoch + 1
          {:reply, {:ok, epoch, state.generation}, %{state | epoch: epoch}}
      end
    end

    def handle_call(:status, _from, state) do
      {:reply,
       %{
         epoch: state.epoch,
         in_flight: state.in_flight,
         dropped: state.dropped,
         generation: state.generation
       }, state}
    end

    def handle_call({:release, bank}, _from, state) do
      cond do
        bad_bank?(state, bank) ->
          {:reply, {:error, :bad_bank}, state}

        in_flight?(state, bank) ->
          {:reply, {:error, :in_flight}, state}

        true ->
          {:reply, :ok, %{state | images: Map.put(state.images, bank, nil)}}
      end
    end

    def handle_call({:park, bank}, _from, state) do
      if bad_bank?(state, bank) do
        {:reply, {:error, :bad_bank}, state}
      else
        {:reply, :ok, bump_in_flight(state, bank, +1)}
      end
    end

    def handle_call({:unpark, bank}, _from, state) do
      {:reply, :ok, bump_in_flight(state, bank, -1)}
    end

    defp bad_bank?(state, bank), do: not is_map_key(state.images, bank)

    defp in_flight?(state, bank), do: Map.get(state.in_flight, bank, 0) > 0

    defp bump_in_flight(state, bank, delta),
      do: %{state | in_flight: Map.update!(state.in_flight, bank, fn n -> max(0, n + delta) end)}
  end
end
