defmodule Lasso.Fleet.Instance do
  @moduledoc """
  A provider instance as the fleet publishes it: the provider's configuration with the fields
  the catalog derives. Its Inspect omits endpoints and credentials, so they are left out of
  `inspect/1` and crash reports of state or messages that hold a row, a routing plan or a
  system view. It implements `Access`, so `instance[:key]` reads a field as on a map.
  """

  @behaviour Access

  @derive {Inspect,
           except: [
             :url,
             :ws_url,
             :api_key,
             :credentials,
             :headers,
             :auth_headers,
             :identity_config,
             :canonical_config
           ]}
  @catalog_fields [
    :chain_id,
    :block_time_ms,
    :mock?,
    :identity_config,
    :request_budget_identity,
    :ws_socket_id,
    :canonical_config
  ]
  defstruct Map.keys(Map.from_struct(Lasso.Config.ChainConfig.Provider.__struct__())) ++
              @catalog_fields

  @type t :: %__MODULE__{}

  @impl Access
  def fetch(instance, key), do: Map.fetch(instance, key)

  @impl Access
  def get_and_update(instance, key, fun), do: Map.get_and_update(instance, key, fun)

  @impl Access
  def pop(instance, key), do: Map.pop(instance, key)
end
