defmodule Lasso.Harness.FastestUnprovenShareTest do
  use ExUnit.Case, async: false
  alias Lasso.Core.Transport.UpstreamAdmission, as: Admission
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}
  @moduletag :harness

  @method "eth_getBalance"
  @params ["0x" <> String.duplicate("22", 20), "latest"]

  @tag feature: ["core-routing-9"]
  test "fastest hedges an unproven upstream once per evidence lifetime and never an unreliable one" do
    hedges_once("fastest")
  end

  @tag feature: ["core-routing-4"]
  test "balanced-fast hedges an unproven upstream once per evidence lifetime and never an unreliable one" do
    hedges_once("balanced-fast")
  end

  defp hedges_once(strategy) do
    fleets =
      [measured, failing, unproven] =
      Enum.map(["a-measured", "m-failing", "z-unproven"], &Fleet.start!(self(), &1))

    tenant = Tenant.open!(fleets)
    url = String.replace(tenant.rpc_url, "/priority/", "/#{strategy}/")

    try do
      for _ <- 1..3 do
        {response, [%{fleet: name}]} =
          request(fleets, url <> "?provider_override=" <> measured.name)

        assert name == measured.name
        assert response.body["result"] == "0x10"
      end

      # Three consecutive 503s give the failing upstream current unreliable client evidence,
      # below the circuit's server-error threshold, so only that evidence keeps it unhedged.
      for _ <- 1..3 do
        Fleet.script(failing, @method, [{:status, 503, [], "unavailable"}])
        {response, _sends} = request(fleets, url <> "?provider_override=" <> failing.name)
        assert response.body["error"]
      end

      # -32000 with unrecognized wording is unclassified, so it records no evidence and the
      # unproven upstream stays without latency evidence for the whole run.
      Fleet.script(unproven, @method, [], {:error, -32_000, "internal server error"})

      sends =
        Enum.flat_map(1..200, fn _ ->
          {response, sends} = request(fleets, url)
          assert response.body["result"] == "0x10"
          sends
        end)

      # Every answer came from the measured upstream. The hedge runs beside one read, so its send
      # may land in a read's window or after the last one.
      assert Enum.all?(sends, &(&1.fleet in [measured.name, unproven.name]))

      Settle.await("the unproven upstream's hedge arrives", fn ->
        if request_sends(unproven) >= 1, do: {:ok, :sent}, else: {:error, :waiting}
      end)

      assert request_sends(unproven) == 1
      assert request_sends(failing) == 3

      hedges = await_hedges(tenant, {unproven.name, :http}, 1)
      assert hedges[{unproven.name, :http}] == %{window: 1, total: 1}
      assert hedges[{failing.name, :http}] == %{window: 0, total: 0}
      assert hedges[{measured.name, :http}] == %{window: 0, total: 0}
    after
      Tenant.close!(tenant)
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  @tag feature: ["core-routing-4"]
  test "a read that takes the node's last admission slot is served while its hedge hangs" do
    world(["a-best", "z-stale"], fn _tenant, url, [best, stale] ->
      measure!([best, stale], url <> "?provider_override=" <> best.name, best)
      Fleet.script(stale, @method, [], {:hold, :hedge})

      # Ordinary traffic to other upstreams holds every node admission slot but one.
      stats = Admission.stats()

      leases =
        for n <- 1..(stats.node_limit - stats.node_inflight - 1) do
          {:ok, lease} = Admission.acquire({:hedge_load, n}, "load-#{n}")
          lease
        end

      try do
        assert Admission.stats().node_inflight == stats.node_limit - 1
        assert Rpc.call(%{rpc_url: url}, @method, @params).body["result"] == "0x10"

        Settle.await("the hedge holds at the stale upstream", fn ->
          if request_sends(stale) == 1, do: {:ok, :held}, else: {:error, :waiting}
        end)
      after
        Fleet.release(stale, :hedge, {:answer, "0x10"})
        Enum.each(leases, &Admission.release(&1, :hedge_load_done))
      end
    end)
  end

  @tag feature: ["core-routing-4"]
  test "a read is answered on time while the node's task supervisor is stalled" do
    world(["a-best", "z-stale"], fn tenant, url, [best, stale] ->
      measure!([best, stale], url <> "?provider_override=" <> best.name, best)
      :ok = :sys.suspend(Lasso.TaskSupervisor)

      try do
        {elapsed_us, response} = :timer.tc(fn -> Rpc.call(%{rpc_url: url}, @method, @params) end)
        assert response.body["result"] == "0x10"
        assert elapsed_us < 1_000_000
        await_hedges(tenant, {stale.name, :http}, 1)
      after
        :sys.resume(Lasso.TaskSupervisor)
      end
    end)
  end

  @tag feature: ["core-routing-4"]
  test "a hedge that admission refuses before dispatch leaves the window to the next read" do
    world(["a-best", "z-stale"], fn tenant, url, [best, stale] ->
      measure!([best, stale], url <> "?provider_override=" <> best.name, best)

      [instance_id] =
        for provider <- Lasso.Providers.Catalog.get_profile_providers(tenant.profile, 31_337),
            provider.provider_id == stale.name,
            do: provider.instance_id

      # Ordinary traffic holds every admission slot the stale upstream's origin has.
      %URI{host: host, port: port} = URI.parse(stale.url)

      leases =
        Stream.repeatedly(fn -> Admission.acquire({:http, host, port}, instance_id) end)
        |> Enum.take_while(&match?({:ok, _lease}, &1))
        |> Enum.map(fn {:ok, lease} -> lease end)

      rejected = Admission.stats().upstream_rejected

      try do
        assert Rpc.call(%{rpc_url: url}, @method, @params).body["result"] == "0x10"

        Settle.await("admission refuses the hedge", fn ->
          if Admission.stats().upstream_rejected > rejected,
            do: {:ok, :refused},
            else: {:error, :waiting}
        end)
      after
        Enum.each(leases, &Admission.release(&1, :hedge_load_done))
      end

      assert hedges!(tenant)[{stale.name, :http}] == %{window: 0, total: 0}
      assert request_sends(stale) == 0

      # The refused hedge's task hands the window back after admission counts the refusal, so
      # a read can still find it held for a moment. A later read takes it well inside the
      # five-minute window a sent hedge would hold. Once that hedge measures the stale
      # upstream, client reads may go to it too, so the hedge count is what proves one send.
      # Under the trace differential the one read comes 100 ms after the refusal, long after the
      # window is handed back.
      handed_back_at = System.monotonic_time(:millisecond) + 100

      Settle.at("a later read hedges the stale upstream", handed_back_at, fn ->
        assert Rpc.call(%{rpc_url: url}, @method, @params).body["result"] == "0x10"
        hedged(tenant, {stale.name, :http}, System.monotonic_time(:millisecond) + 500)
      end)

      assert %{window: 1, total: 1} = hedges!(tenant)[{stale.name, :http}]
    end)
  end

  @tag feature: ["core-routing-4"]
  test "an upstream's stale HTTP route is hedged beside its measured WebSocket route" do
    world(["dual"], [ws: ["dual"]], fn tenant, url, [dual] ->
      await_websocket!(tenant, url, dual)
      measure!([dual], url <> "?transport=ws&provider_override=" <> dual.name, dual)
      Fleet.drain(dual)

      {response, sends} = request([dual], url)
      assert response.body["result"] == "0x10"
      assert Enum.any?(sends, &(&1.transport == :ws))

      Settle.await("the HTTP route's hedge arrives", fn ->
        http =
          Enum.count(
            Fleet.drain(dual),
            &(&1.transport == :http and &1.request["method"] == @method)
          )

        if http >= 1, do: {:ok, http}, else: {:error, :waiting}
      end)

      assert await_hedges(tenant, {dual.name, :http}, 1)[{dual.name, :http}].total == 1
    end)
  end

  @tag feature: ["core-routing-4"]
  test "an upstream's HTTP and WebSocket routes each take their own hedge in one window" do
    world(["a-measured", "z-dual"], [ws: ["z-dual"]], fn tenant, url, [measured, dual] ->
      await_websocket!(tenant, url, dual)
      measure!([measured, dual], url <> "?provider_override=" <> measured.name, measured)
      Fleet.script(dual, @method, [], {:error, -32_000, "internal server error"})

      for _ <- 1..40 do
        {response, _sends} = request([measured, dual], url)
        assert response.body["result"] == "0x10"
      end

      hedges = await_hedges(tenant, {dual.name, :ws}, 1)
      assert hedges[{dual.name, :http}] == %{window: 1, total: 1}
      assert hedges[{dual.name, :ws}] == %{window: 1, total: 1}
    end)
  end

  @tag feature: ["core-routing-4"]
  test "a logs read is hedged only when both ends of its range are block numbers" do
    overrides = %{"z-stale" => %{"limits" => %{"logs_span" => 1_000}}}

    world(["a-measured", "z-stale"], [providers: overrides], fn tenant, url, [measured, stale] ->
      for fleet <- [measured, stale], do: Fleet.script(fleet, "eth_getLogs", [], {:answer, []})

      # A basic-family read proves the stale route can take a hedge without measuring its logs
      # family, so the reads below never find it still starting.
      pinned = %{rpc_url: url <> "?provider_override=" <> stale.name}
      assert Rpc.call(pinned, "eth_gasPrice", []).body["result"] == "0x10"

      for _ <- 1..3 do
        response =
          Rpc.call(%{rpc_url: url <> "?provider_override=" <> measured.name}, "eth_getLogs", [
            logs_filter("0x1", "0x10")
          ])

        assert response.body["result"] == []
      end

      for {from, to} <- [
            {"earliest", "0x10"},
            {"finalized", "0x10"},
            {"0x1", "safe"},
            {"0x1", "pending"}
          ] do
        assert Rpc.call(%{rpc_url: url}, "eth_getLogs", [logs_filter(from, to)]).body["result"] ==
                 []
      end

      # A range one block wider than the declared span is never hedged, and its parameters are
      # never validated against the route.
      param_rejects = Settle.listen([:lasso, :capabilities, :param_reject])

      assert Rpc.call(%{rpc_url: url}, "eth_getLogs", [logs_filter("0x1", "0x3ea")]).body[
               "result"
             ] == []

      assert hedges!(tenant)[{stale.name, :http}] == %{window: 0, total: 0}

      # A range spanning exactly the declared limit is.
      assert Rpc.call(%{rpc_url: url}, "eth_getLogs", [logs_filter("0x1", "0x3e9")]).body[
               "result"
             ] == []

      await_hedges(tenant, {stale.name, :http}, 1)

      # The route's one window was handed back before this hedge took it, so the wider range's
      # hedge has finished.
      rejects = param_rejects.id
      stale_name = stale.name
      refute_received {:surface, ^rejects, _event, _measurements, %{provider_id: ^stale_name}}

      assert [%{request: %{"params" => [%{"fromBlock" => "0x1", "toBlock" => "0x3e9"}]}}] =
               Enum.filter(Fleet.drain(stale), &(&1.request["method"] == "eth_getLogs"))
    end)
  end

  @tag feature: ["core-routing-4"]
  test "a stale route with a declared request budget takes no hedge" do
    budget = %{"request_budget" => %{"requests_per_second" => 100, "burst" => 100}}

    world(["a-best", "z-budgeted"], [providers: %{"z-budgeted" => budget}], fn tenant,
                                                                               url,
                                                                               [best, budgeted] ->
      measure!([best, budgeted], url <> "?provider_override=" <> best.name, best)
      assert Rpc.call(%{rpc_url: url}, @method, @params).body["result"] == "0x10"

      # A hedge starts beside the read once it answers and sends within milliseconds; none
      # comes for a route whose sends are scarce.
      Process.sleep(300)
      assert request_sends(budgeted) == 0
      assert hedges!(tenant)[{budgeted.name, :http}] == %{window: 0, total: 0}
    end)
  end

  defp world(names, opts \\ [], scenario) do
    fleets = Enum.map(names, &Fleet.start!(self(), &1))

    overrides = Keyword.get(opts, :providers, %{})

    providers =
      for fleet <- fleets, fleet.name in Keyword.get(opts, :ws, []), into: overrides do
        {fleet.name, Map.put(Map.get(overrides, fleet.name, %{}), "ws_url", fleet.ws_url)}
      end

    try do
      tenant = Tenant.open!(fleets, providers: providers)

      try do
        scenario.(tenant, String.replace(tenant.rpc_url, "/priority/", "/balanced-fast/"), fleets)
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp measure!(fleets, url, fleet) do
    for _ <- 1..3 do
      {response, sends} = request(fleets, url)
      assert response.body["result"] == "0x10"
      assert Enum.all?(sends, &(&1.fleet == fleet.name))
    end
  end

  # A basic-family read proves the WebSocket connection without measuring the state family.
  defp await_websocket!(tenant, url, fleet) do
    Tenant.connected!(tenant, fleet)
    url = url <> "?transport=ws&provider_override=" <> fleet.name

    Settle.await("#{fleet.name} WebSocket route answers", fn ->
      case Rpc.call(%{rpc_url: url}, "eth_gasPrice", []) do
        %{body: %{"result" => "0x10"}} -> {:ok, :ready}
        other -> {:error, other}
      end
    end)
  end

  defp logs_filter(from, to), do: %{"fromBlock" => from, "toBlock" => to}

  # The read's hedge is sent after the read answers, so its window is counted shortly after.
  defp hedged(tenant, route, until_ms) do
    case hedges!(tenant)[route] do
      %{window: 1} ->
        {:ok, :hedged}

      other ->
        if System.monotonic_time(:millisecond) < until_ms do
          receive do
          after
            10 -> hedged(tenant, route, until_ms)
          end
        else
          {:error, other}
        end
    end
  end

  defp hedges!(tenant) do
    assert {:ok, hedges} = Lasso.Diagnostics.hedges(tenant.profile, 31_337)
    hedges
  end

  # A hedge is counted once its upstream answers, which may land after the read that started it.
  defp await_hedges(tenant, route, total) do
    Settle.await("#{inspect(route)} hedges counted", fn ->
      hedges = hedges!(tenant)
      if hedges[route].total == total, do: {:ok, hedges}, else: {:error, hedges}
    end)
  end

  defp request_sends(fleet) do
    fleet
    |> Fleet.drain()
    |> Enum.count(&(&1.request["method"] == @method and &1.request["params"] == @params))
  end

  defp request(fleets, url) do
    Settle.closed(
      fn -> Rpc.call(%{rpc_url: url}, @method, @params) end,
      fleets,
      %{method: @method, params: @params}
    )
  end
end
