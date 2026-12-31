defmodule LassoWeb.DashboardLiveTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Lasso.Config.{ChainConfig, ConfigStore}
  alias Lasso.Fleet.Source
  alias Lasso.Test.Eventually
  alias LassoWeb.Dashboard.EventStream

  @endpoint LassoWeb.Endpoint

  test "file-based profiles expose configuration help without hosted create or upgrade actions" do
    {:ok, view, html} = live(build_conn(), "/dashboard/public")
    assert has_element?(view, "#profile-configuration-help")
    refute html =~ "show_upgrade_modal"
    refute html =~ "Create"
    refute html =~ "Sign in"
    assert html =~ "Self-hosted"
  end

  test "standalone defaults resolve a system slug to its published ID" do
    source = make_ref()

    system = %{
      profile_id: "dashboard-system",
      slug: "public",
      scope: :system,
      name: "System dashboard",
      chains: %{"fixture" => %ChainConfig{chain_id: 31_337, providers: []}}
    }

    try do
      assert :ok = Source.push({source, 1, [system]})

      assert {:error, {:live_redirect, %{to: "/dashboard/dashboard-system?tab=overview"}}} =
               live(build_conn(), "/dashboard")

      {:ok, view, html} = live(build_conn(), "/dashboard/public")
      assert html =~ "System dashboard"
      refute has_element?(view, "#dashboard-empty")

      chains = get(build_conn(), "/api/chains")
      assert %{"chains" => [%{"chain_id" => "31337"}]} = json_response(chains, 200)
      assert get(build_conn(), "/api/metrics/31337").status == 200

      renamed = %{system | name: "Renamed dashboard"}
      assert :ok = Source.push({source, 2, [renamed]})
      Eventually.assert_eventually(fn -> has_element?(view, "h3", renamed.name) end)
      refute render(view) =~ system.name

      private = %{system | scope: "host", name: "Private dashboard"}
      assert {:error, :profile_scope_changed} = Source.push({source, 3, [private]})
      assert render(view) =~ renamed.name
      refute render(view) =~ "Private dashboard"

      assert :ok = Source.push({source, 3, []})
      Eventually.assert_eventually(fn -> has_element?(view, "#dashboard-empty") end)
      refute render(view) =~ "System dashboard"

      assert :ok = Source.push({source, 4, [private]})
      assert render_click(view, "refresh_connections") =~ "No system profiles"
      refute render(view) =~ "Private dashboard"
      assert {:error, :not_found} = EventStream.ensure_started(system.profile_id)

      assert :ok = Source.push({source, 5, []})
      assert :ok = Source.push({source, 6, [system]})
      Eventually.assert_eventually(fn -> render(view) =~ "System dashboard" end)
      refute has_element?(view, "#dashboard-empty")
    after
      assert :ok = ConfigStore.reload()
    end
  end

  test "empty system inventory leaves dashboard, chains and chain metrics empty" do
    source = make_ref()

    scoped = %{
      profile_id: "private-dashboard",
      slug: "public",
      scope: "host",
      name: "Private dashboard",
      chains: %{"fixture" => %ChainConfig{chain_id: 31_337, providers: []}}
    }

    try do
      assert :ok = Source.push({source, 1, [scoped]})
      metrics = get(build_conn(), "/api/metrics/31337")
      chains = get(build_conn(), "/api/chains")
      {:ok, view, html} = live(build_conn(), "/dashboard/public")

      assert {metrics.status, has_element?(view, "#dashboard-empty")} == {404, true}
      assert %{"available_chains" => []} = Jason.decode!(metrics.resp_body)
      assert %{"chains" => []} = json_response(chains, 200)
      assert {:error, :not_found} = EventStream.ensure_started(scoped.profile_id)
      refute html =~ "Private dashboard"

      system = %{
        scoped
        | profile_id: "returning-system",
          scope: :system,
          name: ""
      }

      assert :ok = Source.push({source, 2, [scoped, system]})
      Eventually.assert_eventually(fn -> has_element?(view, "#network-topology") end)
      assert has_element?(view, "#profile-selector-trigger", system.profile_id)
      refute render(view) =~ "Private dashboard"
    after
      assert :ok = ConfigStore.reload()
    end
  end

  test "strategy captions describe what each strategy ranks on" do
    system = %{
      profile_id: "strategy-captions",
      slug: "public",
      scope: :system,
      name: "Strategy captions",
      chains: %{"fixture" => %ChainConfig{chain_id: 31_337, providers: []}}
    }

    try do
      assert :ok = Source.push({make_ref(), 1, [system]})
      {:ok, view, _html} = live(build_conn(), "/dashboard/public")
      render_click(view, "select_chain", %{"chain" => "31337"})

      for {strategy, caption} <- [
            {"fastest", "lowest recent average latency, timeouts included"},
            {"balanced-fast", "Spreads requests while favoring faster providers"},
            {"load-balanced", "Randomizes provider order for each request"}
          ] do
        assert has_element?(
                 view,
                 ~s(button[data-strategy="#{strategy}"][data-description*="#{caption}"])
               )
      end
    after
      assert :ok = ConfigStore.reload()
    end
  end

  test "unknown tabs and chain parameters preserve a working dashboard" do
    {:ok, view, _} = live(build_conn(), "/dashboard/public?tab=invalid&chain=not-a-chain")
    assert has_element?(view, "#network-topology")
    assert :sys.get_state(view.pid).socket.assigns.selected_chain == nil
    render_click(view, "switch_tab", %{tab: "metrics"})
    assert :sys.get_state(view.pid).socket.assigns.active_tab == "metrics"
  end

  test "keeps the LiveView alive when block events use chain_id" do
    {:ok, view, _html} = live(build_conn(), "/dashboard/public?tab=overview")

    assert has_element?(view, "details#profile-selector")
    assert has_element?(view, "summary#profile-selector-trigger")
    assert has_element?(view, "#profile-dropdown")

    batch = %{
      health: %{},
      circuit_states: %{},
      block_states: %{},
      cluster: nil,
      metrics: nil,
      node_ids: [],
      heartbeat: false,
      routing_events: [],
      circuit_events: [],
      provider_events: [],
      subscription_events: [],
      block_events: [
        %{
          chain_id: 42_161,
          block_number: 491_521_999,
          provider_first: "arbitrum_publicnode",
          margin_ms: nil
        }
      ],
      sync_updates: [],
      block_cache_updates: []
    }

    send(
      view.pid,
      {:dashboard_batch,
       Map.merge(batch, %{profile: "public", generation: ConfigStore.route_generation()})}
    )

    render(view)

    state = :sys.get_state(view.pid)

    assert [%{chain: 42_161, block_number: 491_521_999} | _] =
             state.socket.assigns.latest_blocks

    assert Process.alive?(view.pid)
  end

  test "serves the logo referenced by the public profile" do
    conn = get(build_conn(), "/images/lasso-logo.png")

    assert conn.status == 200
    assert Plug.Conn.get_resp_header(conn, "content-type") == ["image/png"]
  end

  test "accepts live block state and removes it after a stale tombstone" do
    {:ok, view, _html} = live(build_conn(), "/dashboard/public?tab=overview")
    key = {"height-provider", "sjc-node"}

    send(
      view.pid,
      {:dashboard_batch,
       dashboard_batch(%{
         key => %{
           provider_id: "height-provider",
           node_id: "sjc-node",
           height: 25_000_000,
           lag: 0,
           stale?: nil
         }
       })}
    )

    _html = render(view)

    assert :sys.get_state(view.pid).socket.assigns.cluster_block_heights[key] == %{
             height: 25_000_000,
             lag: 0
           }

    send(
      view.pid,
      {:dashboard_batch,
       dashboard_batch(%{
         key => %{
           provider_id: "height-provider",
           node_id: "sjc-node",
           height: nil,
           lag: nil,
           stale?: true
         }
       })}
    )

    _html = render(view)
    refute Map.has_key?(:sys.get_state(view.pid).socket.assigns.cluster_block_heights, key)
    assert Process.alive?(view.pid)
  end

  defp dashboard_batch(block_states) do
    %{
      profile: "public",
      generation: ConfigStore.route_generation(),
      health: %{},
      circuit_states: %{},
      block_states: block_states,
      cluster: nil,
      metrics: nil,
      node_ids: [],
      heartbeat: false,
      routing_events: [],
      circuit_events: [],
      provider_events: [],
      subscription_events: [],
      block_events: [],
      sync_updates: [],
      block_cache_updates: []
    }
  end
end
