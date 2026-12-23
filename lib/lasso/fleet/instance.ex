defmodule Lasso.Fleet.Instance do
  @moduledoc """
  A provider instance as the fleet publishes it: the provider's configuration with the fields
  the fleet and catalog derive. Its Inspect omits endpoints and credentials, so they are left
  out of `inspect/1` and crash reports of state or messages that hold a row, a routing plan or
  a system view. `instance[:key]` reads a field as on a map.
  """

  alias Lasso.Config.ChainConfig.Provider

  @derive {Inspect, except: Provider.sensitive_fields() ++ [:identity_config, :canonical_config]}
  defstruct Map.keys(Map.from_struct(Provider.__struct__())) ++
              [
                :chain_id,
                :block_time_ms,
                :mock?,
                :identity_config,
                :request_budget_identity,
                :request_budget_handle,
                :learning_subjects,
                :ws_socket_id,
                :canonical_config
              ]

  @type t :: %__MODULE__{}

  @doc false
  def fetch(instance, key), do: Map.fetch(instance, key)
end
