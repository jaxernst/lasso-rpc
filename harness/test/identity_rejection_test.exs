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
  @other "0x" <> String.duplicate("22", 20)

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

        identity_refused!(tenant, fleets, wrong)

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
            case pinned_read(tenant, fleets, wrong, "ws") do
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

  # With background observations off, the upstream's periodic identity interval is 0, so only a
  # timed-out read asks for its probe. Once rejected, it is rechecked on its own.
  @tag feature: ["core-failover-13"]
  @tag timeout: 120_000
  test "an upstream with identity probes off is rechecked once rejected, and new subscriptions avoid it meanwhile" do
    Application.put_env(:lasso, :identity_recheck_ms, 1_000)
    on_exit(fn -> Application.delete_env(:lasso, :identity_recheck_ms) end)
    unique = Unique.integer()

    [dark, peer] =
      fleets = for name <- ~w(dark peer), do: Fleet.start!(self(), "identity-#{name}-#{unique}")

    try do
      tenant =
        Tenant.open!(fleets, providers: Map.new(fleets, &{&1.name, %{"ws_url" => &1.ws_url}}))

      try do
        for fleet <- fleets, do: Tenant.connected!(tenant, fleet)

        Fleet.script(dark, "eth_chainId", [], {:answer, "0x1"})
        Fleet.script(dark, "eth_getBalance", [{:respond, fn _ -> {:hold, make_ref()} end}])
        http = %{rpc_url: tenant.rpc_url <> "?transport=http"}
        assert %{body: %{"result" => _}} = Rpc.call(http, "eth_getBalance", [@address, "latest"])
        identity_refused!(tenant, fleets, dark)

        wire = tenant |> ws_url() |> Rpc.wire!()

        try do
          subscribe!(wire, @address, 1)

          Settle.await("the subscription opens on the peer", fn ->
            if subscribed?(peer, @address), do: {:ok, :peer}, else: :waiting
          end)

          refute subscribed?(dark, @address)

          Fleet.script(dark, "eth_chainId", [])

          for transport <- ["http", "ws"] do
            Settle.await(
              "a recheck restores #{transport} reads on the upstream",
              fn ->
                case pinned_read(tenant, fleets, dark, transport) do
                  {%{body: %{"result" => _}}, [{name, _}]} when name == dark.name ->
                    {:ok, :served}

                  other ->
                    other
                end
              end,
              20_000
            )
          end

          subscribe!(wire, @other, 2)

          Settle.await("a new subscription opens on the restored upstream", fn ->
            if subscribed?(dark, @other), do: {:ok, :dark}, else: :waiting
          end)
        after
          Rpc.close!(wire)
        end
      after
        for %{action: {:hold, token}} <- Fleet.drain(dark),
            do: Fleet.release(dark, token, {:answer, "0x0"})

        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  # Two upstreams agree on the head and a third is two blocks behind, so their snapshot qualifies
  # and names a reference head. A fourth that moves to a far-ahead head over HTTP polls and
  # newHeads makes it ambiguous, and an old log range then reaches the first upstream, whose
  # declared log history is too short. Backup polling keeps the fourth's HTTP head current while
  # newHeads is live, so that row also carries the far-ahead head when it is rejected.
  @tag feature: ["core-failover-13"]
  @tag timeout: 120_000
  test "a quarantined upstream's newHeads head no longer votes in the head snapshot" do
    unique = Unique.integer()

    [limited, peer, behind, wrong] =
      fleets =
      for name <- ~w(limited peer behind wrong),
          do: Fleet.start!(self(), "identity-#{name}-#{unique}")

    for {fleet, height} <- [
          {limited, @current},
          {peer, @current},
          {behind, @current - 2},
          {wrong, @current}
        ],
        do: Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(height)})

    for fleet <- fleets, do: Fleet.script(fleet, "eth_getLogs", [], {:answer, []})
    observing = %{"background_observations" => true}

    try do
      tenant =
        Tenant.open!(fleets,
          chain: %{
            "block_time_ms" => 12_000,
            "monitoring" => %{
              "chain_identity_interval_ms" => 1_000,
              "http_heads_interval_ms" => 1_000,
              "http_backup_interval_ms" => 1_000
            }
          },
          providers: %{
            limited.name =>
              Map.put(observing, "capabilities", %{
                "limits" => %{"history_from" => %{"logs" => %{"age" => 128}}}
              }),
            peer.name => observing,
            behind.name => observing,
            wrong.name =>
              Map.merge(observing, %{"ws_url" => wrong.ws_url, "subscribe_new_heads" => true})
          }
        )

      try do
        Tenant.connected!(tenant, wrong)

        old_logs!(
          tenant,
          fleets,
          peer,
          "the qualified snapshot keeps old logs off the limited upstream"
        )

        ahead = {:answer, hex(@current + 1_000)}
        Fleet.script(wrong, "eth_blockNumber", [], ahead)
        Fleet.notify(subscription!(wrong), head(@current + 1_000))

        Settle.await("#{wrong.name} answers an HTTP head poll with the far-ahead head", fn ->
          polled? =
            Enum.any?(
              Fleet.drain(wrong),
              &match?(
                %{transport: :http, action: ^ahead, request: %{"method" => "eth_blockNumber"}},
                &1
              )
            )

          if polled?, do: {:ok, :polled}, else: :waiting
        end)

        old_logs!(tenant, fleets, limited, "the far-ahead head leaves no reference head")

        Fleet.script(wrong, "eth_chainId", [], {:answer, "0x1"})
        old_logs!(tenant, fleets, peer, "the snapshot qualifies again once the head stops voting")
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

  defp pinned_read(tenant, fleets, fleet, transport) do
    query = URI.encode_query(transport: transport, provider_override: fleet.name)
    read(%{rpc_url: tenant.rpc_url <> "?" <> query}, fleets)
  end

  # Waits until a read pinned to the upstream's WebSocket route is refused for its identity.
  defp identity_refused!(tenant, fleets, fleet) do
    terminals = Settle.listen([:lasso, :rpc, :request, :terminal])

    try do
      Settle.await(
        "#{fleet.name}'s WebSocket route refuses a pinned read",
        fn ->
          case pinned_read(tenant, fleets, fleet, "ws") do
            {%{body: %{"error" => _}}, []} -> {:ok, :refused}
            other -> other
          end
        end,
        10_000
      )

      Settle.event(
        terminals,
        &(&1.profile == tenant.profile and &1.exhaustion_cause == :chain_identity_rejected)
      )
    after
      Settle.unlisten(terminals)
    end
  end

  defp old_logs!(tenant, fleets, fleet, name) do
    params = [%{"fromBlock" => hex(1_000), "toBlock" => hex(1_999)}]

    Settle.await(
      name,
      fn ->
        {response, reports} =
          Settle.closed(
            fn -> Rpc.call(Tenant.credentials(tenant), "eth_getLogs", params) end,
            fleets,
            %{method: "eth_getLogs", params: params}
          )

        case {response.body, Enum.map(reports, & &1.fleet)} do
          {%{"result" => []}, [sent]} = outcome when sent == fleet.name -> {:ok, outcome}
          outcome -> outcome
        end
      end,
      10_000
    )
  end

  defp ws_url(tenant),
    do:
      tenant.rpc_url
      |> String.replace("http://", "ws://")
      |> String.replace("/rpc/", "/ws/rpc/")

  defp subscribe!(wire, address, id) do
    ref = wire.reference
    Rpc.send!(wire, "eth_subscribe", ["logs", %{"address" => address}], id)
    assert_receive {:rpc_frame, ^ref, {:text, bytes}}, 5_000
    assert %{"id" => ^id, "result" => _} = Jason.decode!(bytes)
  end

  defp subscribed?(fleet, address) do
    Enum.any?(Fleet.drain(fleet), fn report ->
      report.request["method"] == "eth_subscribe" and
        String.contains?(Jason.encode!(report.request["params"]), address)
    end)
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
