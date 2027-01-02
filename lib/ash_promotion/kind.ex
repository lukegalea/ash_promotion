defmodule AshPromotion.Kind do
  @moduledoc """
  The behaviour every kind of versioned implementation implements.

  One module per kind. `AshPromotion.Kind.for/1` maps a candidate's `kind` to
  the default module; a candidate may name its own decoder instead
  (`candidate.decoder`), which is how a host ships a private decoder (and how
  tests stand in for kinds this package does not ship). A companion package
  registers its decoders in `config :ash_promotion, kinds: %{kind => module}`
  — `ash_promotion_device` registers `:fpga` and `:bitstream` that way.

  Callbacks, and what each may never do:

    * `prepare/2` — load and check the artifact; **no effects**. Returns the
      prepared term the decoder evaluates. A bundle that does not decode is
      refused here, never remembered broken.
    * `evaluate/3` — answer one `AshPromotion.Packet`, or `:unknown`, or
      `{:error, reason}`. A shadow evaluation goes through the same callback;
      invariant I8 is the caller's discipline, not the decoder's.
    * `agree?/3` — semantic equality of two answers (the shadow gate's
      comparison for `claim: :equivalent`).
    * `activate/2` — make the artifact serviceable as current. For most kinds
      the pointer *is* the activation; a device kind switches a bank here.
    * `references/2` — in-flight references beyond the slot's own counters
      (e.g. processes holding a Beam module).
    * `release/2` — the soft purge; `{:error, :in_flight}` while anything
      still references the artifact. Never a brutal purge.
    * `live_shadow?/0` — whether this decoder can serve a live shadow beside
      the current candidate (a device kind can: the inactive bank).
  """

  @doc false
  @callback kind() :: atom()

  @doc false
  @callback prepare(candidate :: Ash.Resource.record(), ctx :: map()) ::
              {:ok, prepared :: term()} | {:error, reason :: term()}

  @doc false
  @callback evaluate(prepared :: term(), packet :: AshPromotion.Packet.t(), ctx :: map()) ::
              {:ok, value :: term()} | :unknown | {:error, reason :: term()}

  @doc false
  @callback agree?(value :: term(), other :: term(), ctx :: map()) :: boolean()

  @doc false
  @callback activate(prepared :: term(), ctx :: map()) :: :ok | {:error, reason :: term()}

  @doc false
  @callback references(prepared :: term(), ctx :: map()) :: non_neg_integer()

  @doc false
  @callback release(prepared :: term(), ctx :: map()) :: :ok | {:error, :in_flight | term()}

  @doc false
  @callback live_shadow?() :: boolean()

  @optional_callbacks [activate: 2, references: 2, release: 2]

  @default_decoders %{
    rule: AshPromotion.Kind.Rule,
    model: AshPromotion.Kind.Model,
    beam: AshPromotion.Kind.Beam,
    projection: AshPromotion.Kind.Projection
  }

  @doc """
  The default decoder module for `kind`, or `{:error, {:no_decoder, kind}}`.

  The four shipped kinds resolve without configuration. A companion package
  registers its decoders in `config :ash_promotion, kinds: %{kind => module}`;
  a configured module wins over a shipped default.
  """
  @spec for(atom()) :: {:ok, module()} | {:error, {:no_decoder, atom()}}
  def for(kind) when is_atom(kind) do
    case configured(kind) || Map.get(@default_decoders, kind) do
      nil -> {:error, {:no_decoder, kind}}
      module -> {:ok, module}
    end
  end

  def for(kind), do: {:error, {:no_decoder, kind}}

  defp configured(kind) do
    case Application.get_env(:ash_promotion, :kinds, %{}) do
      kinds when is_map(kinds) ->
        case Map.get(kinds, kind) do
          module when is_atom(module) and not is_nil(module) -> module
          _other -> nil
        end

      _other ->
        nil
    end
  end

  @doc """
  Resolves a candidate's decoder: the candidate's own `decoder` module when set,
  otherwise the default for its kind. Checks the module is loaded and implements
  the behaviour.
  """
  @spec decoder(Ash.Resource.record()) :: {:ok, module()} | {:error, term()}
  def decoder(candidate) do
    module = candidate.decoder || kind_default(candidate.kind)

    cond do
      is_nil(module) ->
        {:error, {:no_decoder, candidate.kind}}

      not Code.ensure_loaded?(module) ->
        {:error, {:decoder_not_loaded, module}}

      not function_exported?(module, :evaluate, 3) ->
        {:error, {:not_a_decoder, module}}

      true ->
        {:ok, module}
    end
  end

  @doc "Prepares a candidate's artifact through its decoder (I1 discipline: no effects)."
  @spec prepare(Ash.Resource.record(), keyword() | map()) :: {:ok, term()} | {:error, term()}
  def prepare(candidate, ctx \\ %{}) do
    with {:ok, decoder} <- decoder(candidate) do
      decoder.prepare(candidate, Map.new(ctx))
    end
  end

  defp kind_default(kind) do
    case __MODULE__.for(kind) do
      {:ok, module} -> module
      _ -> nil
    end
  end
end
