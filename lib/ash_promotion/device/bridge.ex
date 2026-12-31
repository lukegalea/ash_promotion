defmodule AshPromotion.Device.Bridge do
  @moduledoc """
  The board bridge backend (W6b): the `AshPromotion.Device` behaviour over
  TCP to `mister_bridge` (`bridge/` in this repository), the ARM-side daemon
  that mmaps the engine's registers on the DE10's HPS at the lightweight
  bridge window `0xFF200000`. One line-delimited-JSON round trip per device
  call; the protocol (`hello`, `load`, `eval`, `activate`, `status`,
  `release`; every response carries `id`, `ok`, `generation`, `epoch`,
  `tick`) is documented in `bridge/README.md` and spoken identically by the
  scripted daemon the tests run against (loopback only — `Promotion.Test.
  ScriptedBridge`).

  Mirror of `AshPromotion.Device.Sim`, register for register:

  * `init/1` opens the connection and greets — the hello's `generation`
    names one daemon boot; the string composes the fabric's GENERATION
    register with the daemon's boot id, so it also changes when the fabric
    changes under a surviving daemon (a core load rewinds the EPOCH, which
    the daemon observes). A completion from another generation is the drift
    the slot catches (`{:stale_generation, gen}` in the `Fpga` decoder),
    never retried.
  * in-flight accounting mirrors the Sim: one evaluation window per bank,
    held in `AshPromotion.Counters` (`enter/leave` around the round trip;
    `park/3` is the hook that keeps one observable, exactly the Sim's), and
    a bank refuses `load/3` and `release/2` while its window is open. The
    `status/1` map reports `max(local window, daemon's IN_FLIGHT register)`
    per bank — the register is the fabric's truth, the window is what is
    observable across the TCP round trip.
  * connection loss answers `{:error, :bridge_down}` and closes; the next
    call reconnects and re-greets, so a restarted daemon answers under a new
    generation. A line the protocol cannot parse is
    `{:error, {:bridge_protocol, reason}}` — distinct from a dead link.

  Configuration: `config :ash_promotion, device: {AshPromotion.Device.Bridge,
  url: "host:4317"}` (`ASH_PROMOTION_BRIDGE_URL` on the board bench). The
  daemon, not this backend, owns the registers on the board — and the daemon
  never touches `/dev/MiSTer_cmd`: loading a core is the owner's attended
  act, never an agent's.
  """

  @behaviour AshPromotion.Device

  alias AshPromotion.Counters

  defstruct [:socket, :host, :port, :generation, :epoch, :tick, :next_id]

  @impl AshPromotion.Device
  def init(opts) do
    url = Keyword.get(opts, :url, "127.0.0.1:4317")

    with {:ok, host, port} <- parse_url(url) do
      __MODULE__.Session.start_link(host, port)
    end
  end

  @impl AshPromotion.Device
  def capabilities do
    %{live_shadow?: true, banks: 2, max_rows: 256, tick_hz: 50_000_000}
  end

  @impl AshPromotion.Device
  def load(handle, bank, image) do
    with :ok <- bank_ok(bank),
         :ok <- in_flight_ok(bank),
         :ok <-
           GenServer.call(
             handle,
             {:device, "load", %{"bank" => bank, "image" => Base.encode64(image)}}
           ) do
      {:ok, handle}
    end
  end

  @impl AshPromotion.Device
  def evaluate(handle, bank, packet_words) do
    with :ok <- bank_ok(bank) do
      Counters.enter(key(bank))

      try do
        GenServer.call(handle, {:device, "eval", %{"bank" => bank, "packet" => packet_words}})
      after
        Counters.leave(key(bank))
      end
    end
  end

  @impl AshPromotion.Device
  def activate(handle, bank) do
    with :ok <- bank_ok(bank) do
      GenServer.call(handle, {:device, "activate", %{"bank" => bank}})
    end
  end

  @impl AshPromotion.Device
  def status(handle) do
    GenServer.call(handle, :status)
  end

  @impl AshPromotion.Device
  def release(handle, bank) do
    with :ok <- bank_ok(bank),
         :ok <- in_flight_ok(bank) do
      GenServer.call(handle, {:device, "release", %{"bank" => bank}})
    end
  end

  @doc """
  Holds one evaluation window open on `bank` while `fun/0` runs — the Sim's
  park, over the bridge: `in_flight` is observable from other processes for
  the duration, and the bank refuses `load/3` and `release/2` while held.
  Always releases, even when `fun/0` raises.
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

  # --- request mapping -------------------------------------------------------

  defp bank_ok(bank) when bank in [0, 1], do: :ok
  defp bank_ok(_other), do: {:error, :bad_bank}

  defp in_flight_ok(bank) do
    if Counters.in_flight(key(bank)) == 0 do
      :ok
    else
      {:error, :in_flight}
    end
  end

  defp key(bank), do: "bridge:" <> Integer.to_string(bank)

  defp parse_url(url) when is_binary(url) do
    case String.split(String.trim_trailing(url, "/"), ":", parts: 2) do
      [host, port] ->
        case Integer.parse(port) do
          {port, ""} when port > 0 -> {:ok, host, port}
          _ -> {:error, {:bad_url, url}}
        end

      _ ->
        {:error, {:bad_url, url}}
    end
  end

  defp parse_url(other), do: {:error, {:bad_url, other}}

  defmodule Session do
    @moduledoc false
    use GenServer

    alias AshPromotion.Counters

    @recv_timeout 10_000
    @connect_timeout 5_000

    def start_link(host, port) do
      GenServer.start_link(__MODULE__, {host, port})
    end

    @impl GenServer
    def init({host, port}) do
      case connect_and_greet(%{
             socket: nil,
             host: host,
             port: port,
             generation: nil,
             epoch: 0,
             tick: 0,
             next_id: 1
           }) do
        {:ok, st} -> {:ok, st}
        {:error, reason} -> {:stop, reason}
      end
    end

    @impl GenServer
    def handle_call(:status, _from, st) do
      case round_trip(st, "status", %{}) do
        {:ok, st2, resp} ->
          {:reply, status_map(resp), st2}

        {:error, reason} ->
          {:reply, {:error, reason}, %{st | socket: nil}}
      end
    end

    def handle_call({:park, bank}, _from, st) do
      Counters.enter(key(bank))
      {:reply, :ok, st}
    end

    def handle_call({:unpark, bank}, _from, st) do
      Counters.leave(key(bank))
      {:reply, :ok, st}
    end

    def handle_call({:device, cmd, extra}, _from, st) do
      case round_trip(st, cmd, extra) do
        {:ok, st2, resp} ->
          {:reply, extract(cmd, resp), st2}

        {:error, reason} ->
          {:reply, {:error, reason}, %{st | socket: nil}}
      end
    end

    # one round trip: reconnect (and re-greet) first when the socket died
    defp round_trip(%{socket: nil} = st, cmd, extra) do
      with {:ok, st2} <- connect_and_greet(st) do
        round_trip(st2, cmd, extra)
      end
    end

    defp round_trip(st, cmd, extra) do
      id = st.next_id
      body = Jason.encode!(Map.merge(%{"id" => id, "cmd" => cmd}, extra)) <> "\n"

      with :ok <- :gen_tcp.send(st.socket, body),
           {:ok, line} <- recv_line(st.socket, ""),
           {:ok, resp} <- decode_line(line, id) do
        {:ok, observe(%{st | next_id: id + 1}, resp), resp}
      else
        {:error, {:bridge_protocol, _}} = err ->
          close(st)
          err

        {:error, _reason} ->
          close(st)
          {:error, :bridge_down}
      end
    end

    defp connect_and_greet(st) do
      opts = [:binary, active: false, nodelay: true, packet: :raw]

      with {:ok, socket} <-
             :gen_tcp.connect(String.to_charlist(st.host), st.port, opts, @connect_timeout),
           greeting = %{st | socket: socket},
           {:ok, st2, resp} <- raw_request(greeting, "hello", %{}) do
        {:ok, observe(st2, resp)}
      else
        {:error, {:bridge_protocol, _}} = err ->
          close(st)
          err

        {:error, _reason} ->
          close(st)
          {:error, :bridge_down}
      end
    end

    defp raw_request(st, cmd, extra) do
      id = st.next_id
      body = Jason.encode!(Map.merge(%{"id" => id, "cmd" => cmd}, extra)) <> "\n"

      with :ok <- :gen_tcp.send(st.socket, body),
           {:ok, line} <- recv_line(st.socket, ""),
           {:ok, resp} <- decode_line(line, id) do
        {:ok, %{st | next_id: id + 1}, resp}
      end
    end

    defp observe(st, resp) do
      %{
        st
        | generation: resp["generation"],
          epoch: resp["epoch"],
          tick: resp["tick"]
      }
    end

    defp close(%{socket: nil}), do: :ok

    defp close(%{socket: socket}) do
      :gen_tcp.close(socket)
    end

    defp recv_line(socket, acc) do
      case :gen_tcp.recv(socket, 0, @recv_timeout) do
        {:ok, chunk} ->
          case :binary.split(acc <> chunk, "\n") do
            [line, _rest] -> {:ok, line}
            [_partial] -> recv_line(socket, acc <> chunk)
          end

        {:error, _} = err ->
          err
      end
    end

    defp decode_line(line, id) do
      case Jason.decode(line) do
        {:ok, resp} ->
          if resp["id"] == id do
            {:ok, resp}
          else
            {:error, {:bridge_protocol, "id mismatch: #{inspect(resp["id"])} for #{id}"}}
          end

        {:error, %Jason.DecodeError{} = err} ->
          {:error, {:bridge_protocol, Exception.message(err)}}
      end
    end

    # --- replies ---------------------------------------------------------------

    defp extract("hello", _resp), do: :ok

    defp extract("load", resp), do: ok_or_error(resp)

    defp extract("eval", resp) do
      case ok_or_error(resp) do
        :ok -> {:ok, resp["status"], resp["value"], resp["tick"]}
        error -> error
      end
    end

    defp extract("activate", resp) do
      case ok_or_error(resp) do
        :ok -> {:ok, resp["epoch"], resp["generation"]}
        error -> error
      end
    end

    defp extract("release", resp), do: ok_or_error(resp)

    defp ok_or_error(%{"ok" => true}), do: :ok
    defp ok_or_error(%{"ok" => false, "error" => "in_flight"}), do: {:error, :in_flight}

    defp ok_or_error(%{"ok" => false, "error" => "bank_not_loaded"}),
      do: {:error, :bank_not_loaded}

    defp ok_or_error(%{"ok" => false, "error" => "bad_bank"}), do: {:error, :bad_bank}

    defp ok_or_error(%{"ok" => false, "error" => code}) when is_binary(code),
      do: {:error, {:bridge_error, code}}

    defp status_map(resp) do
      case ok_or_error(resp) do
        :ok ->
          [n0, n1] = resp["in_flight"]

          %{
            epoch: resp["epoch"],
            in_flight: %{
              0 => max(Counters.in_flight(key(0)), n0),
              1 => max(Counters.in_flight(key(1)), n1)
            },
            dropped: resp["dropped"],
            generation: resp["generation"]
          }

        error ->
          error
      end
    end

    defp key(bank), do: "bridge:" <> Integer.to_string(bank)
  end
end
