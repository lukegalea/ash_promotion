defmodule AshPromotion.Kind.Bitstream do
  @moduledoc """
  The bitstream decoder (W6d): a `bitstream` artifact is the fabric image
  itself — the `.rbf` whose SHA-256 is the artifact's `content_hash` — not a
  table image. `prepare/2` reads the file named by `locator["path"]` (or in
  `ASH_PROMOTION_BITSTREAM_DIR`), checks its hash against the artifact and
  records the device generation it was prepared under.

  `activate/2` loads the fabric through the configured loader:
    * `"attended"` (the only loader this programme uses on the MiSTer): prints
      the exact `echo "load_core <path>" > /dev/MiSTer_cmd` line for a person
      to run — the adapter never opens `/dev/MiSTer_cmd` — and waits for the
      bridge's generation to change (deadline `decoder_opts["deadline_ms"]`,
      default ten minutes);
    * `"fpga_manager"` (only for a DE10-Nano not running Main): writes the
      path to `/sys/class/fpga_manager/fpga0/firmware` and polls the state to
      `operating`.
  A completion from another generation is the slot's drift signal
  (`{:stale_generation, gen}` in the Fpga decoder), never retried.

  When `decoder_opts["image"]` carries a base64 wire-v1 table image,
  `evaluate/3` answers through the Fpga decoder on the same device; without
  one a bitstream candidate answers nothing (`:unknown`, I9).
  """
  @behaviour AshPromotion.Kind

  alias AshPromotion.Device
  alias AshPromotion.Kind.Fpga

  @impl true
  def kind, do: :bitstream

  @impl true
  def prepare(candidate, _ctx) do
    artifact = candidate.artifact || %{}
    locator = artifact["locator"] || %{}
    decoder_opts = candidate.decoder_opts || %{}
    path = path_of(locator)

    cond do
      is_nil(path) ->
        {:error, {:artifact_missing_locator, "path"}}

      true ->
        with {:ok, binary} <- read(path),
             hash = sha256(binary),
             :ok <- check_hash(artifact, hash),
             %{generation: generation} <- Device.status() do
          {:ok,
           %{
             binary: binary,
             path: path,
             hash: hash,
             generation: generation,
             loader: loader_of(decoder_opts),
             fpga: maybe_prepare_image(candidate)
           }}
        end
    end
  end

  @doc "What `prepare/2` actually loaded, as a digest (the bitstream's content hash)."
  @spec prepared_digest(term(), map()) :: String.t() | nil
  def prepared_digest(%{hash: hash}, _ctx), do: hash
  def prepared_digest(_, _ctx), do: nil

  @impl true
  def evaluate(%{fpga: nil}, _packet, _ctx), do: :unknown

  def evaluate(%{fpga: fpga}, packet, ctx), do: Fpga.evaluate(fpga, packet, ctx)

  @impl true
  def agree?(value, other, _ctx), do: value == other

  @impl true
  def activate(prepared, ctx) do
    loader = effective_loader(prepared, ctx)

    case loader do
      "attended" ->
        IO.puts(~s(attended load: echo "load_core #{prepared.path}" > /dev/MiSTer_cmd))
        wait_generation(prepared.generation, deadline(ctx))

      "fpga_manager" ->
        fpga_manager(prepared, ctx)

      other ->
        {:error, {:unknown_loader, other}}
    end
  end

  @impl true
  def references(_prepared, _ctx), do: 0

  @impl true
  def release(_prepared, _ctx), do: :ok

  @impl true
  def live_shadow?, do: false

  # --- internals -------------------------------------------------------------

  defp path_of(locator) do
    cond do
      is_binary(locator["path"]) ->
        locator["path"]

      dir = System.get_env("ASH_PROMOTION_BITSTREAM_DIR") ->
        Path.join(dir, List.first(locator["path"] || []) || "")

      true ->
        nil
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, binary} -> {:ok, binary}
      {:error, reason} -> {:error, {:bitstream_unreadable, reason}}
    end
  end

  defp sha256(binary), do: :crypto.hash(:sha256, binary) |> Base.encode16(case: :lower)

  defp check_hash(artifact, hash) do
    if hash == artifact["content_hash"] do
      :ok
    else
      {:error, {:prepared_hash_mismatch, artifact["content_hash"], hash}}
    end
  end

  defp loader_of(decoder_opts), do: Map.get(decoder_opts, "loader") || "attended"

  defp effective_loader(prepared, ctx) do
    opts = ctx[:decoder_opts] || %{}
    Map.get(opts, "loader") || prepared.loader
  end

  defp maybe_prepare_image(candidate) do
    decoder_opts = candidate.decoder_opts || %{}

    case decoder_opts["image"] do
      nil ->
        nil

      _b64 ->
        case Fpga.prepare(candidate, %{}) do
          {:ok, prepared} -> prepared
          {:error, _} -> nil
        end
    end
  end

  defp deadline(ctx) do
    ms = (ctx[:decoder_opts] || %{})["deadline_ms"] || 600_000
    System.monotonic_time(:millisecond) + ms
  end

  defp wait_generation(generation, deadline) do
    case Device.status() do
      %{generation: g} when g != generation ->
        :ok

      _other ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, {:attended_timeout, generation}}
        else
          Process.sleep(250)
          wait_generation(generation, deadline)
        end
    end
  end

  defp fpga_manager(prepared, ctx) do
    opts = ctx[:decoder_opts] || %{}
    firmware = Map.get(opts, "firmware", "/sys/class/fpga_manager/fpga0/firmware")
    state_file = Map.get(opts, "state", "/sys/class/fpga_manager/fpga0/state")

    with :ok <- File.write(firmware, prepared.path),
         :ok <- wait_operating(state_file, deadline(ctx)) do
      :ok
    end
  end

  defp wait_operating(state_file, deadline) do
    case File.read(state_file) do
      {:ok, "operating" <> _} ->
        :ok

      other ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, {:fpga_manager_timeout, other}}
        else
          Process.sleep(250)
          wait_operating(state_file, deadline)
        end
    end
  end
end
