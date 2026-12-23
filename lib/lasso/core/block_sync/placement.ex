defmodule Lasso.BlockSync.Placement do
  @moduledoc """
  Host callback that decides which node runs an instance's background head
  observations. See the Placement section of `Lasso.BlockSync.Worker`.
  """

  @doc "Whether this node runs the instance's background head observations now."
  @callback active?(instance_id :: String.t()) :: boolean()
end
