defmodule Lasso.Harness.DefaultStrategyTest do
  use ExUnit.Case, async: false

  alias Lasso.RPC.Strategies.Registry
  alias Lasso.RPC.Transport.WebSocket.Client
  alias Lasso.Test.Harness.{Fleet, Rpc, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-routing-19"]
  @method "eth_getBalance"
  @surfaces [:http, :http_batch, :ws, :ws_batch, :subscription]

  setup do
    owner = self()
    previous = Application.fetch_env(:lasso, :outcome_callback)
    Application.put_env(:lasso, :outcome_callback, &send(owner, {:outcome, &1}))

    on_exit(fn ->
      case previous do
        {:ok, callback} -> Application.put_env(:lasso, :outcome_callback, callback)
        :error -> Application.delete_env(:lasso, :outcome_callback)
      end
    end)
  end

  test "a plain URL uses the chain's strategy, then the profile's, then the node's" do
    world(fn tenant, fleets ->
      assert strategies(tenant, "") == everywhere(Registry.default_strategy())

      profile_strategy!(tenant, "priority")
      configure!(tenant, fleets)
      assert strategies(tenant, "") == everywhere(:priority)
      for _ <- 1..10, do: assert(served_by(tenant, "") == "own")

      configure!(tenant, fleets, "round-robin")
      assert strategies(tenant, "") == everywhere(:load_balanced)
    end)
  end

  test "a strategy in the URL beats the setting, and a pinned URL ignores it" do
    world(fn tenant, fleets ->
      profile_strategy!(tenant, "load-balanced")
      configure!(tenant, fleets, "priority")

      assert strategies(tenant, "fastest/") == everywhere(:fastest)
      assert strategies(tenant, "provider/backup/") == everywhere(Registry.default_strategy())
      assert served_by(tenant, "provider/backup/") == "backup"
    end)
  end

  test "a reload changes the strategy, also on an open WebSocket, and a refused one does not" do
    world(fn tenant, fleets ->
      wire = wire!(tenant, "")

      try do
        assert ws(wire) == Registry.default_strategy()

        configure!(tenant, fleets, "priority")
        assert ws(wire) == :priority
        assert http(tenant, "") == :priority

        reason = Tenant.reject_replace!(tenant, fleets, options(fleets, "cheapest"))
        assert inspect(reason) =~ "chains.anvil.strategy"
        assert ws(wire) == :priority
        assert http(tenant, "") == :priority

        configure!(tenant, fleets)
        assert ws(wire) == Registry.default_strategy()
        assert http(tenant, "") == Registry.default_strategy()
      after
        Rpc.close!(wire)
      end
    end)
  end

  defp world(scenario) do
    fleets = for name <- ["own", "backup"], do: Fleet.start!(self(), name)

    try do
      tenant = Tenant.open!(fleets, options(fleets))

      try do
        Enum.each(fleets, &Rpc.await_upstream_websocket(tenant, &1))
        flush()
        scenario.(tenant, fleets)
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp options(fleets, strategy \\ nil) do
    [
      providers: Map.new(fleets, &{&1.name, %{"ws_url" => &1.ws_url}}),
      chain: if(strategy, do: %{"strategy" => strategy}, else: %{})
    ]
  end

  defp configure!(tenant, fleets, strategy \\ nil),
    do: Tenant.replace!(tenant, fleets, options(fleets, strategy))

  # Tenant replacements keep the file's frontmatter, so the next one publishes this.
  defp profile_strategy!(tenant, strategy) do
    yaml = File.read!(tenant.file)
    changed = String.replace(yaml, "name:", "strategy: #{strategy}\nname:", global: false)
    File.write!(tenant.file, changed)
  end

  defp everywhere(strategy), do: Map.new(@surfaces, &{&1, strategy})

  # The strategy each client surface's Outcome reports for `path`.
  defp strategies(tenant, path) do
    wire = wire!(tenant, path)

    try do
      %{
        http: http(tenant, path),
        http_batch: http_batch(tenant, path),
        ws: ws(wire),
        ws_batch: ws_batch(wire),
        subscription: subscription(wire)
      }
    after
      Rpc.close!(wire)
    end
  end

  defp http(tenant, path) do
    assert %{body: %{"result" => _}} = Rpc.call(%{rpc_url: url(tenant, path)}, @method, params())
    reported(@method, 1)
  end

  defp http_batch(tenant, path) do
    {:ok, response} =
      Finch.build(
        :post,
        url(tenant, path),
        [{"content-type", "application/json"}],
        Jason.encode!(batch())
      )
      |> Finch.request(Lasso.Finch)

    assert [%{"result" => _}, %{"result" => _}] = Jason.decode!(response.body)
    reported(@method, 2)
  end

  defp ws(wire) do
    Rpc.send!(wire, @method, params())
    assert %{"result" => _} = frame(wire)
    reported(@method, 1)
  end

  defp ws_batch(wire) do
    Client.cast(wire.pid, {:send, batch()})
    assert [%{"result" => _}, %{"result" => _}] = frame(wire)
    reported(@method, 2)
  end

  defp subscription(wire) do
    Rpc.send!(wire, "eth_subscribe", ["newHeads"])
    assert %{"result" => "0x" <> _} = frame(wire)
    reported("eth_subscribe", 1)
  end

  defp served_by(tenant, path) do
    assert %{body: %{"lasso_meta" => meta}} =
             Rpc.call(%{rpc_url: url(tenant, path) <> "?include_meta=body"}, @method, params())

    flush()
    meta["selected_provider"]["id"]
  end

  defp reported(method, count) do
    strategies =
      for _ <- 1..count do
        assert_receive {:outcome, %{method: ^method, strategy: strategy}}, 5_000
        strategy
      end

    assert [strategy] = Enum.uniq(strategies)
    strategy
  end

  defp flush do
    receive do
      {:outcome, _} -> flush()
    after
      0 -> :ok
    end
  end

  defp frame(%{reference: ref}) do
    assert_receive {:rpc_frame, ^ref, {:text, bytes}}, 5_000
    Jason.decode!(bytes)
  end

  defp batch,
    do: for(id <- 1..2, do: %{jsonrpc: "2.0", id: id, method: @method, params: params()})

  defp params, do: ["0x" <> String.duplicate("0", 40), "latest"]

  defp url(tenant, path), do: String.replace(tenant.rpc_url, "/priority/", "/" <> path)

  defp wire!(tenant, path) do
    tenant
    |> url(path)
    |> String.replace("http://", "ws://")
    |> String.replace("/rpc/", "/ws/rpc/")
    |> Rpc.wire!()
  end
end
