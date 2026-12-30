defmodule AshPromotion.Info do
  @moduledoc """
  Configuration accessors. The four fragment resources are required; every
  behaviour module is optional and unset means unbound.
  """

  @resources [:slot, :candidate, :shadow_run, :seam_row]
  @behaviours [:proposal, :residual, :release_manifest, :beam_builder]

  for name <- @resources do
    @doc false
    def unquote(name)() do
      case Application.fetch_env(:ash_promotion, unquote(name)) do
        {:ok, module} when is_atom(module) ->
          module

        _ ->
          raise ArgumentError,
                "config :ash_promotion, #{unquote(name)}: the module instantiating the fragment is not configured"
      end
    end
  end

  for name <- @behaviours do
    @doc false
    def unquote(name)() do
      case Application.fetch_env(:ash_promotion, unquote(name)) do
        {:ok, module} when is_atom(module) -> {:ok, module}
        {:ok, {module, opts}} -> {:ok, module, opts}
        _ -> :error
      end
    end
  end

  @doc "The configured `AshPromotion.Residual` module, or the default `AshPromotion.Residual.None`."
  @spec residual!() :: module()
  def residual! do
    case residual() do
      {:ok, module} -> module
      _ -> AshPromotion.Residual.None
    end
  end

  @doc "The configured `AshAgent.ReleaseManifest`-shaped module, or :error."
  @spec release_manifest() :: {:ok, module()} | :error
  def release_manifest, do: behaviour(:release_manifest)

  @doc "Cron expression for the reading sweep."
  @spec reading_cron() :: String.t()
  def reading_cron do
    Application.get_env(:ash_promotion, :reading_cron, "*/5 * * * *")
  end

  @doc "Cron expression for the purge sweep."
  @spec purge_cron() :: String.t()
  def purge_cron do
    Application.get_env(:ash_promotion, :purge_cron, "*/10 * * * *")
  end

  defp behaviour(name) do
    case Application.fetch_env(:ash_promotion, name) do
      {:ok, module} when is_atom(module) -> {:ok, module}
      _ -> :error
    end
  end
end
