defmodule Promotion.Test.Peers do
  @moduledoc """
  The scripted `AshPromotion.Kind.Beam.Builder`: boots a real `:peer` node
  and loads the fixture beam bytes the candidate's `ref` names into it —
  the peer's code path stays empty, exactly the image a host builder
  produces for a ref.

  Peer strategy, decided by what the gate host (docke, OTP 27 / Elixir
  1.20.3) actually does, every fact below probed there:

    * `:peer.start/1` demands a distributed caller and named options: with
      `{}` it refuses `:not_alive` outright (its `verify_args/1` requires a
      `name` key plus an alive caller), so the test VM distributes itself
      first.
    * Dynamic distribution works from `Node.start/2` with shortnames and a
      bare unique name; a shortnames node with an IP host part fails with
      `:nodistribution` ("Can't set short node name!"), so the name is bare.
      `epmd -daemon` runs best-effort first to keep a fresh machine
      deterministic.
    * With `name:` given, `:peer.start/1` returns `{:ok, pid, node}`.
    * Fixture sources are `.exs` (Mix compiles every `.ex` under
      test/support, and v1 and v2 define the same module twice) and are
      compiled to beam bytes with `Code.compile_file/2` into a tmp dir —
      `Kernel.ParallelCompiler.compile/2` modules loaded from memory have
      no retrievable object code (`:code.get_object_code/1` returns
      `:error`), while a file-compiled module hands back its bytes.

  Peers are cached per ref — `prepare/2` runs on every pointer refresh, and
  one peer per version keeps an ask cheap.
  """

  @behaviour AshPromotion.Kind.Beam.Builder

  @fixture_dir Path.expand("beam_fixture", __DIR__)

  @fixtures %{
    "v1" => "route_v1.exs",
    "v2" => "route_v2.exs",
    "stateful_v1" => "route_stateful.exs"
  }

  @impl true
  def build(candidate, _ctx) do
    ref = candidate.artifact["locator"]["ref"]

    case Map.fetch(@fixtures, ref) do
      {:ok, file} -> peer(ref, file)
      :error -> {:error, {:unknown_fixture_ref, ref}}
    end
  end

  @doc "The md5 of a fixture's beam bytes — the content hash the artifacts carry."
  @spec md5!(String.t()) :: String.t()
  def md5!(ref) do
    {_mod, beam, _path} = fixture(ref)
    Base.encode16(:crypto.hash(:md5, beam), case: :lower)
  end

  @doc "Stops the peer booted for `ref` (the dead-peer test needs one)."
  @spec stop(String.t()) :: :ok
  def stop(ref) do
    case :persistent_term.get(key(ref), nil) do
      {pid, _node} ->
        :peer.stop(pid)
        :persistent_term.erase(key(ref))
        :ok

      nil ->
        :ok
    end
  end

  @doc "Stops every peer this module booted."
  @spec stop_all() :: :ok
  def stop_all do
    :persistent_term.get()
    |> Enum.each(fn
      {{__MODULE__, ref}, {pid, _node}} when is_atom(ref) and is_pid(pid) ->
        :peer.stop(pid)
        :persistent_term.erase({__MODULE__, ref})

      _ ->
        :ok
    end)
  end

  # --- internals ---------------------------------------------------------------

  defp peer(ref, _file) do
    case :persistent_term.get(key(ref), nil) do
      {pid, node} ->
        if Process.alive?(pid) do
          {:ok, %{node: node, dir: build_dir()}}
        else
          :persistent_term.erase(key(ref))
          boot(ref)
        end

      nil ->
        boot(ref)
    end
  end

  defp boot(ref) do
    ensure_distribution()
    register_cleanup()
    {mod, beam, beam_path} = fixture(ref)

    # The beam goes to a real file: `:code.get_object_code/1` on the peer
    # reads the object file the module was loaded from, and a path label
    # with no file behind it returns :error. A host builder produces a real
    # build dir the same way.
    File.write!(beam_path, beam)

    name = String.to_atom("peer_#{ref}_#{System.unique_integer([:positive])}")

    # The build dir goes on the peer's code path: get_object_code resolves
    # the object file through it, not through the loaded filename.
    case :peer.start(%{
           name: name,
           args: [~c"-pa", String.to_charlist(Path.dirname(beam_path))]
         }) do
      {:ok, pid, node} ->
        case :rpc.call(node, :code, :load_binary, [mod, String.to_charlist(beam_path), beam]) do
          {:module, ^mod} ->
            :persistent_term.put(key(ref), {pid, node})
            {:ok, %{node: node, dir: build_dir()}}

          {:error, reason} ->
            :peer.stop(pid)
            {:error, {:peer_load_failed, mod, reason}}
        end

      {:error, reason} ->
        {:error, {:peer_boot_failed, reason}}
    end
  end

  defp fixture(ref) do
    file = Map.fetch!(@fixtures, ref)

    case :persistent_term.get({__MODULE__, :fixture, ref}, nil) do
      {mod, beam} ->
        {mod, beam, beam_path(file)}

      nil ->
        source = Path.join(@fixture_dir, file)

        [{mod, beam}] = Code.compile_file(source, build_dir())
        :persistent_term.put({__MODULE__, :fixture, ref}, {mod, beam})
        {mod, beam, beam_path(file)}
    end
  end

  defp beam_path(file), do: Path.join(build_dir(), Path.basename(file, ".exs") <> ".beam")

  defp build_dir do
    dir = Path.join(System.tmp_dir!(), "ash_promotion_beams")
    File.mkdir_p!(dir)
    dir
  end

  defp ensure_distribution do
    if not Node.alive?() do
      if System.find_executable("epmd"), do: System.cmd("epmd", ["-daemon"])

      Process.sleep(100)

      name =
        String.to_atom("ap_promotion_test_#{System.unique_integer([:positive])}")

      {:ok, _} = Node.start(name, :shortnames)
    end

    :ok
  end

  defp register_cleanup do
    unless :persistent_term.get({__MODULE__, :cleanup_registered}, false) do
      System.at_exit(fn _status -> stop_all() end)
      :persistent_term.put({__MODULE__, :cleanup_registered}, true)
    end
  end

  defp key(ref), do: {__MODULE__, ref}
end
