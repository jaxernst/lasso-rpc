defmodule Lasso.Config.ProfileId do
  @moduledoc """
  Opaque routing key for a file-backed profile.

  System profile IDs are their YAML slugs. Callers should treat the value as
  opaque even though the current file backend makes the two equal.
  """

  @typedoc "Opaque routing key."
  @type t :: String.t()

  @spec for_system(String.t()) :: t()
  def for_system(slug) when is_binary(slug), do: slug

  @doc "Standalone file-backed profiles have no user namespace."
  @spec user?(String.t()) :: false
  def user?(_profile_id), do: false

  @spec system?(String.t()) :: boolean()
  def system?(profile_id) when is_binary(profile_id) do
    match?({:ok, %{scope: :system}}, Lasso.Config.ConfigStore.get_profile(profile_id))
  end
end
