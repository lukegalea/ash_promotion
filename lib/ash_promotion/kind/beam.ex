defmodule AshPromotion.Kind.Beam do
  @moduledoc """
  The BEAM-code decoder: stateless function seams, shadowed by replay in a
  peer VM, cut over by `:code.load_binary/3` — never `:code.purge/1`.

  The artifact names one module and its entry function:
  `%{"type" => "module", "key" => "MyApp.Route", "version" => git_sha,
  "content_hash" => beam_md5_hex, "locator" => %{"repo" => ..., "ref" => ...,
  "path" => "lib/my_app/route.ex", "module" => "MyApp.Route",
  "function" => "route", "arity" => 1}}` with `needs: []` — the decoder
  touches nothing but the runtime. The locator names the module explicitly:
  a module file's snake_case name loses the prefix (`MyApp.Route` lives in
  `route.ex`), so the module is artifact data like everything else. `arity`
  is 1 — this adapter's shape is one payload-in seam; anything else is
  refused at prepare, never remembered broken.

  A candidate's code never displaces current in the host VM before its
  promotion. `prepare/2` asks the host builder (`AshPromotion.Kind.Beam.
  Builder`, `config :ash_promotion, beam_builder: Module`) for a `:peer`
  node booted from a build of the artifact's `ref`, verifies the module is
  loaded there and that its md5 (`:code.get_object_code/1` → `:crypto.
  hash/2`) equals the artifact's content hash, and refuses a module that
  implements `code_change/3` — stateful upgrades are outside this adapter;
  what it vouches for is a stateless function seam.

  `evaluate/3` answers from the peer (`:erpc.call/5`): the module's own
  `:unknown` passes through untouched (I9) and a dead peer is
  `{:error, :peer_down}`, never a crash. `activate/2` pulls the beam bytes
  from the peer, retains them in the `AshPromotion.Kind.Beam.Binaries` table
  (a host's rollback reloads from there without a peer), and loads them into
  this VM with `:code.load_binary/3`. The slot's own I7 validation refuses a
  second promote while a retired candidate is unreleased — the two-version
  rule this adapter must never cross. The load guard here is the last line,
  not a duplicate: once the bytes are in, old code that a lingering process
  still holds is refused `{:error, :old_code_held}`. `:code.module_status/1`
  cannot be that detector — it only compares the loaded code against an
  object file on disk (`not_loaded | loaded | modified | removed`, verified
  against OTP 27's source), so the guard uses `:code.soft_purge/1` itself:
  it removes old code when nothing holds it and reports `false` when
  something does. A refused promote leaves two versions; the retry after the
  lingers end is clean.

  `references/2` counts processes whose stack or heap still references the
  module's code (`:erlang.check_process_code/3` with `allow_gc: false`);
  `release/2` is `:code.soft_purge/1` — `{:error, :in_flight}` while a
  process lingers, `:code.purge/1` never. `live_shadow?/0` is false: the
  shadow for this kind is the replay in the peer.
  """

  @behaviour AshPromotion.Kind

  alias AshPromotion.Info
  alias AshPromotion.Kind.Beam.Binaries

  @impl true
  def kind, do: :beam

  @impl true
  def prepare(candidate, ctx) do
    locator = (candidate.artifact || %{})["locator"] || %{}

    cond do
      missing?(locator) ->
        {:error, {:artifact_missing_locator, "module/function/arity"}}

      locator["arity"] != 1 ->
        {:error, {:bad_arity, locator["arity"]}}

      true ->
        with {:ok, builder} <- builder(),
             {:ok, mod} <- module(locator["module"]),
             {:ok, %{node: node, dir: dir}} <- builder.build(candidate, ctx) do
          prepare_loaded(node, dir, mod, locator, candidate)
        end
    end
  end

  defp missing?(locator),
    do: is_nil(locator["module"]) or is_nil(locator["function"]) or is_nil(locator["arity"])

  defp prepare_loaded(node, dir, mod, locator, candidate) do
    with :ok <- loaded?(node, mod),
         :ok <- stateless?(node, mod),
         {:ok, source_path, binary} <- object_code(node, mod),
         hash = md5(binary),
         :ok <- prepared_hash_matches(candidate, hash) do
      {:ok,
       %{
         node: node,
         dir: dir,
         mod: mod,
         function: function(locator["function"]),
         arity: locator["arity"],
         hash: hash,
         source_path: path(source_path)
       }}
    end
  end

  # The builder is host wiring, not artifact data — the same trust level as
  # the decoder attribute; unset means no Beam candidate can be prepared.
  # The behaviour takes no options, so a {module, opts} tuple is refused too.
  defp builder do
    case Info.beam_builder() do
      {:ok, builder} when is_atom(builder) -> {:ok, builder}
      _ -> {:error, :beam_builder_not_configured}
    end
  end

  # A dotted module string: `Module.concat` builds the module atom (artifact
  # data is host-written, the same trust level as `decoder_opts`).
  defp module(name) when is_binary(name) do
    {:ok, Module.concat(String.split(name, "."))}
  rescue
    ArgumentError -> {:error, {:bad_module, name}}
  end

  defp loaded?(node, mod) do
    with_peer(fn ->
      case :rpc.call(node, :code, :is_loaded, [mod]) do
        # :code.is_loaded/1 reports {:file, loaded_from} when loaded — the
        # file it was loaded from, [] for in-memory code — and false when not.
        {:file, _loaded_from} -> :ok
        false -> {:error, {:module_not_loaded, mod}}
        {:badrpc, reason} -> {:error, {:badrpc, reason}}
      end
    end)
  end

  # A function name is remote data; the atom exists on the peer even when
  # nothing on this node has said it yet.
  defp function(name) when is_binary(name), do: String.to_atom(name)
  defp function(name) when is_atom(name), do: name

  # What this adapter vouches for is a stateless function seam: a module that
  # upgrades itself through code_change/3 carries process state this adapter
  # cannot preserve, so it is refused at prepare, never remembered broken.
  defp stateless?(node, mod) do
    with_peer(fn ->
      case :rpc.call(node, :erlang, :function_exported, [mod, :code_change, 3]) do
        true -> {:error, {:stateful_module, mod}}
        false -> :ok
        {:badrpc, reason} -> {:error, {:badrpc, reason}}
      end
    end)
  end

  # `:code.get_object_code/1` returns `{Module, Binary, Filename}` — no :ok
  # tag — or `error`, and it resolves the object file through the PEER's code
  # path, not the loaded filename: the builder boots the peer with the build's
  # beam directory on it (verified against OTP 27's source).
  defp object_code(node, mod) do
    with_peer(fn ->
      case :rpc.call(node, :code, :get_object_code, [mod]) do
        {^mod, binary, source_path} when is_binary(binary) ->
          {:ok, source_path, binary}

        :error ->
          {:error, {:object_code_missing, mod}}

        {:badrpc, reason} ->
          {:error, {:badrpc, reason}}
      end
    end)
  end

  defp prepared_hash_matches(candidate, hash) do
    expected = candidate.artifact["content_hash"]

    if hash == expected,
      do: :ok,
      else: {:error, {:prepared_hash_mismatch, expected, hash}}
  end

  @doc "What `prepare/2` actually loaded, as a digest (the peer module's md5)."
  @spec prepared_digest(term(), map()) :: String.t() | nil
  def prepared_digest(%{hash: hash}, _ctx) when is_binary(hash), do: hash
  def prepared_digest(_, _ctx), do: nil

  @impl true
  def evaluate(prepared, packet, _ctx) do
    with_peer(fn ->
      case :erpc.call(prepared.node, prepared.mod, prepared.function, [packet.payload]) do
        :unknown -> :unknown
        value -> {:ok, value}
      end
    end)
  end

  @impl true
  def agree?(value, other, _ctx), do: value == other

  @impl true
  def activate(prepared, _ctx) do
    with {:ok, source_path, binary} <- object_code(prepared.node, prepared.mod),
         hash = md5(binary),
         :ok <- fetched_hash_matches(prepared, hash),
         :ok <- retain(prepared, hash, binary, source_path),
         :ok <- load(prepared.mod, source_path, binary) do
      fresh_or_refuse(prepared.mod)
    end
  end

  # The bytes activate pulls must be the bytes prepare verified: a peer that
  # moved on since prepare serves a different md5, and the promotion is
  # refused — evidence keyed to hashes, never widened (I3).
  defp fetched_hash_matches(prepared, hash) do
    if hash == prepared.hash,
      do: :ok,
      else: {:error, {:prepared_hash_mismatch, prepared.hash, hash}}
  end

  defp retain(prepared, hash, binary, source_path) do
    Binaries.insert(prepared.mod, hash, binary, path(source_path))
    :ok
  end

  defp load(mod, source_path, binary) do
    case :code.load_binary(mod, String.to_charlist(path(source_path)), binary) do
      {:module, ^mod} -> :ok
      {:error, reason} -> {:error, {:load_failed, reason}}
    end
  end

  # The last line of the two-version rule after the slot's own I7. Verified
  # against OTP 27's source: `:code.module_status/1` compares the loaded code
  # against an object file on disk and cannot see old code, so the detector
  # is `:code.soft_purge/1` — it removes the old code when nothing holds it
  # and reports false when something does. `:code.purge/1` is never called.
  defp fresh_or_refuse(mod) do
    if :code.soft_purge(mod), do: :ok, else: {:error, :old_code_held}
  end

  @impl true
  def references(prepared, _ctx) do
    Process.list()
    |> Enum.count(fn pid ->
      :erlang.check_process_code(pid, prepared.mod, allow_gc: false)
    end)
  end

  @impl true
  def release(prepared, _ctx) do
    if :code.soft_purge(prepared.mod), do: :ok, else: {:error, :in_flight}
  end

  @impl true
  def live_shadow?, do: false

  # --- internals ---------------------------------------------------------------

  # Every cross-node dispatch maps a dead peer to a refusal: a peer the
  # builder booted may have stopped, and the answer is `{:error, :peer_down}`
  # (or a tagged signal), never a crash.
  @spec with_peer((-> term())) :: term() | {:error, term()}
  defp with_peer(fun) do
    fun.()
  rescue
    e ->
      # OTP 27's erpc raises the signal wrapped in %ErlangError{original: ...};
      # any other exception (ours or the builder's) formats as an error.
      # `rescue e in ErlangError` cannot be the discriminator: on this Elixir
      # it also binds plain OTP exceptions, whose struct carries no :original.
      case Map.get(e, :original, :not_wrapped) do
        {:erpc, :noconnection} -> {:error, :peer_down}
        {:erpc, reason} -> {:error, {:peer_signal, reason}}
        _ -> {:error, Exception.format(:error, e)}
      end
  catch
    # older OTPs throw the signal; keep the mapping portable
    :exit, {:signal, :noconnection} -> {:error, :peer_down}
    :exit, reason -> {:error, {:peer_exit, reason}}
    kind, reason -> {:error, {kind, reason}}
  end

  defp md5(binary), do: Base.encode16(:crypto.hash(:md5, binary), case: :lower)

  # Peer paths arrive as OTP charlists; the receipt keeps strings and the
  # load boundary converts back.
  defp path(path) when is_list(path), do: List.to_string(path)
  defp path(path) when is_binary(path), do: path
end
