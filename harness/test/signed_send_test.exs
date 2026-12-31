defmodule Lasso.Test.Harness.SignedSendTest do
  use ExUnit.Case, async: false

  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.Test.Harness.{Fallback, Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-failover-10"]

  # Each signed send over an HTTP request, a batch item and a client WebSocket: what the client
  # receives, how many times each upstream receives the signed bytes, and that no response
  # stays charged once the client has its reply.

  @send "eth_sendRawTransaction"
  @sync "eth_sendRawTransactionSync"
  @signed_only "lasso_fixtureSubmit"
  @lookup "eth_getTransactionByHash"
  # A signed EIP-1559 transfer on chain 31337 from scripts/trial/tx.mjs's test key. Its
  # complete envelope is what classifies `lasso_fixtureSubmit` as a signed send.
  @raw "0x02f86d827a6980843b9aca00850df84758008252089400000000000000000000000000000000c0ffee0280" <>
         "80c080a077259c0963d9a3010b42e879b2c00396770ed3cbf653234834de51402a135ef5a029d91af834" <>
         "d580356ada8394390e09bf60bfa665fc4ddcf916f2aad4696c5f29"
  @indeterminate "Upstream dispatch outcome is indeterminate"
  @underpriced {:error, -32_000, "replacement transaction underpriced"}

  setup do
    previous = Application.get_env(:lasso, :method_timeouts, %{})
    timeouts = Map.new([@send, @sync, @signed_only], &{&1, 1_500})
    Application.put_env(:lasso, :method_timeouts, Map.merge(previous, timeouts))
    on_exit(fn -> Application.put_env(:lasso, :method_timeouts, previous) end)
    :ok
  end

  test "a send the first upstream accepts over HTTP", do: accepted(:http)
  test "a send the first upstream accepts over a batch item", do: accepted(:batch)
  test "a send the first upstream accepts over a client WebSocket", do: accepted(:ws)

  test "a send rejected by the first upstream is accepted by the next over HTTP",
    do: failed_over(:http)

  test "a send rejected by the first upstream is accepted by the next over a batch item",
    do: failed_over(:batch)

  test "a send rejected by the first upstream is accepted by the next over a client WebSocket",
    do: failed_over(:ws)

  test "already known and nonce too low are confirmed by hash lookup over HTTP",
    do: confirmed(:http)

  test "already known and nonce too low are confirmed by hash lookup over a batch item",
    do: confirmed(:batch)

  test "already known and nonce too low are confirmed by hash lookup over a client WebSocket",
    do: confirmed(:ws)

  test "a sync send held past its attempt deadline is sent once and ends indeterminate over HTTP",
    do: sync_held(:http)

  test "a sync send held past its attempt deadline is sent once and ends indeterminate over a batch item",
    do: sync_held(:batch)

  test "a sync send held past its attempt deadline is sent once and ends indeterminate over a client WebSocket",
    do: sync_held(:ws)

  test "a signed send that timed out answers the same after a republish while time remains" do
    # The attempt ends at 60% of this, which leaves the republish 2 seconds.
    limit_method(@send, 5_000)

    for {step, routes} <- [{fn _, _ -> :ok end, :current}, {&Tenant.replace!/2, :republished}] do
      {error, ^routes} = timed_out(@send, fn tenant, fleets, _cursor -> step.(tenant, fleets) end)
      assert %{"code" => -32_007, "message" => "Request timeout", "data" => data} = error
      assert data["next_action"] == "It is safe to resend the same signed transaction."
    end
  end

  # Only sent reads answer past the deadline as the fallback would without a republish.
  test "a signed send past its deadline is sent once and keeps its own answers" do
    late = fn step ->
      timed_out(@send, fn tenant, fleets, cursor ->
        step.(tenant, fleets)
        Fallback.pass_deadline(cursor)
      end)
    end

    {current, :current} = late.(fn _, _ -> :ok end)
    assert %{"code" => -32_007, "message" => "Request timeout"} = current
    assert current["data"]["next_action"] =~ "safe to resend the same signed transaction"

    {republished, :republished} = late.(&Tenant.replace!/2)
    assert %{"code" => -32_000, "message" => "Request deadline exhausted"} = republished
    assert republished["data"]["next_action"] =~ "Check this transaction's hash"
  end

  test "a sync send that timed out looks for no other provider" do
    assert {%{"code" => -32_000, "message" => @indeterminate}, :not_read} =
             timed_out(@sync, fn _, _, _ -> :ok end)
  end

  test "a signed send whose connection closes is sent once and ends indeterminate over HTTP",
    do: connection_closed(:http)

  test "a signed send whose connection closes is sent once and ends indeterminate over a batch item",
    do: connection_closed(:batch)

  test "a signed send whose connection closes is sent once and ends indeterminate over a client WebSocket",
    do: connection_closed(:ws)

  test "a signed send answered 503 with a JSON-RPC error body is sent once and ends indeterminate over HTTP",
    do: gateway_unavailable(:http)

  test "a signed send answered 503 with a JSON-RPC error body is sent once and ends indeterminate over a batch item",
    do: gateway_unavailable(:batch)

  test "a signed send answered 503 with a JSON-RPC error body is sent once and ends indeterminate over a client WebSocket",
    do: gateway_unavailable(:ws)

  test "a signed send answered 503 with used-up allowance wording is sent once and ends indeterminate over HTTP" do
    journey(2, fn tenant, [first, second] = fleets ->
      spent = %{
        error: %{code: -32_000, message: "Monthly request quota exceeded. Upgrade your plan."}
      }

      Fleet.script(first, @signed_only, [], {:status, 503, [], spent})
      Fleet.script(second, @signed_only, [], {:answer, hash()})

      {body, sends} = send_through(tenant, fleets, @signed_only, :http)
      assert body["error"]["message"] == @indeterminate, inspect(body)
      assert sends == [{first.name, @signed_only}]
    end)
  end

  test "a signed send answered 200 with used-up allowance wording is sent once and returns that refusal over HTTP",
    do: allowance_refused(200)

  test "a signed send answered 500 with used-up allowance wording is sent once and returns that refusal over HTTP",
    do: allowance_refused(500)

  test "a signed send answered 503 by a shared provider whose rule matches the body is sent once and ends indeterminate" do
    journey(2, fn tenant, [first, _second] = fleets ->
      rule = %{
        "code" => -32_000,
        "message_contains" => "service unavailable",
        "category" => "rate_limit"
      }

      providers = %{first.name => %{"capabilities" => %{"error_rules" => [rule]}}}
      Tenant.replace!(tenant, fleets, providers: providers)
      sibling = Tenant.open!([first])

      try do
        gateway_unavailable(tenant, fleets, :http)
      after
        Tenant.close!(sibling)
      end
    end)
  end

  test "a signed send answered 503 by a single-profile provider whose rule reads it as a server error returns that error after one send" do
    journey(2, fn tenant, [first, second] = fleets ->
      rule = %{
        "code" => -32_000,
        "message_contains" => "service unavailable",
        "category" => "server_error"
      }

      providers = %{first.name => %{"capabilities" => %{"error_rules" => [rule]}}}
      Tenant.replace!(tenant, fleets, providers: providers)
      unavailable = %{error: %{code: -32_000, message: "Service unavailable"}}
      Fleet.script(first, @signed_only, [], {:status, 503, [], unavailable})
      Fleet.script(second, @signed_only, [], {:answer, hash()})

      {body, sends} = send_through(tenant, fleets, @signed_only, :http)
      assert body["error"], inspect(body)
      refute body["error"]["message"] == @indeterminate, inspect(body)
      assert sends == [{first.name, @signed_only}]
    end)
  end

  test "a captured send route keeps its last dispatched error over HTTP", do: captured(:http)

  test "a captured send route keeps its last dispatched error over a batch item",
    do: captured(:batch)

  test "a captured send route keeps its last dispatched error over a client WebSocket",
    do: captured(:ws)

  test "a send that spends its cap of three reaches no fourth upstream over HTTP",
    do: send_cap(:http)

  test "a send that spends its cap of three reaches no fourth upstream over a batch item",
    do: send_cap(:batch)

  test "a send that spends its cap of three reaches no fourth upstream over a client WebSocket",
    do: send_cap(:ws)

  test "a send whose third attempt returns an invalid body or times out serves that attempt's error at the cap over HTTP",
    do: cap_attempt_error(:http)

  test "a send whose third attempt returns an invalid body or times out serves that attempt's error at the cap over a batch item",
    do: cap_attempt_error(:batch)

  test "a send whose third attempt returns an invalid body or times out serves that attempt's error at the cap over a client WebSocket",
    do: cap_attempt_error(:ws)

  test "a send that reaches its cap with a candidate left counts no pop of that candidate" do
    journey(4, fn tenant, fleets ->
      for fleet <- fleets, do: Fleet.script(fleet, @send, [], @underpriced)
      terminal = Settle.listen([:lasso, :rpc, :request, :terminal])

      try do
        metered = %{tenant | rpc_url: tenant.rpc_url <> "?include_meta=body"}
        {body, sends} = send_through(metered, fleets, @send, :http)
        assert body["error"]["message"] == "replacement transaction underpriced", inspect(body)
        assert sends == Enum.map(Enum.take(fleets, 3), &{&1.name, @send})
        assert body["lasso_meta"]["retries"] == 2, inspect(body["lasso_meta"])

        {_, _, metadata} =
          Settle.event(
            terminal,
            &(&1.profile == tenant.profile and &1.method == @send and
                &1.request_origin == :client),
            5_000
          )

        assert {metadata.failovers, metadata.candidate_admission_count, metadata.dispatch_count} ==
                 {2, 3, 3}
      after
        Settle.unlisten(terminal)
      end
    end)
  end

  test "an uncaptured send with no route left serves its last dispatched error with that error's retry flag" do
    for ingress <- [:http, :batch, :ws] do
      journey(2, fn tenant, [first, second] = fleets ->
        Fleet.script(first, @send, [], @underpriced)
        Fleet.script(second, @send, [], {:status, 200, [], "<html>nope</html>"})

        {body, sends} = send_through(tenant, fleets, @send, ingress)

        assert %{"code" => -32_000, "message" => "Invalid upstream response", "data" => data} =
                 body["error"],
               inspect({ingress, body})

        assert data["retryable"] == true, inspect({ingress, body})
        assert sends == [{first.name, @send}, {second.name, @send}]
      end)
    end
  end

  test "a captured send with no route left serves its last dispatched error with that error's retry flag" do
    for ingress <- [:http, :batch, :ws] do
      journey(2, fn tenant, [public, relay] = fleets ->
        Tenant.replace!(tenant, fleets,
          providers: %{relay.name => %{"role" => "reserved"}},
          chain: %{"routes" => %{"sends" => %{"only" => [relay.name]}}}
        )

        Fleet.script(public, @send, [], {:answer, hash()})
        Fleet.script(relay, @send, [], {:status, 200, [], "<html>nope</html>"})

        {body, sends} = send_through(tenant, fleets, @send, ingress)

        assert %{"code" => -32_000, "message" => "Invalid upstream response", "data" => data} =
                 body["error"],
               inspect({ingress, body})

        assert data["retryable"] == true, inspect({ingress, body})
        assert sends == [{relay.name, @send}]
      end)
    end
  end

  test "a caller that leaves mid-send leaves the send on its one upstream over HTTP",
    do: abandoned(:http)

  test "a caller that leaves mid-send leaves the send on its one upstream over a batch item",
    do: abandoned(:batch)

  test "a caller that leaves mid-send leaves the send on its one upstream over a client WebSocket",
    do: abandoned(:ws)

  defp accepted(ingress) do
    journey(2, fn tenant, [first, _second] = fleets ->
      Fleet.script(first, @send, [], {:answer, hash()})

      {body, sends} = send_through(tenant, fleets, @send, ingress)
      assert body["result"] == hash(), inspect(body)
      assert sends == [{first.name, @send}]
      assert lookups(fleets) == []
    end)
  end

  defp failed_over(ingress) do
    journey(2, fn tenant, [first, second] = fleets ->
      Fleet.script(first, @send, [], @underpriced)
      Fleet.script(second, @send, [], {:answer, hash()})

      {body, sends} = send_through(tenant, fleets, @send, ingress)
      assert body["result"] == hash(), inspect(body)
      assert sends == [{first.name, @send}, {second.name, @send}]
      assert lookups(fleets) == []
    end)
  end

  defp confirmed(ingress) do
    for message <- ["already known", "nonce too low"] do
      journey(2, fn tenant, [first, _second] = fleets ->
        Fleet.script(first, @send, [], {:error, -32_000, message})
        Fleet.script(first, @lookup, [], {:answer, %{hash: hash()}})

        {body, sends} = send_through(tenant, fleets, @send, ingress)
        assert body["result"] == hash(), inspect({message, body})
        assert sends == [{first.name, @send}]
        assert lookups(fleets) == [first.name]
      end)
    end
  end

  defp sync_held(ingress) do
    journey(2, fn tenant, [first, second] = fleets ->
      Fleet.script(first, @sync, [{:hold, :sync_held}])
      Fleet.script(second, @sync, [], {:answer, hash()})

      {body, sends} = send_through(tenant, fleets, @sync, ingress)
      assert body["error"]["message"] == @indeterminate, inspect(body)
      assert sends == [{first.name, @sync}]
    end)
  end

  # The error of a send its only upstream receives and never answers, sent once. `step` runs
  # before the send looks for another provider.
  defp timed_out(method, step) do
    journey(1, fn tenant, [upstream] = fleets ->
      token = make_ref()
      cursors = cursors(fleets)
      Fleet.script(upstream, method, [{:hold, token}], {:answer, hash()})

      try do
        {%{body: %{"error" => error}}, routes} =
          Fallback.before_read(tenant, method, 2, &step.(tenant, fleets, &1), fn ->
            Rpc.call(tenant, method, [@raw], receive_timeout: 15_000)
          end)

        assert arrivals(fleets, cursors) == [{upstream.name, method}]
        {error, routes}
      after
        Fleet.release(upstream, token, {:answer, hash()})
      end
    end)
  end

  defp limit_method(method, timeout_ms) do
    timeouts = Application.fetch_env!(:lasso, :method_timeouts)
    Application.put_env(:lasso, :method_timeouts, Map.put(timeouts, method, timeout_ms))
  end

  defp connection_closed(ingress) do
    journey(2, fn tenant, [first, second] = fleets ->
      Fleet.script(first, @signed_only, [], {:disconnect, 1011})
      Fleet.script(second, @signed_only, [], {:answer, hash()})

      {body, sends} = send_through(tenant, fleets, @signed_only, ingress)
      assert body["error"]["message"] == @indeterminate, inspect(body)
      assert sends == [{first.name, @signed_only}]
    end)
  end

  defp allowance_refused(status) do
    journey(2, fn tenant, [first, second] = fleets ->
      spent = %{error: %{code: -32_000, message: "Insufficient credits"}}
      Fleet.script(first, @signed_only, [], {:status, status, [], spent})
      Fleet.script(second, @signed_only, [], {:answer, hash()})

      {body, sends} = send_through(tenant, fleets, @signed_only, :http)
      assert %{"code" => -32_000, "message" => "Insufficient credits"} = body["error"]
      assert sends == [{first.name, @signed_only}]
    end)
  end

  defp gateway_unavailable(ingress), do: journey(2, &gateway_unavailable(&1, &2, ingress))

  defp gateway_unavailable(tenant, [first, second] = fleets, ingress) do
    unavailable = %{error: %{code: -32_000, message: "Service unavailable"}}
    Fleet.script(first, @signed_only, [], {:status, 503, [], unavailable})
    Fleet.script(second, @signed_only, [], {:answer, hash()})

    {body, sends} = send_through(tenant, fleets, @signed_only, ingress)
    assert body["error"]["message"] == @indeterminate, inspect(body)
    assert sends == [{first.name, @signed_only}]
  end

  defp captured(ingress) do
    journey(2, fn tenant, [public, relay] = fleets ->
      budget = %{"request_budget" => %{"requests_per_second" => 0.0833, "burst" => 1}}
      Tenant.replace!(tenant, fleets, routed(relay, %{public.name => budget}))
      Fleet.script(public, "eth_getBalance", [], {:answer, "0x42"})

      assert Rpc.call(
               %{rpc_url: tenant.rpc_url <> "?provider=" <> public.name},
               "eth_getBalance",
               ["0x0000000000000000000000000000000000000001", "latest"]
             ).body["result"] == "0x42"

      Fleet.script(relay, @send, [], {:error, -32_005, "relay quota", %{retry_after_ms: 1234}})

      {body, sends} = send_through(tenant, fleets, @send, ingress)
      assert %{"code" => -32_005, "message" => "relay quota", "data" => data} = body["error"]
      assert data["retry_after_ms"] == 1234

      assert data["route"] == %{
               "key" => "sends",
               "mode" => "prefer",
               "providers" => [relay.name]
             }

      assert sends == [{relay.name, @send}]
    end)
  end

  defp send_cap(ingress) do
    journey(4, fn tenant, fleets ->
      for fleet <- fleets, do: Fleet.script(fleet, @send, [], @underpriced)

      {body, sends} = send_through(tenant, fleets, @send, ingress)
      assert body["error"]["message"] == "replacement transaction underpriced", inspect(body)
      assert sends == Enum.map(Enum.take(fleets, 3), &{&1.name, @send})
    end)
  end

  defp cap_attempt_error(ingress) do
    for {last, code, message} <- [
          {{:status, 200, [], "<html>nope</html>"}, -32_000, "Invalid upstream response"},
          {{:hold, :cap_held}, -32_007, "Request timeout"}
        ] do
      journey(4, fn tenant, [first, second, third, fourth] = fleets ->
        Fleet.script(first, @send, [], @underpriced)
        Fleet.script(second, @send, [], @underpriced)
        Fleet.script(third, @send, [last])
        Fleet.script(fourth, @send, [], {:answer, hash()})

        {body, sends} = send_through(tenant, fleets, @send, ingress)
        assert %{"code" => ^code, "message" => ^message} = body["error"], inspect(body)
        assert sends == Enum.map(Enum.take(fleets, 3), &{&1.name, @send})
      end)
    end
  end

  defp abandoned(ingress) do
    journey(2, fn tenant, [first, second] = fleets ->
      Fleet.script(first, @send, [{:hold, :abandoned}])
      Fleet.script(second, @send, [], {:answer, hash()})
      cursors = cursors(fleets)
      baseline = UpstreamAdmission.stats().response_bytes
      terminal = Settle.listen([:lasso, :rpc, :request, :terminal])

      try do
        close = open_send(tenant, ingress)
        pid = first.pid
        assert_receive {:fleet, ^pid, %{action: {:hold, :abandoned}}}, 5_000
        close.()

        Settle.event(
          terminal,
          &(&1.profile == tenant.profile and &1.method == @send and
              &1.request_origin == :client),
          5_000
        )

        Fleet.release(first, :abandoned, {:answer, hash()})
        assert arrivals(fleets, cursors) == [{first.name, @send}]
        assert_released(baseline)
      after
        Settle.unlisten(terminal)
      end
    end)
  end

  defp journey(count, scenario) do
    fleets =
      for name <- Enum.take(["public", "relay", "third", "fourth"], count),
          do: Fleet.start!(self(), name)

    try do
      for fleet <- fleets, do: Fleet.script(fleet, @lookup, [], {:answer, nil})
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

  defp routed(relay, providers),
    do: [
      providers:
        Map.update(
          providers,
          relay.name,
          %{"role" => "reserved"},
          &Map.put(&1, "role", "reserved")
        ),
      chain: %{"routes" => %{"sends" => %{"prefer" => [relay.name]}}}
    ]

  # Sends one request and returns the client's reply with every signed send the upstreams
  # received, checking that no response stays charged while a socket client is still open.
  defp send_through(tenant, fleets, method, ingress) do
    cursors = cursors(fleets)
    baseline = UpstreamAdmission.stats().response_bytes
    body = reply(tenant, method, ingress, baseline)
    {body, arrivals(fleets, cursors)}
  end

  defp reply(tenant, method, :http, baseline) do
    response = Rpc.call(tenant, method, [@raw])
    assert response.status == 200
    assert_released(baseline)
    response.body
  end

  defp reply(tenant, method, :batch, baseline) do
    item = %{jsonrpc: "2.0", id: 1, method: method, params: [@raw]}

    response =
      Finch.build(
        :post,
        tenant.rpc_url,
        [{"content-type", "application/json"}],
        Jason.encode!([item])
      )
      |> Finch.request!(Lasso.Finch, receive_timeout: 5_000)

    assert response.status == 200
    assert [%{"id" => 1} = body] = Jason.decode!(response.body)
    assert_released(baseline)
    body
  end

  defp reply(tenant, method, :ws, baseline) do
    wire = Rpc.wire!(ws_url(tenant))
    ref = wire.reference

    try do
      Rpc.send!(wire, method, [@raw])
      assert_receive {:rpc_frame, ^ref, {:text, text}}, 5_000
      assert_released(baseline)
      Jason.decode!(text)
    after
      Rpc.close!(wire)
    end
  end

  defp open_send(tenant, :ws) do
    wire = Rpc.wire!(ws_url(tenant))
    Rpc.send!(wire, @send, [@raw])
    fn -> Rpc.close!(wire) end
  end

  defp open_send(tenant, ingress) do
    uri = URI.parse(tenant.rpc_url)
    item = %{jsonrpc: "2.0", id: 1, method: @send, params: [@raw]}
    body = Jason.encode!(if ingress == :batch, do: [item], else: item)
    path = if uri.query, do: uri.path <> "?" <> uri.query, else: uri.path
    {:ok, socket} = :gen_tcp.connect(String.to_charlist(uri.host), uri.port, active: false)

    :ok =
      :gen_tcp.send(socket, [
        ["POST ", path, " HTTP/1.1\r\nHost: ", uri.host, "\r\n"],
        ["Content-Type: application/json\r\nContent-Length: "],
        [Integer.to_string(byte_size(body)), "\r\n\r\n", body]
      ])

    fn -> :gen_tcp.close(socket) end
  end

  defp assert_released(baseline) do
    Settle.await(
      "response bytes return to baseline",
      fn ->
        actual = UpstreamAdmission.stats().response_bytes

        if actual <= baseline,
          do: {:ok, actual},
          else: {:error, %{baseline: baseline, actual: actual}}
      end,
      1_000
    )
  end

  # A send cut off before its adapter wrote may still write afterwards, so arrivals are read
  # once the upstreams have had time to receive a late write.
  defp arrivals(fleets, cursors) do
    Process.sleep(300)

    Enum.zip(fleets, cursors)
    |> Enum.flat_map(fn {fleet, cursor} -> Enum.drop(Fleet.drain(fleet), cursor) end)
    |> Enum.filter(&(&1.request["method"] in [@send, @sync, @signed_only]))
    |> Enum.map(&{&1.fleet, &1.request["method"]})
  end

  defp lookups(fleets) do
    fleets
    |> Enum.flat_map(&Fleet.drain/1)
    |> Enum.filter(&(&1.request["method"] == @lookup))
    |> Enum.map(& &1.fleet)
  end

  defp cursors(fleets), do: Enum.map(fleets, &length(Fleet.drain(&1)))

  defp ws_url(tenant),
    do:
      tenant.rpc_url |> String.replace("http://", "ws://") |> String.replace("/rpc/", "/ws/rpc/")

  defp hash do
    "0x" <> raw = @raw
    "0x" <> Base.encode16(ExKeccak.hash_256(Base.decode16!(raw, case: :mixed)), case: :lower)
  end
end
