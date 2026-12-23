defmodule Lasso.Harness.IdentityRejectionTest do
  @moduledoc """
  A route whose chain identity is quarantined is refused on both transports. A half-open
  route gives back its recovery slot before the request moves on, and a quarantined
  upstream's `newHeads` head stays out of the head rounds its peers are measured against.
  """
  use ExUnit.Case, async: false
  alias Lasso.Providers.Catalog
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant, Unique}

  @moduletag :harness
  @moduletag feature: ["core-failover-4"]
  @moduletag timeout: 60_000

  @current 10_000
  @address "0x" <> String.duplicate("11", 20)

  test "a half-open route with a quarantined identity is skipped and the next route answers" do
    unique = Unique.integer()
    [first, second] = fleets = for n <- 1..2, do: Fleet.start!(self(), "identity-#{n}-#{unique}")

    try do
      Fleet.script(second, "eth_getBalance", [], {:answer, "0x20"})
      tenant = Tenant.open!(fleets)

      try do
        credentials = Tenant.credentials(tenant)
        instance = Catalog.lookup_instance_id(tenant.profile, 31_337, first.name)
        opened = Settle.listen([:lasso, :circuit_breaker, :open])
        recovering = Settle.listen([:lasso, :circuit_breaker, :proactive_recovery])
        on_route? = &(&1.instance_id == instance and &1.transport == :http)

        # Refused connections open the first route's circuit, which reopens for one recovery
        # request a second later.
        :ok = Fleet.suspend_listener(first)
        for n <- 1..3, do: assert(balance(credentials, n) == "0x20")
        Settle.event(opened, on_route?, 5_000)
        :ok = Fleet.resume_listener(first)
        Settle.event(recovering, on_route?, 5_000)

        # The recovery request times out on the first route, which asks for a probe; the probe
        # finds the route serving another chain.
        Fleet.script(first, "eth_getBalance", [], {:respond, fn _ -> {:hold, make_ref()} end})
        Fleet.script(first, "eth_chainId", [], {:answer, "0x1"})
        assert balance(credentials, 4) == "0x20"
        pid = first.pid
        assert_receive {:fleet, ^pid, %{request: %{"method" => "eth_chainId"}}}, 10_000

        Settle.await("the first route's identity is quarantined", fn ->
          case Lasso.Providers.ChainIdentity.check(instance, :http) do
            {:error, :chain_identity_rejected} -> {:ok, :quarantined}
            other -> other
          end
        end)

        held = held_reads(first)
        assert balance(credentials, 5) == "0x20"
        assert held_reads(first) == held
      after
        for %{action: {:hold, token}} <- Fleet.drain(first),
            do: Fleet.release(first, token, {:answer, "0x0"})

        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  # The first upstream names another chain over HTTP only, as if its WebSocket address served
  # the right one. Its newHeads head runs far ahead of the second's polls. The third takes no
  # part in head rounds, so a latest read reaches it only when a round measured the second
  # against that head.
  @tag feature: ["core-failover-13"]
  @tag timeout: 120_000
  test "a quarantined identity refuses its WebSocket route and keeps its newHeads head out of rounds" do
    unique = Unique.integer()

    [wrong, peer, _spare] =
      fleets =
      for name <- ~w(wrong peer spare), do: Fleet.start!(self(), "identity-#{name}-#{unique}")

    for fleet <- fleets, do: Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(@current)})

    Fleet.script(
      wrong,
      "eth_chainId",
      [],
      {:respond,
       fn _request, transport -> {:answer, if(transport == :http, do: "0x1", else: "0x7a69")} end}
    )

    try do
      tenant =
        Tenant.open!(fleets,
          chain: %{
            "monitoring" => %{
              "chain_identity_interval_ms" => 1_000,
              "http_heads_interval_ms" => 1_000
            }
          },
          providers: %{
            wrong.name => %{
              "ws_url" => wrong.ws_url,
              "subscribe_new_heads" => true,
              "background_observations" => true
            },
            peer.name => %{"ws_url" => peer.ws_url, "background_observations" => true}
          }
        )

      try do
        for fleet <- [wrong, peer], do: Tenant.connected!(tenant, fleet)

        Settle.await(
          "the quarantined upstream's WebSocket route refuses a pinned read",
          fn ->
            case pinned_ws_read(tenant, fleets, wrong) do
              {%{body: %{"error" => _}}, []} -> {:ok, :refused}
              other -> other
            end
          end,
          10_000
        )

        assert [{peer.name, :ws}] == ws_sends(tenant, fleets)

        Fleet.notify(subscription!(wrong), head(@current + 1_000))

        Settle.window(3_000, fn ->
          assert [{sent, _transport}] = latest_sends(tenant, fleets)
          assert sent == peer.name
        end)

        # Each rejected probe backs off the next one, up to 30 s.
        Fleet.script(wrong, "eth_chainId", [])

        Settle.await(
          "a matching probe restores the WebSocket route",
          fn ->
            case pinned_ws_read(tenant, fleets, wrong) do
              {%{body: %{"result" => _}}, [{name, :ws}]} when name == wrong.name -> {:ok, :served}
              other -> other
            end
          end,
          40_000
        )

        # Once its head is back in the rounds, a head behind the second's defers the first.
        Fleet.notify(subscription!(wrong), head(@current - 50))

        Settle.rounds(
          "a round measures the restored upstream's newHeads head",
          tenant,
          fn ->
            case latest_sends(tenant, fleets) do
              [{name, _transport}] = sent when name == peer.name -> {:ok, sent}
              other -> other
            end
          end,
          10_000
        )
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp balance(credentials, n) do
    response = Rpc.call(credentials, "eth_getBalance", ["0x#{n}", "latest"])
    response.body["result"] || response.body["error"]["message"]
  end

  defp held_reads(fleet) do
    for %{action: {:hold, token}, request: %{"method" => "eth_getBalance"}} <- Fleet.drain(fleet),
        do: token
  end

  defp pinned_ws_read(tenant, fleets, fleet) do
    query = URI.encode_query(transport: "ws", provider_override: fleet.name)
    read(%{rpc_url: tenant.rpc_url <> "?" <> query}, fleets)
  end

  defp ws_sends(tenant, fleets) do
    {response, sent} = read(%{rpc_url: tenant.rpc_url <> "?transport=ws"}, fleets)
    assert response.status == 200
    assert %{"result" => _} = response.body
    sent
  end

  defp latest_sends(tenant, fleets) do
    {response, sent} = read(Tenant.credentials(tenant), fleets)
    assert %{"result" => _} = response.body
    sent
  end

  defp read(credentials, fleets) do
    params = [@address, "latest"]

    {response, reports} =
      Settle.closed(
        fn -> Rpc.call(credentials, "eth_getBalance", params) end,
        fleets,
        %{method: "eth_getBalance", params: params}
      )

    {response, Enum.map(reports, &{&1.fleet, &1.transport})}
  end

  defp subscription!(fleet) do
    Settle.await("the newHeads subscription opens", fn ->
      case Enum.find(Fleet.drain(fleet), &(&1.request["method"] == "eth_subscribe")) do
        nil -> :waiting
        report -> {:ok, report}
      end
    end)
  end

  defp head(height), do: %{"number" => hex(height), "timestamp" => Fleet.block_timestamp()}

  defp hex(height), do: "0x" <> String.downcase(Integer.to_string(height, 16))
end
