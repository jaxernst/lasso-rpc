defmodule Lasso.Test.Harness.RetryDecisionTest do
  use ExUnit.Case, async: false
  alias Lasso.Events.HeadObserved
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness

  @send "eth_sendRawTransaction"
  @lookup "eth_getTransactionByHash"
  @raw "0x02f86c0180843b9aca0082520894111111111111111111111111111111111111111180c0"
  @signed "0x02e2018001028252089411111111111111111111111111111111111111118080c0800101"
  @indeterminate "Upstream dispatch outcome is indeterminate"
  @address "0x1111111111111111111111111111111111111111"
  @head "0x2710"
  # Geth's hash-scheme refusal for a state root outside its 128 retained layers.
  @pruned "missing trie node 9c2b0d3a6e5f41c7b8a9d0e1f2a3b4c5d6e7f8091a2b3c4d5e6f708192a3b4c5 (path ) state 0x9c2b0d3a6e5f41c7b8a9d0e1f2a3b4c5d6e7f8091a2b3c4d5e6f708192a3b4c5 is not available"

  @tag feature: ["core-failover-2"]
  test "an unknown method that fails ambiguously ends indeterminate after one send" do
    owner = self()
    previous = Application.get_env(:lasso, :outcome_callback)

    Application.put_env(:lasso, :outcome_callback, fn outcome ->
      send(owner, {:outcome, outcome})
    end)

    on_exit(fn -> Application.put_env(:lasso, :outcome_callback, previous) end)

    for {method, failure} <- [
          {"vendor_server", {:error, -32_002, "internal server error"}},
          {"vendor_malformed", {:status, 200, [], "invalid json"}}
        ] do
      journey(2, fn tenant, [primary, alternate] = fleets ->
        Fleet.script(primary, method, [], failure)
        Fleet.script(alternate, method, [], {:answer, "unexpected"})
        {response, sends} = call(tenant, fleets, method, [])
        assert %{"code" => -32_000, "message" => @indeterminate} = response.body["error"]

        assert_receive {:outcome,
                        %{
                          method: ^method,
                          error_code: -32_000,
                          error_category: :indeterminate_dispatch,
                          upstream_kind: nil,
                          served_provider: nil,
                          attempts: 1,
                          billable?: false
                        }},
                       1_000

        assert names(sends) == [primary.name]
      end)
    end
  end

  @tag feature: ["core-failover-2"]
  test "an unknown method refused for quota or as missing returns that refusal after one send" do
    for {method, code, message} <- [
          {"vendor_quota", -32_005, "rate limit exceeded"},
          {"vendor_missing", -32_601, "method not found"}
        ] do
      journey(2, fn tenant, [primary, alternate] = fleets ->
        Fleet.script(primary, method, [], {:error, code, message})
        Fleet.script(alternate, method, [], {:answer, "unexpected"})
        {response, sends} = call(tenant, fleets, method, [])
        assert %{"code" => ^code, "message" => ^message} = response.body["error"]
        assert names(sends) == [primary.name]
      end)
    end
  end

  # An unregistered method carrying signed bytes may send it once, and that one
  # send may spend only 60% of the time left, the share a registered send gets.
  # Given the whole deadline, the held send would end at the deadline instead.
  @tag feature: ["core-failover-2"]
  test "an unregistered signed method held upstream ends at 60% of its deadline after one send" do
    method = "vendor_signed_submit"
    deadline_ms = 2_000
    previous = Application.get_env(:lasso, :method_timeouts, %{})
    Application.put_env(:lasso, :method_timeouts, Map.put(previous, method, deadline_ms))
    on_exit(fn -> Application.put_env(:lasso, :method_timeouts, previous) end)

    journey(2, fn tenant, [primary, alternate] = fleets ->
      token = make_ref()
      Fleet.script(primary, method, [{:hold, token}])
      Fleet.script(alternate, method, [], {:answer, "unexpected"})
      started = System.monotonic_time(:millisecond)
      {response, sends} = call(tenant, fleets, method, [@signed])
      elapsed_ms = System.monotonic_time(:millisecond) - started
      assert :ok = Fleet.release(primary, token, {:answer, "late"})
      assert %{"code" => -32_000, "message" => @indeterminate} = response.body["error"]
      assert names(sends) == [primary.name]
      assert elapsed_ms >= div(deadline_ms, 2) and elapsed_ms < deadline_ms, "#{elapsed_ms} ms"
    end)
  end

  @tag feature: ["core-failover-6"]
  test "a bundle's method-not-found counts as one of its three sends" do
    method = "eth_sendBundle"
    params = [%{"txs" => [@signed], "blockNumber" => "0x1"}]

    journey(4, fn tenant, [missing, second, third, fourth] = fleets ->
      Fleet.script(missing, method, [], {:error, -32_601, "method not found"})
      Fleet.script(second, method, [], {:error, -32_000, "opaque rejection"})
      Fleet.script(third, method, [], {:error, -32_000, "opaque rejection"})
      Fleet.script(fourth, method, [], {:answer, "unexpected"})
      {response, sends} = call(tenant, fleets, method, params)
      assert response.body["error"], inspect(response.body)
      refute response.body["result"]
      assert names(sends) == [missing.name, second.name, third.name]
    end)
  end

  @tag feature: ["core-failover-6"]
  test "a sync send whose connection closes without a timeout fails over to the next upstream" do
    method = "eth_sendRawTransactionSync"
    receipt = %{"transactionHash" => "0x" <> String.duplicate("ab", 32)}

    journey(2, fn tenant, [closed, receiving] = fleets ->
      Fleet.script(closed, method, [], {:disconnect, 1011})
      Fleet.script(receiving, method, [], {:answer, receipt})
      {response, sends} = call(tenant, fleets, method, [@signed])
      assert response.body["result"] == receipt
      assert names(sends) == [closed.name, receiving.name]
    end)
  end

  # Only the first upstream's wording differs. A recognized rejection cannot
  # have broadcast, so the second upstream's rejection stands. An unrecognized
  # error may have broadcast, and with its lookup failed the outcome is unknown.
  @tag feature: ["core-failover-6"]
  test "the first rejection's wording alone decides between a later rejection and indeterminate" do
    previous = Application.get_env(:lasso, :method_timeouts, %{})
    Application.put_env(:lasso, :method_timeouts, Map.put(previous, @send, 2_000))
    on_exit(fn -> Application.put_env(:lasso, :method_timeouts, previous) end)

    for {wording, expected, looked_up} <- [
          {"replacement transaction underpriced", "nonce too low", [1]},
          {"internal server error", @indeterminate, [0, 1]}
        ] do
      journey(2, fn tenant, [first, second] = fleets ->
        Fleet.script(first, @send, [], {:error, -32_000, wording})
        Fleet.script(first, @lookup, [], {:error, -32_000, "lookup unavailable"})
        Fleet.script(second, @send, [], {:error, -32_000, "nonce too low"})
        Fleet.script(second, @lookup, [], {:answer, nil})
        cursors = Enum.map(fleets, &length(Fleet.drain(&1)))
        {response, sends} = call(tenant, fleets, @send, [@raw])
        assert response.body["error"]["message"] == expected
        refute response.body["result"]
        assert names(sends) == [first.name, second.name]

        assert names(sent(fleets, cursors, @lookup)) ==
                 Enum.map(looked_up, &Enum.at(fleets, &1).name)
      end)
    end
  end

  # Below the head, a pruned-state refusal spends no send, so a read walks on to
  # an archive. At the head every node should hold the state, so the same
  # refusals spend the read's three sends and the archive is never asked.
  @tag feature: ["core-routing-11"]
  test "pruned-state refusals at the current head spend three sends and never reach the archive" do
    fleets =
      for name <- ["full-a", "full-b", "full-c", "archive"],
          do: Fleet.start!(self(), "#{name}-#{Lasso.Test.Harness.Unique.integer()}")

    {full_nodes, [archive]} = Enum.split(fleets, 3)

    try do
      for fleet <- fleets, do: Fleet.script(fleet, "eth_blockNumber", [], {:answer, @head})
      tenant = Tenant.open!(fleets)

      try do
        observe_heads(tenant, fleets)

        for fleet <- full_nodes,
            do: Fleet.script(fleet, "eth_getBalance", [], {:error, -32_000, @pruned})

        Fleet.script(archive, "eth_getBalance", [], {:answer, "0x20"})
        {response, sends} = call(tenant, fleets, "eth_getBalance", [@address, @head])
        assert response.body["error"], inspect(response.body)
        refute response.body["result"]
        assert names(sends) == Enum.map(full_nodes, & &1.name)
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp journey(count, scenario) do
    fleets = for n <- 1..count, do: Fleet.start!(self(), "retry-#{n}")

    try do
      tenant = Tenant.open!(fleets)

      try do
        scenario.(tenant, fleets)
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp observe_heads(tenant, fleets) do
    topic = Lasso.Topics.block_sync(tenant.profile, 31_337)
    :ok = Phoenix.PubSub.subscribe(Lasso.PubSub, topic)
    profile = tenant.profile

    try do
      for fleet <- fleets do
        provider = fleet.name
        pinned = %{rpc_url: tenant.rpc_url <> "?provider_override=" <> provider}
        {response, _sends} = call(pinned, fleets, "eth_blockNumber", [])
        assert response.body["result"] == @head
        assert_receive %HeadObserved{profile: ^profile, provider_id: ^provider}
      end
    after
      Phoenix.PubSub.unsubscribe(Lasso.PubSub, topic)
    end
  end

  defp call(tenant, fleets, method, params) do
    Settle.closed(
      fn -> Rpc.call(Tenant.credentials(tenant), method, params) end,
      fleets,
      %{method: method, params: params}
    )
  end

  defp sent(fleets, cursors, method) do
    Enum.zip(fleets, cursors)
    |> Enum.flat_map(fn {fleet, cursor} -> fleet |> Fleet.drain() |> Enum.drop(cursor) end)
    |> Enum.filter(&(&1.request["method"] == method))
  end

  defp names(reports), do: Enum.map(reports, & &1.fleet)
end
