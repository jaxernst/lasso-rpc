defmodule LassoWeb.Plugs.ProfileResolverPlug do
  @moduledoc """
  Resolves and validates the profile from the request path.

  Extracts the profile slug from `conn.path_params["profile"]`, validates it exists
  in ConfigStore using ProfileValidator, and assigns profile metadata to the connection.

  ## Validation

  Profiles are validated through ProfileValidator which checks:
  - Profile parameter is present and valid type
  - Profile is not empty or whitespace-only
  - Profile exists in ConfigStore

  Invalid profiles result in appropriate HTTP error responses with JSON-RPC error codes.

  ## Assigns
  - `:profile_slug` - The validated profile slug from the URL (e.g., "public", "testnet")
  - `:profile_id` - The opaque runtime profile ID used by the pipeline
  - `:profile` - Full profile metadata from ConfigStore

  ## Default Profile Fallback

  Routes without an explicit profile slug in the URL (legacy routes) automatically
  use the canonical default profile (`ProfileValidator.default_profile/0`, currently
  `"public"`). The legacy `"default"` slug remains accepted via the alias system.
  """

  import Plug.Conn

  alias Lasso.Config.{ConfigStore, ProfileValidator}
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.Providers.Catalog
  alias LassoWeb.RPC.Helpers

  @default_profile ProfileValidator.default_profile()

  def init(opts), do: opts

  def call(conn, _opts) do
    slug = Map.get(conn.path_params, "profile", @default_profile)

    case effective_profile(conn, Catalog.snapshot(), slug) do
      {:ok, meta, display} ->
        conn
        |> put_resp_header("x-lasso-profile", display)
        |> assign(:profile_slug, display)
        |> assign(:profile_id, meta.profile_id)
        |> assign(:profile, meta)
        |> assign(:profile_admission, {meta.profile_id, meta.scope})

      {:error, :not_found} ->
        return_error(conn, :profile_not_found, "Profile '#{slug}' not found")

      {:error, error_type, message} ->
        return_error(conn, error_type, message)
    end
  end

  defp effective_profile(
         %Plug.Conn{private: %{lasso_effective_profile: profile}},
         snapshot,
         _slug
       ) do
    with {:ok, meta} <- ConfigStore.get_profile(snapshot, profile, nil), do: {:ok, meta, profile}
  end

  defp effective_profile(_conn, snapshot, slug) do
    with {:ok, canonical} <- ProfileValidator.validate_format(slug),
         {:ok, id} <- ConfigStore.resolve(snapshot, :system, canonical),
         {:ok, meta} <- ConfigStore.get_profile(snapshot, id, :system) do
      {:ok, meta, meta.slug}
    end
  end

  defp return_error(conn, error_type, message) do
    {http_status, jsonrpc_code} = error_codes(error_type)

    Helpers.reject_http_body(
      put_status(conn, http_status),
      JError.new(jsonrpc_code, message, category: error_type)
    )

    conn
    |> put_status(http_status)
    |> put_resp_content_type("application/json")
    |> Phoenix.Controller.json(%{
      jsonrpc: "2.0",
      error: %{code: jsonrpc_code, message: message, data: %{error_type: error_type}},
      id: nil
    })
    |> halt()
  end

  defp error_codes(error_type) do
    {ProfileValidator.error_to_http_status(error_type),
     ProfileValidator.error_to_jsonrpc_code(error_type)}
  end
end
