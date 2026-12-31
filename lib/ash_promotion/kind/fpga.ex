defmodule AshPromotion.Kind.Fpga do
  @moduledoc """
  The FPGA decoder: a `table_image` artifact whose locator carries the wire
  v1 image bytes (`locator.image`, base64) and the rule-set bundle it was
  lowered from (`locator.of_rule_set`) — same bundle, same answers, different
  fabric.

  `prepare/2` decodes the image (a malformed image is refused, never
  remembered broken), demands its SHA-256 equal the artifact's content hash,
  checks the outcome table against `decoder_opts["outcome_codes"]` when the
  decoder pins codes, and records the device's current generation.

  `evaluate/3` packs the packet through `AshPromotion.Fpga.Wire`, asks the
  configured device (`AshPromotion.Device`; default the double-banked
  `AshPromotion.Device.Sim`, bank from `decoder_opts["bank"]`, default 0) and
  maps the answer: `0` → the image's outcome table entry, through the same
  `outcome_map` discipline as the Rule decoder; `1` → `:unknown` (I9); `2` →
  `{:error, :refused_by_device}`. A device whose generation is not the one the
  candidate was prepared under has changed fabric between prepare and answer:
  refused `{:error, {:stale_generation, gen}}`, never retried.

  `activate/2` switches the device over to the candidate's bank (the device
  epoch is the device's business; the slot records the receipt at promote);
  a device that came back under a different generation refused the
  activation — a load that raced a reboot is drift, never silently served.
  `references/2` is that bank's in-flight count; `release/2` is the device's
  soft purge, refused `{:error, :in_flight}` while completions are
  outstanding.
  """

  @behaviour AshPromotion.Kind

  alias AshPromotion.Device
  alias AshPromotion.Fpga.Image
  alias AshPromotion.Fpga.Wire
  alias AshPromotion.Kind.Outcome

  @impl true
  def kind, do: :fpga

  @impl true
  def prepare(candidate, _ctx) do
    artifact = candidate.artifact

    if is_nil(artifact["locator"]["image"]) do
      {:error, {:artifact_missing_locator, "image"}}
    else
      prepare_image(artifact, candidate.decoder_opts)
    end
  end

  defp prepare_image(artifact, decoder_opts) do
    with {:ok, image} <- Base.decode64(artifact["locator"]["image"]),
         hash = Image.sha256(image),
         {:ok, parsed} <- Wire.decode_image(image),
         :ok <- check_hash(artifact, hash),
         :ok <- check_outcome_codes(parsed, decoder_opts),
         %{generation: generation} <- Device.status() do
      {:ok,
       %{
         image: image,
         parsed: parsed,
         hash: hash,
         bank: bank_of(decoder_opts),
         generation: generation
       }}
    else
      :error -> {:error, {:artifact_bad_locator, "image_not_base64"}}
      {:error, _} = error -> error
    end
  end

  defp check_hash(artifact, hash) do
    if hash == artifact["content_hash"] do
      :ok
    else
      {:error, {:prepared_hash_mismatch, artifact["content_hash"], hash}}
    end
  end

  @doc "What `prepare/2` actually loaded, as a digest (the image's content hash)."
  @spec prepared_digest(term(), map()) :: String.t() | nil
  def prepared_digest(%{hash: hash}, _ctx), do: hash
  def prepared_digest(_, _ctx), do: nil

  @impl true
  def evaluate(prepared, packet, ctx) do
    decoder_opts = ctx[:decoder_opts] || %{}
    outcome_map = Map.get(decoder_opts, "outcome_map") || %{}

    with %{generation: generation} <- Device.status(),
         {:ok, words} <- Wire.encode_packet(prepared.parsed, packet.payload),
         {:ok, status, value, _tick} <- Device.evaluate(prepared.bank, words) do
      if generation == prepared.generation do
        answer(status, value, prepared.parsed, outcome_map)
      else
        {:error, {:stale_generation, generation}}
      end
    end
  end

  @impl true
  def agree?(value, other, _ctx), do: value == other

  @impl true
  def activate(prepared, _ctx) do
    with {:ok, _epoch, generation} <- Device.activate(prepared.bank) do
      if generation == prepared.generation,
        do: :ok,
        else: {:error, {:stale_generation, generation}}
    end
  end

  @impl true
  def references(prepared, _ctx) do
    case Device.status() do
      %{in_flight: in_flight} -> Map.get(in_flight, prepared.bank, 0)
      _other -> 0
    end
  end

  @impl true
  def release(prepared, _ctx), do: Device.release(prepared.bank)

  @impl true
  def live_shadow?, do: true

  # --- internals -------------------------------------------------------------

  defp bank_of(decoder_opts) do
    case decoder_opts["bank"] do
      bank when bank in [0, 1] -> bank
      _other -> 0
    end
  end

  # The decoder's outcome codes pin the image's code assignment: when the
  # decoder_opts carry a map, every table entry must agree with it.
  defp check_outcome_codes(parsed, decoder_opts) do
    codes = decoder_opts["outcome_codes"]

    if is_map(codes) do
      validate_codes(parsed.outcomes, codes)
    else
      :ok
    end
  end

  defp validate_codes(outcomes, codes) do
    outcomes
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {name, index}, :ok ->
      pinned = codes[name] || codes[safe_atom(name)]

      if pinned == index do
        {:cont, :ok}
      else
        {:halt, {:error, {:outcome_codes_mismatch, name, index, pinned}}}
      end
    end)
  end

  defp safe_atom(name) when is_binary(name), do: String.to_atom(name)

  defp answer(0, value, parsed, outcome_map) do
    case Enum.at(parsed.outcomes, value) do
      nil -> {:error, {:outcome_out_of_range, value}}
      name -> Outcome.map(name, outcome_map)
    end
  end

  defp answer(1, _value, _parsed, _outcome_map), do: :unknown
  defp answer(2, _value, _parsed, _outcome_map), do: {:error, :refused_by_device}
end
