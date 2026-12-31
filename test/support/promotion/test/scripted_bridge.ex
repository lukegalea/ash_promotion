defmodule Promotion.Test.ScriptedBridge do
  @moduledoc """
  A gen_tcp server on 127.0.0.1 that speaks the bridge daemon's line-JSON
  protocol from a canned script — the loopback double the
  `AshPromotion.Device.Bridge` tests run against (no real network, no board,
  no Go binary required).

  The default script implements the daemon semantics over the *same*
  `AshPromotion.Fpga.Wire` the board runs: `load` decodes the base64 image
  per bank (a malformed one refuses with `bad_image`, as the fabric's atomic
  commit refusal does), `eval` answers through `Wire.eval_image` (an empty
  bank answers the refused status 2 and counts a drop, exactly the Sim), and
  `activate` bumps the epoch only on a loaded bank. So the Bridge backend is
  proven byte-for-byte against the encoder the board runs.

  Overrides stage the fault scenarios:

    * `refuse: %{cmd => error_string}` — that command answers `ok:false`
      with the given code (the daemon-side in-flight release refusal);
    * `drop_on: [cmd]` — the socket closes before answering (connection
      loss → `{:error, :bridge_down}`);
    * `garbage_on: [cmd]` — a non-JSON line goes out instead (protocol
      corruption, distinct from a dead link).

  Each accepted connection is a fresh daemon boot: its own banks, epoch,
  tick and a new generation — restarting the double on the same port is
  exactly the daemon restart a real bring-up does, and the generation change
  is the drift signal.

  The listener owns nothing but loopback: `:inet.port/1` picks a free port,
  tests address it through `port/1`.
  """

  use GenServer

  alias AshPromotion.Fpga.Wire

  defstruct [:listen, :port, :opts]
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    start_on(:zero, opts)
  end

  @doc """
  Starts the double on an explicit port — the daemon-reboot scenario: the
  backend reconnects to the same address and finds a new generation.
  """
  @spec start_on(:zero | :inet.port_number(), keyword()) :: GenServer.on_start()
  def start_on(port, opts \\ [])

  def start_on(:zero, opts), do: GenServer.start_link(__MODULE__, {:zero, opts})
  def start_on(port, opts), do: GenServer.start_link(__MODULE__, {:fixed, port, opts})

  @doc "The loopback port the double listens on."
  @spec port(GenServer.server()) :: :inet.port_number()
  def port(server), do: GenServer.call(server, :port)

  # --- GenServer -------------------------------------------------------------

  @impl GenServer
  def init({:zero, opts}) do
    {:ok, listen} =
      :gen_tcp.listen(0,
        mode: :binary,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1},
        backlog: 3
      )

    boot(listen, opts)
  end

  def init({:fixed, port, opts}) do
    {:ok, listen} =
      :gen_tcp.listen(port,
        mode: :binary,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1},
        backlog: 3
      )

    boot(listen, opts)
  end

  defp boot(listen, opts) do
    {:ok, port} = :inet.port(listen)
    parent = self()
    {:ok, _} = Task.start_link(fn -> accept_loop(parent, listen) end)
    {:ok, %__MODULE__{listen: listen, port: port, opts: opts}}
  end

  @impl GenServer
  def handle_call(:port, _from, st), do: {:reply, st.port, st}

  @impl GenServer
  def handle_info({:scripted_accept, sock}, st) do
    {:ok, _} = Task.start_link(fn -> conn_loop(sock, st.opts) end)
    {:noreply, st}
  end

  defp accept_loop(parent, listen) do
    case :gen_tcp.accept(listen) do
      {:ok, sock} ->
        send(parent, {:scripted_accept, sock})
        accept_loop(parent, listen)

      {:error, _} ->
        :ok
    end
  end

  # --- one connection = one daemon boot -----------------------------------------

  defp conn_loop(sock, opts) do
    state = %{
      banks: %{0 => nil, 1 => nil},
      epoch: 0,
      tick: 0,
      dropped: 0,
      generation:
        "scripted-" <> Integer.to_string(:erlang.unique_integer([:positive, :monotonic])),
      in_flight: %{0 => 0, 1 => 0}
    }

    loop(sock, opts, state)
  end

  defp loop(sock, opts, state) do
    case recv_line(sock, "") do
      {:ok, line} ->
        case handle_line(line, opts, state) do
          {:reply, data, state2} ->
            :gen_tcp.send(sock, data)
            loop(sock, opts, state2)

          {:garbage, state2} ->
            :gen_tcp.send(sock, "this is not json\n")
            loop(sock, opts, state2)

          :close ->
            :gen_tcp.close(sock)
        end

      {:error, _} ->
        :gen_tcp.close(sock)
    end
  end

  defp recv_line(sock, acc) do
    case :gen_tcp.recv(sock, 0, 15_000) do
      {:ok, chunk} ->
        case :binary.split(acc <> chunk, "\n") do
          [line, _rest] -> {:ok, line}
          [_partial] -> recv_line(sock, acc <> chunk)
        end

      {:error, _} = err ->
        err
    end
  end

  # --- the canned script ---------------------------------------------------------

  defp handle_line(line, opts, state) do
    case Jason.decode(line) do
      {:ok, req} ->
        cmd = req["cmd"]

        cond do
          cmd in Keyword.get(opts, :drop_on, []) ->
            :close

          cmd in Keyword.get(opts, :garbage_on, []) ->
            {:garbage, state}

          Map.has_key?(Keyword.get(opts, :refuse, %{}), cmd) ->
            code = Keyword.fetch!(opts, :refuse) |> Map.fetch!(cmd)
            {:reply, encode(req, refused(state, code)), state}

          true ->
            dispatch(req, state)
        end

      :error ->
        {:reply, encode(%{"id" => 0}, refused(state, "bad_request")), state}
    end
  end

  defp dispatch(req, state) do
    {reply, state2} =
      case req["cmd"] do
        "hello" ->
          {accepted(state), state}

        "status" ->
          {accepted(state)
           |> Map.merge(%{
             "dropped" => state.dropped,
             "in_flight" => [state.in_flight[0], state.in_flight[1]]
           }), state}

        "load" ->
          load(req, state)

        "eval" ->
          eval(req, state)

        "activate" ->
          activate(req, state)

        "release" ->
          release(req, state)

        _other ->
          {refused(state, "bad_request"), state}
      end

    {:reply, encode(req, reply), state2}
  end

  defp load(req, state) do
    bank = req["bank"]

    cond do
      bad_bank?(bank) -> {refused(state, "bad_bank"), state}
      state.in_flight[bank] > 0 -> {refused(state, "in_flight"), state}
      true -> load_image(req, state, bank)
    end
  end

  defp load_image(req, state, bank) do
    with {:ok, bytes} <- decode_image(req["image"]),
         {:ok, parsed} <- Wire.decode_image(bytes) do
      {accepted(state), %{state | banks: Map.put(state.banks, bank, parsed)}}
    else
      _ -> {refused(state, "bad_image"), state}
    end
  end

  defp decode_image(raw) when is_binary(raw), do: Base.decode64(raw)
  defp decode_image(_raw), do: :error

  defp eval(req, state) do
    bank = req["bank"]

    cond do
      bad_bank?(bank) -> {refused(state, "bad_bank"), state}
      bad_words?(req["packet"]) -> {refused(state, "bad_packet"), state}
      true -> eval_words(req, state, bank)
    end
  end

  defp bad_words?(words), do: not is_list(words) or words == [] or length(words) > 16

  defp eval_words(req, state, bank) do
    case Map.get(state.banks, bank) do
      nil -> eval_refused(state)
      image -> eval_answer(state, image, req["packet"])
    end
  end

  # an empty bank answers the refused status and counts a drop, like the Sim
  defp eval_refused(state) do
    tick = state.tick + 1
    state2 = %{state | tick: tick, dropped: state.dropped + 1}

    {accepted(state2) |> Map.merge(%{"status" => 2, "value" => 0, "tick" => tick}), state2}
  end

  defp eval_answer(state, image, words) do
    case Wire.eval_image(image, words) do
      {:ok, status, value} ->
        tick = state.tick + 1
        state2 = %{state | tick: tick}

        {accepted(state2) |> Map.merge(%{"status" => status, "value" => value, "tick" => tick}),
         state2}

      {:error, _} ->
        {refused(state, "bad_packet"), state}
    end
  end

  defp activate(req, state) do
    bank = req["bank"]

    cond do
      bad_bank?(bank) ->
        {refused(state, "bad_bank"), state}

      is_nil(Map.get(state.banks, bank)) ->
        {refused(state, "bank_not_loaded"), state}

      true ->
        epoch = state.epoch + 1
        state2 = %{state | epoch: epoch}

        {accepted(state2) |> Map.put("epoch", epoch), state2}
    end
  end

  defp release(req, state) do
    bank = req["bank"]

    cond do
      bad_bank?(bank) ->
        {refused(state, "bad_bank"), state}

      state.in_flight[bank] > 0 ->
        {refused(state, "in_flight"), state}

      true ->
        {accepted(state), %{state | banks: Map.put(state.banks, bank, nil)}}
    end
  end

  # --- reply shells ----------------------------------------------------------

  defp accepted(state),
    do: %{
      "ok" => true,
      "generation" => state.generation,
      "epoch" => state.epoch,
      "tick" => state.tick
    }

  defp refused(state, code),
    do: %{
      "ok" => false,
      "error" => code,
      "generation" => state.generation,
      "epoch" => state.epoch,
      "tick" => state.tick
    }

  defp encode(req, reply), do: Jason.encode!(Map.put(reply, "id", req["id"])) <> "\n"

  defp bad_bank?(bank), do: not (bank == 0 or bank == 1)
end
