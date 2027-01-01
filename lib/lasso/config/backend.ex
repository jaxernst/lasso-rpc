defmodule Lasso.Config.Backend do
  @moduledoc """
  Behaviour for configuration backends that load and store profile configurations.

  Profiles are the top-level isolation boundary in Lasso. Each profile contains
  its own set of chains and providers with independent configuration.

  ## Implementations

  - `Lasso.Config.Backend.File` - File-based YAML profiles

  ## Profile Specification

  A profile_spec is a map containing:
  - `:slug` - Unique identifier (used in URLs)
  - `:name` - Human-readable display name
  - `:chains` - Map of chain_name => chain configuration
  """

  @typedoc """
  File-backed profile scope. OSS profiles are loaded from YAML and use the
  single `:system` scope.
  """
  @type scope :: :system

  @type profile_spec :: %{
          required(:scope) => scope(),
          required(:slug) => String.t(),
          required(:name) => String.t(),
          required(:chains) => %{String.t() => map()},
          optional(:rps_limit) => non_neg_integer(),
          optional(:burst_limit) => non_neg_integer(),
          optional(:unlisted) => boolean(),
          optional(:try_hung_providers_last) => boolean(),
          optional(:logo) => String.t() | nil
        }

  @type state :: term()

  @doc """
  Initialize the backend with configuration options.

  Called once at application startup. Returns backend state that will be
  passed to subsequent callbacks.
  """
  @callback init(config :: keyword()) :: {:ok, state()} | {:error, term()}

  @doc """
  Load all profiles from the backend.

  Returns a list of all profile specifications. This is called at startup
  and during reload operations.

  Implementations should fail-fast on the first invalid profile to ensure
  configuration errors are caught at deploy time.

  ## Return values

  - `{:ok, profiles}` — full load succeeded.
  - `{:error, reason}` — fatal: nothing usable was loaded.
  """
  @callback load_all(state()) ::
              {:ok, [profile_spec()]}
              | {:degraded, [profile_spec()]}
              | {:error, term()}

  @doc """
  Load a single system profile by its opaque slug.
  """
  @callback load(state(), slug :: String.t()) ::
              {:ok, profile_spec()} | {:error, :not_found | term()}

  @doc """
  Save a profile configuration.

  Optional callback for writable backends. The file backend persists YAML to disk.
  """
  @callback save(state(), slug :: String.t(), yaml :: String.t()) :: :ok | {:error, term()}

  @doc """
  Delete a profile.

  Optional callback for backends that support deletion.
  """
  @callback delete(state(), slug :: String.t()) :: :ok | {:error, term()}

  @optional_callbacks [save: 3, delete: 2]

  @doc """
  Get the configured backend module.
  """
  @spec backend_module() :: module()
  def backend_module do
    Application.get_env(:lasso, :config_backend, Lasso.Config.Backend.File)
  end

  @doc """
  Get the backend configuration options.
  """
  @spec backend_config() :: keyword()
  def backend_config do
    Application.get_env(:lasso, :config_backend_config, profiles_dir: "config/profiles")
  end
end
