defmodule Lasso.Operator.Commands do
  @moduledoc "Release commands for validating and applying file profiles."

  alias Lasso.Config.Backend.File, as: FileBackend
  alias Lasso.Config.ConfigStore
  alias Lasso.URLMask

  @header_fields ["headers", "auth_headers"]
  @secret_fields ["api_key" | @header_fields]

  @doc "Read and validate file profiles without changing disk or the active configuration."
  @spec check_config(String.t() | nil) :: {:ok, non_neg_integer()} | {:error, term()}
  def check_config(profiles_dir \\ nil) do
    with {:ok, dir} <- resolve_profiles_dir(profiles_dir),
         {:ok, specs} <- FileBackend.validate_all(dir),
         :ok <- ConfigStore.validate_profile_specs(specs) do
      {:ok, length(specs)}
    end
  end

  @doc "Validate files, then ask the running ConfigStore to apply them atomically."
  @spec reload() :: :ok | {:error, term()}
  def reload do
    case check_config() do
      {:ok, _count} -> ConfigStore.reload()
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Each profile's chains after provider lines are expanded, as JSON, with endpoints cut to
  their origin and credentials replaced by `<redacted>`.
  """
  @spec expanded_config(String.t()) :: String.t()
  def expanded_config(profiles_dir) do
    profiles_dir
    |> FileBackend.expanded_chains()
    |> Map.new(fn {slug, chains} -> {slug, %{"chains" => Map.new(chains, &redact_chain/1)}} end)
    |> Jason.encode!(pretty: true)
  end

  defp redact_chain({name, %{"providers" => providers} = chain}) when is_list(providers),
    do: {name, %{chain | "providers" => Enum.map(providers, &redact_provider/1)}}

  defp redact_chain(chain), do: chain

  defp redact_provider(provider) when is_map(provider) do
    Map.new(provider, fn
      {key, url} when key in ["url", "ws_url"] -> {key, URLMask.redact(url)}
      {key, %{} = headers} when key in @header_fields -> {key, Map.new(headers, &redacted/1)}
      {key, _value} when key in @secret_fields -> {key, "<redacted>"}
      field -> field
    end)
  end

  defp redact_provider(_provider), do: "<redacted>"

  defp redacted({name, _value}), do: {name, "<redacted>"}

  @doc false
  @spec check_config!(keyword()) :: :ok
  def check_config!(opts \\ []) do
    case check_config() do
      {:ok, count} ->
        IO.puts("Configuration valid: #{count} profiles")

        with {:ok, dir} <- resolve_profiles_dir(nil) do
          (FileBackend.unloaded_profile_warnings(dir) ++ FileBackend.line_warnings(dir))
          |> Enum.each(&IO.puts("Warning: #{&1}"))

          if opts[:expand], do: IO.puts(expanded_config(dir))
        end

        :ok

      {:error, reason} ->
        raise "Configuration invalid: #{inspect(reason)}"
    end
  end

  @doc false
  @spec reload!() :: :ok
  def reload! do
    case reload() do
      :ok ->
        IO.puts("Configuration reloaded")
        :ok

      {:error, reason} ->
        raise "Configuration reload rejected: #{inspect(reason)}"
    end
  end

  defp resolve_profiles_dir(dir) when is_binary(dir), do: {:ok, dir}

  defp resolve_profiles_dir(nil) do
    case Application.get_env(:lasso, :backend_config, []) do
      opts when is_list(opts) ->
        case Keyword.get(opts, :backend, FileBackend) do
          FileBackend ->
            case Keyword.get(opts, :config, []) do
              config when is_list(config) ->
                {:ok, Keyword.get(config, :profiles_dir, "config/profiles")}

              _ ->
                {:error, :invalid_backend_configuration}
            end

          backend ->
            {:error, {:unsupported_backend, backend}}
        end

      _ ->
        {:error, :invalid_backend_configuration}
    end
  end
end
