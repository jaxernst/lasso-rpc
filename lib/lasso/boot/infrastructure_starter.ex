defmodule Lasso.Boot.InfrastructureStarter do
  @moduledoc """
  Supervised one-shot bootstrap of provider infrastructure.

  Runs profile loading, catalog building, provider validation, and shared
  infrastructure startup as a supervised step. Failures trigger a retry with
  exponential backoff; max-retries-exhausted exits with
  `{:initialization_failed, reason}` so the supervisor restart loop can take
  over.

  ## Why this is a separate module from `Lasso.Config.ConfigStore`

  `ConfigStore.init/1` must always return `{:ok, state}` so the store can
  survive degraded backend startup and recover on later reloads. Cold-start
  validation has different semantics: missing public profiles or unresolved
  provider URLs should fail the supervised bootstrap step and let the
  supervisor retry or stop the application.

  The starter calls `ConfigStore.load_all_profiles()`, performs startup
  validation after the Publisher reconciles the initial fleet.
  """

  # Transient: planned shutdown should not trigger a supervisor restart, while
  # initialization failures still restart through the supervisor.
  use GenServer, restart: :transient
  require Logger

  alias Lasso.Config.ConfigStore

  @max_retries 5
  @base_retry_delay_ms 2_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    case initialize_with_retries(0) do
      :ok -> {:ok, %{status: :ready}}
      {:error, reason} -> {:stop, {:initialization_failed, reason}}
    end
  end

  defp initialize_with_retries(attempt) when attempt >= @max_retries do
    Logger.error("Provider initialization failed after #{@max_retries} attempts")
    {:error, :max_retries_exceeded}
  end

  defp initialize_with_retries(attempt) do
    case do_initialize() do
      :ok ->
        :ok

      {:error, reason} ->
        delay = @base_retry_delay_ms * Integer.pow(2, attempt)

        Logger.warning(
          "Provider initialization failed (attempt #{attempt + 1}), retrying in #{delay}ms: #{inspect(reason)}"
        )

        :timer.sleep(delay)
        initialize_with_retries(attempt + 1)
    end
  end

  defp do_initialize do
    with {:ok, _profile_slugs} <- load_profiles(), do: validate_public_profile()
  end

  defp load_profiles do
    case ConfigStore.load_all_profiles() do
      {:ok, profile_slugs} ->
        Logger.info("Loaded #{length(profile_slugs)} profiles: #{Enum.join(profile_slugs, ", ")}")

        {:ok, profile_slugs}

      {:error, reason} ->
        Logger.warning("Failed to load profiles: #{inspect(reason)}")
        {:error, {:load_profiles, reason}}
    end
  end

  defp validate_public_profile do
    case ConfigStore.resolve(:system, "public") do
      {:ok, _} ->
        Logger.info("Startup validation passed: 'public' profile found")
        :ok

      {:error, :not_found} ->
        message = "Profile 'public' not found"
        Logger.error("STARTUP FAILURE: #{message}")
        Logger.error("The 'public' profile must be configured at startup")
        Logger.error("Ensure config/profiles/public.yml exists and is valid")
        {:error, {:public_profile_missing, message}}
    end
  end
end
