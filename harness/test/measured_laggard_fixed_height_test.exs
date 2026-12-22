defmodule Lasso.Harness.MeasuredLaggardFixedHeightTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}
  @moduletag :harness
  @moduletag feature: ["core-routing-7"]

  @behind 9_950
  @reported 10_000
  @produced @reported + 1
  @short 5_000
  @high 12_000
  @probe 11_900

  # On a 20 ms chain the band is 20 blocks and age credit grows a block every 10 ms. The opening
  # round finds the laggard 50 blocks behind, and within a second its observation is credited
  # past block @produced. The peers reported @reported and have since produced @produced, so no
  # report shows which route has it. Priority puts the laggard first, so a read it loses is a
  # head verdict, not a strategy choice. Either peer may serve it: a head read just recorded on
  # one has no age credit yet.
  test "a measured laggard does not answer null for a block its peers have" do
    world(fn tenant, [_laggard | peers] = fleets, observed_by ->
      params = [hex(@produced), false]

      through_credit(observed_by, @behind, @produced, fn _credited? ->
        {response, sent} = read(tenant, fleets, "eth_getBlockByNumber", params)
        assert get_in(response.body, ["result", "number"]) == hex(@produced)
        assert sent in one_peer(peers)
      end)
    end)
  end

  test "a measured laggard does not answer empty logs for a block its peers have" do
    world(fn tenant, [_laggard | peers] = fleets, observed_by ->
      params = [%{"fromBlock" => hex(@produced - 2), "toBlock" => hex(@produced)}]

      through_credit(observed_by, @behind, @produced, fn _credited? ->
        {response, sent} = read(tenant, fleets, "eth_getLogs", params)
        assert response.body["result"] == [log(@produced)]
        assert sent in one_peer(peers)
      end)
    end)
  end

  # The laggard reports a block past the opening round to a pinned head read, so its newest
  # head is one block above the height the round measured and still 49 below the height the
  # round says it should have reached. It stays deferred for a block above its head.
  test "a measured laggard one block further on is still deferred for a block its peers have" do
    world(fn tenant, [laggard | peers] = fleets, _observed_by ->
      reported_by = report!(tenant, laggard, @behind + 1)
      params = [hex(@produced), false]

      through_credit(reported_by, @behind + 1, @produced, fn _credited? ->
        {response, sent} = read(tenant, fleets, "eth_getBlockByNumber", params)
        assert get_in(response.body, ["result", "number"]) == hex(@produced)
        assert sent in one_peer(peers)
      end)
    end)
  end

  # The laggard reports @reported to a pinned head read, level with the round's mark, and alone
  # produces @produced; the peers stop at @reported. Its newer head outdates the round's lag,
  # so credit for that head puts it first for the block only it has, as with no lag stored.
  # Until then a peer goes first on credit and answers null, and its one retry goes to the
  # other peer, which lacks the block too.
  test "a measured laggard that has since reached the mark answers the block only it has" do
    world(fn tenant, [laggard, peer, other] = fleets, _observed_by ->
      for fleet <- [peer, other],
          do: Fleet.script(fleet, "eth_getBlockByNumber", [], {:respond, &block(&1, @reported)})

      Fleet.script(laggard, "eth_getBlockByNumber", [], {:respond, &block(&1, @produced)})
      reported_by = report!(tenant, laggard, @reported)
      params = [hex(@produced), false]

      through_credit(reported_by, @reported, @produced, fn credited? ->
        {response, sent} = read(tenant, fleets, "eth_getBlockByNumber", params)
        outcome = {get_in(response.body, ["result", "number"]), sent}
        served = {hex(@produced), [laggard.name]}

        if credited?,
          do: assert(outcome == served),
          else: assert(outcome in [served, {nil, [peer.name, other.name]}])
      end)
    end)
  end

  # The opening round hears @high from one route, more than the band above the other answers'
  # lower median, so the mark stays @short and that route is measured no lag. It then reports
  # @reported, lower than the round heard, and alone produces @produced, which no other route
  # is credited with in this test's time. A round that never measured it behind defers
  # nothing, so credit for its newer head puts it first.
  test "a route the round heard above the mark is not deferred after it reports lower" do
    world(
      fn tenant, [witness, _short, high, _other] = fleets, _observed_by ->
        reported_by = corrected!(tenant, fleets, witness, high)
        params = [hex(@produced), false]

        through_credit(reported_by, @reported, @produced, fn credited? ->
          {response, sent} = read(tenant, fleets, "eth_getBlockByNumber", params)
          outcome = {get_in(response.body, ["result", "number"]), sent}
          served = {hex(@produced), [high.name]}

          if credited?,
            do: assert(outcome == served),
            else: assert(outcome in [served, {nil, [witness.name]}])
        end)
      end,
      roles: [:witness, :short, :high, :short]
    )
  end

  defp world(action, opts \\ []) do
    fleets =
      for {role, i} <- Enum.with_index(Keyword.get(opts, :roles, [:laggard, :peer, :peer])) do
        fleet = Fleet.start!(self(), "measured-#{role}-#{i}")
        script(fleet, role)
        fleet
      end

    try do
      tenant =
        Tenant.open!(fleets,
          chain: %{
            "block_time_ms" => 20,
            "monitoring" => %{
              "probe_interval_ms" => 600_000,
              "http_heads_interval_ms" => 600_000
            }
          },
          providers: Map.new(fleets, &{&1.name, %{"background_observations" => true}})
        )

      try do
        Settle.identified(fleets)
        deferred!(tenant, fleets)
        action.(tenant, fleets, System.monotonic_time(:millisecond))
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  # The laggard has no logs and answers null and empty logs for blocks above its head, as
  # nodes behind the chain do.
  defp script(fleet, :laggard) do
    Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(@behind)})
    Fleet.script(fleet, "eth_getBlockByNumber", [], {:respond, &block(&1, @behind)})
    Fleet.script(fleet, "eth_getLogs", [], {:answer, []})
  end

  # The witness and the short routes trail far enough that no read here credits them past the
  # blocks it names. The round keeps head reads off the witness, so they land on the first
  # short route and never on the high one.
  defp script(fleet, :witness) do
    Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(1_000)})
    Fleet.script(fleet, "eth_getBlockByNumber", [], {:respond, &block(&1, 1_000)})
    Fleet.script(fleet, "eth_getLogs", [], {:answer, []})
  end

  defp script(fleet, :short) do
    Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(@short)})
    Fleet.script(fleet, "eth_getBlockByNumber", [], {:respond, &block(&1, @short)})
    Fleet.script(fleet, "eth_getLogs", [], {:answer, []})
  end

  defp script(fleet, :high) do
    Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(@high)})
    Fleet.script(fleet, "eth_getBlockByNumber", [], {:respond, &block(&1, @produced)})
    Fleet.script(fleet, "eth_getLogs", [], {:answer, []})
  end

  defp script(fleet, :peer) do
    Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(@reported)})
    Fleet.script(fleet, "eth_getBlockByNumber", [], {:respond, &block(&1, @produced)})
    Fleet.script(fleet, "eth_getLogs", [], {:respond, &logs/1})
  end

  defp block(%{"params" => [selector | _]}, have) do
    wanted = if String.starts_with?(selector, "0x"), do: number(selector), else: have

    {:answer,
     if(wanted <= have,
       do: %{
         "number" => hex(wanted),
         "hash" => hash(wanted),
         "timestamp" => Fleet.block_timestamp(),
         "transactions" => []
       }
     )}
  end

  # The peers' only log is in block @produced.
  defp logs(%{"params" => [%{"fromBlock" => from, "toBlock" => to}]}) do
    {:answer,
     if(number(from) <= @produced and @produced <= number(to), do: [log(@produced)], else: [])}
  end

  defp logs(_request), do: {:answer, []}

  defp log(height),
    do: %{"blockNumber" => hex(height), "blockHash" => hash(height), "logIndex" => "0x0"}

  # Head reads avoid the first route once the opening round has measured its lag. Under the
  # trace differential the read waits 700 ms after the round's verdict, as the missing-block
  # recovery journeys do in the same world.
  defp deferred!(tenant, [laggard | _peers] = fleets) do
    verdict_at =
      Settle.rounds("the round judges every route", tenant, fn ->
        {:ok, System.monotonic_time(:millisecond)}
      end)

    Settle.at("the round keeps head reads off the laggard", verdict_at + 700, fn ->
      case read(tenant, fleets, "eth_blockNumber", []) do
        {_response, [name] = sent} when name != laggard.name -> {:ok, sent}
        {_response, sent} -> sent
      end
    end)
  end

  # The laggard's head at `reported` was observed no later than `reported_by` and its credit
  # grows a block every 10 ms, so the credit reaches `height` by `credited_at`; 20 ms more
  # covers rounding between clocks. `check` reads and asserts again and again from before that
  # moment until after it, each run stamped before it dispatches and told whether its stamp is
  # past `credited_at`, and one stamp must be.
  # Under the trace differential the window's last step starts within 200 ms of its end, so
  # the window ends 200 ms past `credited_at`. Without it a read slower than 200 ms fails the
  # stamp assertion rather than passing early. Once its credit covers the block, only a fresh
  # round lag keeps the laggard from going first.
  defp through_credit(reported_by, reported, height, check) do
    credited_at = reported_by + (height - reported) * 10 + 20

    Settle.window(max(credited_at + 200 - System.monotonic_time(:millisecond), 200), fn ->
      dispatched_at = System.monotonic_time(:millisecond)
      send(self(), {:dispatched_at, dispatched_at})
      check.(dispatched_at >= credited_at)
    end)

    assert Enum.max(dispatched()) >= credited_at
  end

  defp dispatched do
    receive do
      {:dispatched_at, at} -> [at | dispatched()]
    after
      0 -> []
    end
  end

  # A head read lower than a route's head recorded under 250 ms earlier is not recorded. Under
  # the trace differential the round answered 700 ms before, so the first report is current;
  # otherwise reports repeat until one is. A read of @probe, above every head but the one the
  # round heard, goes first to the witness only once the lower head is current: until then
  # `route` supports it.
  defp corrected!(tenant, fleets, witness, route) do
    Settle.at("#{route.name} reports a lower head", System.monotonic_time(:millisecond), fn ->
      reported_by = report!(tenant, route, @reported)

      case read(tenant, fleets, "eth_getBlockByNumber", [hex(@probe), false]) do
        {_response, [first | _]} when first == witness.name -> {:ok, reported_by}
        {_response, sent} -> sent
      end
    end)
  end

  # A head read pinned to `route` records the height it answers before the reply returns.
  defp report!(tenant, route, height) do
    Fleet.script(route, "eth_blockNumber", [], {:answer, hex(height)})
    pinned = %{rpc_url: tenant.rpc_url <> "?provider=" <> route.name}
    assert %{"result" => reported} = Rpc.call(pinned, "eth_blockNumber").body
    assert reported == hex(height)
    System.monotonic_time(:millisecond)
  end

  defp read(tenant, fleets, method, params) do
    {response, reports} =
      Settle.closed(
        fn -> Rpc.call(Tenant.credentials(tenant), method, params) end,
        fleets,
        %{method: method, params: params}
      )

    assert response.status == 200
    {response, Enum.map(reports, & &1.fleet)}
  end

  defp one_peer(peers), do: Enum.map(peers, &[&1.name])

  defp number("0x" <> digits), do: String.to_integer(digits, 16)

  defp hash(height), do: "0x" <> String.pad_leading(Integer.to_string(height, 16), 64, "0")

  defp hex(height), do: "0x" <> String.downcase(Integer.to_string(height, 16))
end
