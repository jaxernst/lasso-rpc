defmodule Lasso.Config.ProfileMeta do
  @moduledoc """
  Profile metadata stored in `Lasso.Config.ConfigStore`.

  Carries the opaque routing identity, scope and slug for a published profile,
  plus display fields (`name`, `logo`, `unlisted`), the dashboard tester
  rate setting (`rps_limit`), and retained configuration metadata (`burst_limit`).
  These fields do not enforce incoming RPC quotas.

  Use the field accessors (`meta.name`, `meta.rps_limit`, etc.). For
  optional fields use `Map.get/3` rather than bracket access — structs
  do not implement `Access`.
  """

  @enforce_keys [
    :profile_id,
    :scope,
    :slug,
    :name,
    :rps_limit,
    :burst_limit,
    :unlisted
  ]
  defstruct [
    :profile_id,
    :scope,
    :slug,
    :name,
    :logo,
    :rps_limit,
    :burst_limit,
    :unlisted
  ]

  @type scope :: :system | binary()

  @type t :: %__MODULE__{
          profile_id: String.t(),
          scope: scope(),
          slug: String.t(),
          name: String.t(),
          logo: String.t() | nil,
          rps_limit: pos_integer(),
          burst_limit: pos_integer(),
          unlisted: boolean()
        }
end
