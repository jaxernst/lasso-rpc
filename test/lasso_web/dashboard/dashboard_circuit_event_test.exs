defmodule LassoWeb.DashboardCircuitEventTest do
  use Lasso.Test.LassoIntegrationCase, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.Providers.Catalog
  alias Lasso.Test.Eventually
  alias Lasso.Testing.ChainHelper

  @endpoint LassoWeb.Endpoint

  test "the provider panel shows a circuit event's code and category, not the configured key",
       %{chain: chain} do
    key = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    provider = "panel-#{chain}"

    :ok = ChainHelper.put_chain("public", chain, %{providers: []})
    :ok = ChainHelper.ensure_chain_exists(chain, profile: "public")

    :ok =
      ConfigStore.register_provider_runtime("public", chain, %{
        id: provider,
        url: "http://127.0.0.1:9/v3/#{key}",
        background_observations: false
      })

    Eventually.assert_eventually(fn ->
      Catalog.lookup_instance_id("public", chain, provider) != nil
    end)

    instance_id = Catalog.lookup_instance_id("public", chain, provider)

    error =
      JError.new(-32_000, "invalid API key #{key}", category: :server_error, retriable?: true)

    {:ok, view, _html} = live(build_conn(), "/dashboard/public")

    Eventually.assert_eventually(fn ->
      _ = CircuitBreaker.record_failure_sync({instance_id, :http}, error)

      render_click(view, "select_provider", %{"provider" => provider}) =~
        "ERR -32000 (server_error)"
    end)

    refute render(view) =~ key
  end
end
