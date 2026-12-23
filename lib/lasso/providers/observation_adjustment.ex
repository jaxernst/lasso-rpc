defmodule Lasso.Providers.ObservationAdjustment do
  @moduledoc """
  Host callback that rewrites one profile reference's resolved observation
  policy before references sharing an upstream are coalesced. See
  `Lasso.Providers.ObservationPolicy`.
  """

  alias Lasso.Config.ChainConfig
  alias Lasso.Providers.ObservationPolicy

  @callback adjust(
              profile :: String.t(),
              chain :: ChainConfig.t(),
              provider :: ChainConfig.Provider.t(),
              policy :: ObservationPolicy.policy()
            ) :: ObservationPolicy.policy()
end
