defmodule Lasso.Test.Harness.RawSendFailoverTest do
  use ExUnit.Case, async: false
  alias Lasso.Config.MethodPolicy
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-failover-6"]

  @send "eth_sendRawTransaction"
  @lookup "eth_getTransactionByHash"
  @raw "0x02f86c0180843b9aca0082520894111111111111111111111111111111111111111180c0"
  @address "0x0000000000000000000000000000000000000001"
  @retry "It is safe to resend the same signed transaction."
  @stop "Check this transaction's hash for a receipt before signing a new one, then address the cause in the error message before retrying."

  # A send budget a loaded host cannot spend before reaching a held lookup.
  setup do
    previous = Application.get_env(:lasso, :method_timeouts, %{})
    Application.put_env(:lasso, :method_timeouts, Map.put(previous, @send, 2_000))
    on_exit(fn -> Application.put_env(:lasso, :method_timeouts, previous) end)
    :ok
  end

  test "a send the first upstream broadcast returns its hash when the second says already known" do
    journey(2, fn tenant, [first, second] = fleets ->
      Fleet.script(first, @send, [], {:error, -32_000, "internal server error"})
      Fleet.script(second, @send, [], {:error, -32_000, "already known"})
      Fleet.script(second, @lookup, [], {:answer, %{hash: hash()}})

      {body, sends, lookups} = submit(tenant, fleets)
      assert body["result"] == hash(), inspect(body)
      refute body["error"]
      assert_sends(sends, [first.name, second.name])
      assert_lookup(lookups, second.name)
    end)
  end

  test "an unlisted rejection after the broadcast still returns the hash the lookup finds" do
    journey(2, fn tenant, [first, second] = fleets ->
      Fleet.script(first, @send, [], {:error, -32_000, "internal server error"})
      Fleet.script(second, @send, [], {:error, -32_010, "submission refused by gateway"})
      Fleet.script(second, @lookup, [], {:answer, %{hash: hash()}})

      {body, sends, lookups} = submit(tenant, fleets)
      assert body["result"] == hash(), inspect(body)
      refute body["error"]
      assert_sends(sends, [first.name, second.name])
      assert_lookup(lookups, second.name)
    end)
  end

  test "a send the first upstream rate limits succeeds on the second without a lookup" do
    journey(2, fn tenant, [first, second] = fleets ->
      Fleet.script(first, @send, [], {:status, 429, [], "Too Many Requests"})
      Fleet.script(second, @send, [], {:answer, hash()})

      {body, sends, lookups} = submit(tenant, fleets)
      assert body["result"] == hash(), inspect(body)
      refute body["error"]
      assert_sends(sends, [first.name, second.name])
      assert lookups == []
    end)
  end

  test "a send refused with bare quota wording rests its upstream and looks up no hash there" do
    journey(2, fn tenant, [first, second] = fleets ->
      refusal = {:error, -32_000, "quota exceeded", %{retry_after_ms: 5_000}}
      Fleet.script(first, @send, [], refusal)
      Fleet.script(second, @send, [], {:answer, hash()})

      {body, sends, lookups} = submit(tenant, fleets)
      assert body["result"] == hash(), inspect(body)
      assert_sends(sends, [first.name, second.name])
      assert lookups == []

      params = [@address, "latest"]

      {response, reads} =
        Settle.closed(
          fn -> Rpc.call(tenant, "eth_getBalance", params) end,
          fleets,
          %{method: "eth_getBalance", params: params}
        )

      assert %{status: 200} = response
      assert Enum.map(reads, & &1.fleet) == [second.name]
    end)
  end

  test "a refused send leaves three sends for the remaining upstreams" do
    for transport <- [:http, :ws],
        refusal <- [
          {:status, 429, [], "Too Many Requests"},
          {:error, -32_601, "the method eth_sendRawTransaction does not exist"}
        ] do
      journey(4, fn tenant, [refused, second, third, fourth] = fleets ->
        Fleet.script(refused, @send, [], refusal)
        Fleet.script(second, @send, [], {:error, -32_000, "replacement transaction underpriced"})
        Fleet.script(third, @send, [], {:error, -32_000, "replacement transaction underpriced"})
        Fleet.script(fourth, @send, [], {:answer, hash()})

        {body, sends, lookups} = submit(tenant, fleets, transport)
        assert body["result"] == hash(), inspect(body)
        refute body["error"]
        assert_sends(sends, [refused.name, second.name, third.name, fourth.name])
        assert lookups == []
      end)
    end
  end

  test "a send Lasso's own budget refuses is never sent there and spends no try" do
    journey(4, fn tenant, [spent, second, third, fourth] = fleets ->
      spend_budgets!(tenant, fleets, [spent])
      Fleet.script(second, @send, [], {:error, -32_000, "replacement transaction underpriced"})
      Fleet.script(third, @send, [], {:error, -32_000, "replacement transaction underpriced"})
      Fleet.script(fourth, @send, [], {:answer, hash()})

      {body, sends, lookups} = submit(tenant, fleets)
      assert body["result"] == hash(), inspect(body)
      assert_sends(sends, [second.name, third.name, fourth.name])
      assert lookups == []
    end)

    journey(2, fn tenant, fleets ->
      spend_budgets!(tenant, fleets, fleets)

      {body, sends, lookups} = submit(tenant, fleets)
      assert %{"code" => -32_005, "data" => data} = body["error"], inspect(body)
      assert data["reason"] == "upstream_request_budget_exhausted"
      assert data["retry_after_ms"] > 0
      assert_retry(body)
      assert sends == []
      assert lookups == []
    end)

    journey(2, fn tenant, [primary, spent] = fleets ->
      spend_budgets!(tenant, fleets, [spent])
      Fleet.script(primary, @send, [], {:error, -32_000, "internal server error"})

      {body, sends, lookups} = submit(tenant, fleets)
      refute body["error"]["data"]["reason"] == "upstream_request_budget_exhausted", inspect(body)
      assert body["error"]["data"]["upstream_attempts"] == 1
      assert_sends(sends, [primary.name])
      assert_lookup(lookups, primary.name)
    end)

    journey(2, fn tenant, [spent, other] = fleets ->
      spend_budgets!(tenant, fleets, [spent])
      Fleet.script(other, @send, [], {:error, -32_000, "nonce too low"})

      {body, sends, lookups} = submit(tenant, fleets)
      assert %{"message" => "nonce too low", "data" => data} = body["error"], inspect(body)
      assert data["next_action"] == @stop
      assert_sends(sends, [other.name])
      assert_lookup(lookups, other.name)
    end)
  end

  test "a plaintext stop-list rejection in an HTTP 500 body stops at the first upstream" do
    for body <- [
          "insufficient funds for gas * price + value",
          "intrinsic gas too low",
          "nonce too high"
        ] do
      journey(2, fn tenant, [first, second] = fleets ->
        Fleet.script(first, @send, [], {:status, 500, [], body})
        Fleet.script(second, @send, [], {:answer, hash()})

        {response, sends, lookups} = submit(tenant, fleets)
        assert %{"code" => -32_000, "data" => %{"retryable" => false}} = response["error"]
        refute response["result"]
        assert_sends(sends, [first.name])
        assert_lookup(lookups, first.name)
      end)
    end
  end

  test "a possible broadcast is confirmed on its own upstream before a later nonce too low stands" do
    confirm_possible_broadcast("nonce too low")
  end

  test "a possible broadcast is confirmed on its own upstream before a later already known stands" do
    confirm_possible_broadcast("already known")
  end

  test "an unanswered lookup of a possible broadcast ends indeterminate instead of rejected" do
    owner = self()
    previous = Application.get_env(:lasso, :outcome_callback)

    Application.put_env(:lasso, :outcome_callback, fn outcome ->
      send(owner, {:outcome, outcome})
    end)

    on_exit(fn -> Application.put_env(:lasso, :outcome_callback, previous) end)

    for transport <- [:http, :ws],
        lookup <- [
          {:error, -32_000, "transaction indexing is in progress"},
          {:status, 503, [], "lookup unavailable"},
          {:disconnect, 1011}
        ] do
      journey(2, fn tenant, [primary, backup] = fleets ->
        Fleet.script(primary, @send, [], {:error, -32_000, "internal server error"})
        Fleet.script(primary, @lookup, [], lookup)
        Fleet.script(backup, @send, [], {:error, -32_000, "nonce too low"})
        {body, sends, lookups} = submit(tenant, fleets, transport)

        assert_receive {:outcome,
                        %{
                          method: @send,
                          ingress_transport: ^transport,
                          billable?: false,
                          upstream_kind: nil,
                          served_provider: nil,
                          attempts: 2
                        }},
                       1_000

        assert_indeterminate(body)
        assert_sends(sends, [primary.name, backup.name])
        assert_lookups(lookups, [primary.name, backup.name])
      end)
    end
  end

  # The fixture fleets answer every send at once, so the request starts its
  # lookups with nearly all of its deadline left. A lookup held past that
  # deadline can only end at the request's own deadline. Twice the deadline is
  # far above it yet still below the test timeout, so the bound fails only when
  # a lookup outlives the request instead of on a slow host.
  test "a possible broadcast whose lookup outlives the deadline ends indeterminate in time" do
    for transport <- [:http, :ws] do
      journey(2, fn tenant, [primary, backup] = fleets ->
        deadline_ms = MethodPolicy.timeout_for(@send)
        token = make_ref()
        Fleet.script(primary, @send, [], {:error, -32_000, "internal server error"})
        Fleet.script(primary, @lookup, [{:hold, token}])
        Fleet.script(backup, @send, [], {:error, -32_000, "nonce too low"})
        started = System.monotonic_time(:millisecond)
        {body, sends, lookups} = submit(tenant, fleets, transport, 2 * deadline_ms)
        elapsed_ms = System.monotonic_time(:millisecond) - started
        assert :ok = Fleet.release(primary, token, {:answer, nil})
        assert_indeterminate(body)
        assert elapsed_ms < 2 * deadline_ms
        assert_sends(sends, [primary.name, backup.name])
        assert_lookups(lookups, [primary.name, backup.name])
      end)
    end
  end

  # Each send may spend at most 60% of the time left, which reserves time for
  # lookups after any number of answered sends. The last upstream's lookup is
  # asked first; held, it spends every millisecond the request has left, so the
  # earlier possible broadcast is never asked and its outcome stays unknown. The
  # response still ends at the request deadline, under the same twice-the-deadline
  # bound as the held lookup above.
  test "a possible broadcast left no time to look up ends indeterminate unasked" do
    for transport <- [:http, :ws] do
      journey(2, fn tenant, [primary, backup] = fleets ->
        deadline_ms = MethodPolicy.timeout_for(@send)
        token = make_ref()
        Fleet.script(primary, @send, [], {:error, -32_000, "internal server error"})
        Fleet.script(backup, @send, [], {:error, -32_000, "nonce too low"})
        Fleet.script(backup, @lookup, [{:hold, token}])
        started = System.monotonic_time(:millisecond)
        {body, sends, lookups} = submit(tenant, fleets, transport, 2 * deadline_ms)
        elapsed_ms = System.monotonic_time(:millisecond) - started
        assert :ok = Fleet.release(backup, token, {:answer, nil})
        assert_indeterminate(body)
        assert elapsed_ms < 2 * deadline_ms
        assert_sends(sends, [primary.name, backup.name])
        assert_lookups(lookups, [backup.name])
      end)
    end
  end

  test "a lookup returning another transaction's hash is unknown, never a confirmation" do
    other = %{hash: "0x" <> String.duplicate("cd", 32), blockHash: nil}

    for transport <- [:http, :ws], mismatched <- [0, 1] do
      journey(2, fn tenant, [primary, backup] = fleets ->
        Fleet.script(primary, @send, [], {:error, -32_000, "internal server error"})
        Fleet.script(backup, @send, [], {:error, -32_000, "nonce too low"})
        Fleet.script(Enum.at(fleets, mismatched), @lookup, [], {:answer, other})
        {body, sends, lookups} = submit(tenant, fleets, transport)
        assert_indeterminate(body)
        refute Jason.encode!(body) =~ other.hash
        assert_sends(sends, [primary.name, backup.name])
        assert_lookups(lookups, [primary.name, backup.name])
      end)
    end

    for transport <- [:http, :ws] do
      journey(1, fn tenant, [primary] = fleets ->
        Fleet.script(primary, @send, [], {:error, -32_000, "nonce too low"})
        Fleet.script(primary, @lookup, [], {:answer, other})
        {body, sends, lookups} = submit(tenant, fleets, transport)
        assert %{"code" => -32_000, "message" => "nonce too low", "data" => data} = body["error"]
        assert data["next_action"] == @stop
        refute body["result"]
        assert_sends(sends, [primary.name])
        assert_lookup(lookups, primary.name)
      end)
    end
  end

  test "a stop stands once every send that may have broadcast reports the hash absent" do
    for transport <- [:http, :ws] do
      journey(2, fn tenant, [primary, backup] = fleets ->
        Fleet.script(primary, @send, [], {:error, -32_000, "internal server error"})
        Fleet.script(backup, @send, [], {:error, -32_000, "nonce too low"})
        {body, sends, lookups} = submit(tenant, fleets, transport)
        assert %{"code" => -32_000, "message" => "nonce too low", "data" => data} = body["error"]
        assert data["next_action"] == @stop
        assert_sends(sends, [primary.name, backup.name])
        assert_lookups(lookups, [primary.name, backup.name])
      end)
    end
  end

  test "a stop after recognized rejections or a single send keeps its one lookup" do
    for transport <- [:http, :ws] do
      journey(2, fn tenant, [primary, backup] = fleets ->
        Fleet.script(
          primary,
          @send,
          [],
          {:error, -32_000, "replacement transaction underpriced"}
        )

        Fleet.script(primary, @lookup, [], {:error, -32_000, "lookup unavailable"})
        Fleet.script(backup, @send, [], {:error, -32_000, "nonce too low"})
        {body, sends, lookups} = submit(tenant, fleets, transport)
        assert body["error"]["message"] == "nonce too low"
        assert_sends(sends, [primary.name, backup.name])
        assert_lookup(lookups, backup.name)
      end)

      journey(1, fn tenant, [primary] = fleets ->
        Fleet.script(primary, @send, [], {:error, -32_000, "nonce too low"})
        {body, sends, lookups} = submit(tenant, fleets, transport)
        assert %{"code" => -32_000, "message" => "nonce too low", "data" => data} = body["error"]
        assert data["next_action"] == @stop
        assert_sends(sends, [primary.name])
        assert_lookup(lookups, primary.name)

        Fleet.script(primary, @send, [], {:error, -32_000, "internal server error"})
        Fleet.script(primary, @lookup, [], {:error, -32_000, "lookup unavailable"})
        {body, sends, lookups} = submit(tenant, fleets, transport)
        assert body["error"]["message"] == "internal server error"
        assert_retry(body)
        assert_sends(sends, [primary.name])
        assert_lookup(lookups, primary.name)
      end)
    end
  end

  defp confirm_possible_broadcast(message) do
    for transport <- [:http, :ws],
        first <- [{:error, -32_000, "internal server error"}, {:disconnect, 1011}] do
      journey(2, fn tenant, [primary, backup] = fleets ->
        Fleet.script(primary, @send, [], first)
        Fleet.script(primary, @lookup, [], {:answer, %{hash: hash(), blockHash: nil}})
        Fleet.script(backup, @send, [], {:error, -32_000, message})
        {body, sends, lookups} = submit(tenant, fleets, transport)
        assert body["result"] == hash()
        refute body["error"]
        assert_sends(sends, [primary.name, backup.name])
        assert_lookups(lookups, [primary.name, backup.name])
      end)
    end
  end

  defp spend_budgets!(tenant, fleets, spent) do
    budget = %{"request_budget" => %{"requests_per_second" => 0.0833, "burst" => 1}}
    Tenant.replace!(tenant, fleets, providers: Map.new(spent, &{&1.name, budget}))

    for fleet <- spent do
      Fleet.script(fleet, "eth_getBalance", [], {:answer, "0x42"})
      pinned = %{rpc_url: tenant.rpc_url <> "?provider=" <> fleet.name}
      assert Rpc.call(pinned, "eth_getBalance", [@address, "latest"]).body["result"] == "0x42"
    end
  end

  defp journey(count, scenario) do
    fleets = for n <- 1..count, do: Fleet.start!(self(), "transaction-#{n}")

    try do
      tenant = Tenant.open!(fleets)
      owners = Tenant.serving_owners()

      try do
        for fleet <- fleets, do: Fleet.script(fleet, @lookup, [], {:answer, nil})
        scenario.(tenant, fleets)
        assert %{body: %{"result" => "0x7a69"}} = Rpc.call(tenant, "eth_chainId")
        uri = %{URI.parse(tenant.rpc_url) | path: "/api/ready", query: nil}

        assert {:ok, %{status: 200}} =
                 Finch.build(:get, URI.to_string(uri)) |> Finch.request(Lasso.Finch)

        for {name, pid} <- owners,
            do: assert(is_pid(pid) and Process.whereis(name) == pid and Process.alive?(pid))
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp submit(tenant, fleets, transport \\ :http, receive_ms \\ 5_000) do
    cursors = Enum.map(fleets, &length(Fleet.drain(&1)))
    id = "signed-transaction-#{Lasso.Test.Harness.Unique.integer()}"

    {body, sends} =
      Settle.closed(
        fn ->
          body =
            case transport do
              :http ->
                response = Rpc.call(tenant, @send, [@raw], id: id)
                assert response.status == 200
                response.body

              :ws ->
                wire =
                  Rpc.wire!(
                    String.replace(tenant.rpc_url, "http://", "ws://")
                    |> String.replace("/rpc/", "/ws/rpc/")
                  )

                try do
                  Rpc.send!(wire, @send, [@raw], id)
                  assert_receive {:rpc_frame, reference, {:text, bytes}}, receive_ms
                  assert reference == wire.reference
                  Jason.decode!(bytes)
                after
                  Rpc.close!(wire)
                end
            end

          assert body["id"] == id
          body
        end,
        fleets,
        %{method: @send, params: [@raw]}
      )

    lookups =
      Enum.zip(fleets, cursors)
      |> Enum.flat_map(fn {fleet, cursor} -> Fleet.drain(fleet) |> Enum.drop(cursor) end)
      |> Enum.filter(&(&1.request["method"] == @lookup))

    {body, sends, lookups}
  end

  defp assert_sends(sends, names) do
    assert Enum.map(sends, & &1.fleet) == names
    assert length(Enum.uniq_by(sends, & &1.fleet)) == length(sends)
    assert Enum.all?(sends, &(&1.request["params"] == [@raw]))
  end

  defp assert_lookup(lookups, name) do
    assert [%{fleet: ^name, request: %{"params" => [expected]}}] = lookups
    assert expected == hash()
  end

  defp assert_lookups(lookups, names) do
    assert Enum.map(lookups, & &1.fleet) == names
    assert Enum.all?(lookups, &(&1.request["params"] == [hash()]))
  end

  defp assert_indeterminate(body) do
    refute body["result"]
    assert %{"code" => -32_000, "data" => data} = body["error"]
    assert body["error"]["message"] == "Upstream dispatch outcome is indeterminate"
    assert data["upstream_message"] == "nonce too low"
  end

  defp assert_retry(body) do
    assert body["error"]["data"]["retryable"] == true
    assert body["error"]["data"]["next_action"] == @retry
  end

  defp hash do
    "0x" <> raw = @raw

    "0x" <>
      Base.encode16(ExKeccak.hash_256(Base.decode16!(raw, case: :mixed)), case: :lower)
  end
end
