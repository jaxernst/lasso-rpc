defmodule Lasso.Fleet.Socket do
  @moduledoc """
  A physical WebSocket as the fleet publishes it. Its Inspect omits the endpoint and headers.
  """

  @derive {Inspect, except: [:ws_url, :headers]}
  @enforce_keys [:chain_id, :name, :ws_url, :headers, :instances, :new_heads_timeout_ms]
  defstruct @enforce_keys

  @type t :: %__MODULE__{}
end
