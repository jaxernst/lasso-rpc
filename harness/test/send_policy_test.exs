defmodule Lasso.Test.Harness.SendPolicyTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-routing-1"]
  @send "eth_sendRawTransaction"
  @lookup "eth_getTransactionByHash"
  @retry_request "It is safe to retry the same request."
  @raw "0x02f86c0180843b9aca0082520894111111111111111111111111111111111180c0"
  @balance ["0x0000000000000000000000000000000000000001", "latest"]

  setup do
    previous = Application.get_env(:lasso, :method_timeouts, %{})
    Application.put_env(:lasso, :method_timeouts, Map.put(previous, @send, 1_000))
    on_exit(fn -> Application.put_env(:lasso, :method_timeouts, previous) end)
    :ok
  end

  test "a learned final route recovers after an earlier selection is rejected before dispatch" do
    primary = Fleet.start!(self(), "parameter-limited")
    backup = Fleet.start!(self(), "refused-recovery")
    fleets = [primary, backup]

    tenant =
      Tenant.open!(fleets, providers: %{primary.name => %{"limits" => %{"logs_span" => 1}}})

    method = "eth_getLogs"
    params = [%{"fromBlock" => "0x1", "toBlock" => "0x5"}]

    try do
      Fleet.script(backup, method, [], {:error, -32601, "method not found"})
      pinned = %{rpc_url: tenant.rpc_url <> "?provider=" <> backup.name}

      for _ <- 1..4 do
        assert Rpc.call(pinned, method, [%{"fromBlock" => "latest", "toBlock" => "latest"}]).body[
                 "error"
               ]["code"] == -32601

        assert :ok = Lasso.Diagnostics.drain_projections()
      end

      Settle.await("backup refusal learned", fn ->
        if Enum.any?(Tenant.knowledge!(tenant, backup), &(&1["kind"] == "method_refusal")),
          do: {:ok, :learned},
          else: :pending
      end)

      Fleet.script(backup, method, [], {:answer, []})

      {response, sends} =
        Settle.closed(fn -> Rpc.call(tenant, method, params) end, fleets, %{
          method: method,
          params: params
        })

      assert response.body["result"] == []
      assert [%{fleet: name}] = sends
      assert name == backup.name
    after
      Tenant.close!(tenant)
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  test "a sole refused upstream recovers automatically after it is fixed" do
    provider = Fleet.start!(self(), "sole-method-recovery")
    tenant = Tenant.open!([provider])
    method = "vendor_recovered_method"

    try do
      Fleet.script(provider, method, [], {:error, -32601, "method not found"})
      assert Rpc.call(tenant, method, []).body["error"]["code"] == -32601

      Settle.await("sole method refusal learned", fn ->
        if Enum.any?(Tenant.knowledge!(tenant, provider), &(&1["kind"] == "method_refusal")),
          do: {:ok, :learned},
          else: :pending
      end)

      Fleet.script(provider, method, [], {:answer, "recovered"})
      before = cursors([provider])
      assert Rpc.call(tenant, method, []).body["result"] == "recovered"
      assert names(ledger([provider], before, method)) == [provider.name]
    after
      Tenant.close!(tenant)
      Fleet.stop(provider)
    end
  end

  test "all signed envelope types are found in nested params without accepting wrong arities" do
    journey(fn tenant, [public, provider] = fleets ->
      Tenant.replace!(tenant, fleets, routed(provider))

      for {method, params, expected} <- [
            {"vendor_legacy",
             ["0xdf800182520894111111111111111111111111111111111111111180801b0101"],
             provider.name},
            {"vendor_type_1",
             ["0x01e10180018252089411111111111111111111111111111111111111118080c0800101"],
             provider.name},
            {"vendor_type_2",
             ["0x02e2018001028252089411111111111111111111111111111111111111118080c0800101"],
             provider.name},
            {"vendor_type_3",
             [
               "0x03f845018001028252089411111111111111111111111111111111111111118080c001e1a00122222222222222222222222222222222222222222222222222222222222222800101"
             ], provider.name},
            {"vendor_type_4",
             [
               "0x04f83e018001028252089411111111111111111111111111111111111111118080c0dbda0194111111111111111111111111111111111111111180800101800101"
             ], provider.name},
            {"vendor_type_5",
             [
               "0x03f84af845018001028252089411111111111111111111111111111111111111118080c001e1a00122222222222222222222222222222222222222222222222222222222222222800101c0c0c0"
             ], provider.name},
            {"vendor_type_6",
             [
               "0x03f84bf845018001028252089411111111111111111111111111111111111111118080c001e1a0012222222222222222222222222222222222222222222222222222222222222280010101c0c0c0"
             ], provider.name},
            {"vendor_deep_send",
             [
               %{
                 "body" => [
                   %{
                     "tx" =>
                       "0x02e2018001028252089411111111111111111111111111111111111111118080c0800101"
                   }
                 ]
               }
             ], provider.name},
            {"vendor_empty_typed", ["0x02c0"], public.name},
            {"vendor_wrong_arity_1",
             ["0x01e00180018252089411111111111111111111111111111111111111118080c08001"],
             public.name},
            {"vendor_wrong_arity_2",
             ["0x02e1018001028252089411111111111111111111111111111111111111118080c08001"],
             public.name},
            {"vendor_wrong_arity_3",
             [
               "0x03f844018001028252089411111111111111111111111111111111111111118080c001e1a001222222222222222222222222222222222222222222222222222222222222228001"
             ], public.name},
            {"vendor_wrong_arity_4",
             [
               "0x04f83d018001028252089411111111111111111111111111111111111111118080c0dbda01941111111111111111111111111111111111111111808001018001"
             ], public.name},
            {"vendor_wrong_legacy",
             ["0xde800182520894111111111111111111111111111111111111111180801b01"], public.name},
            {"vendor_wrong_blob_wrapper",
             [
               "0x03f849f844018001028252089411111111111111111111111111111111111111118080c001e1a001222222222222222222222222222222222222222222222222222222222222228001c0c0c0"
             ], public.name},
            {"vendor_deep_rlp",
             [
               "0x02eb018001028252089411111111111111111111111111111111111111118080c9c8c7c6c5c4c3c2c1c0800101"
             ], public.name}
          ] do
        Fleet.script(public, method, [], {:answer, "read"})
        Fleet.script(provider, method, [], {:answer, "send"})
        before = cursors(fleets)
        response = Rpc.call(%{rpc_url: tenant.rpc_url <> "?include_meta=body"}, method, params)
        assert response.body["result"] in ["read", "send"]
        assert names(ledger(fleets, before, method)) == [expected]

        assert response.body["lasso_meta"]["classified_by"] ==
                 if(expected == provider.name, do: "signed_bytes", else: "default")
      end
    end)
  end

  test "signed envelope methods stay in the transaction set and ambiguous responses end indeterminate" do
    journey(fn tenant, [public, provider] = fleets ->
      Tenant.replace!(tenant, fleets, routed(provider, true))
      params = ["0x02e2018001028252089411111111111111111111111111111111111111118080c0800101"]

      for {failure, index} <-
            Enum.with_index([
              {:error, -32000, "ambiguous application failure"},
              {:error, -32000, String.duplicate("ambiguous λ ", 10_000)},
              {:status, 200, [], "invalid json"},
              {:disconnect, 1011}
            ]) do
        method = "vendor_submission_#{index}"
        Fleet.script(public, method, [], {:answer, "unexpected"})
        Fleet.script(provider, method, [], failure)
        before = cursors(fleets)
        response = Rpc.call(tenant, method, params)
        assert response.body["error"]["code"] == -32000
        assert response.body["error"]["message"] == "Upstream dispatch outcome is indeterminate"

        if match?({:error, -32000, _}, failure) do
          {:error, -32000, message} = failure
          diagnostic = response.body["error"]["data"]["upstream_message"]
          assert byte_size(diagnostic) in 1..1_000
          assert String.starts_with?(message, diagnostic)
          assert String.valid?(diagnostic)
          if byte_size(message) <= 1_000, do: assert(diagnostic == message)
        end

        assert names(ledger(fleets, before, method)) == [provider.name]
        assert Rpc.call(tenant, "eth_getBalance", @balance).body["result"] == "0x10"
      end
    end)
  end

  test "signed envelope refusals retain the single dispatch limit under a send route" do
    journey(fn tenant, [public, provider] = fleets ->
      Tenant.replace!(tenant, fleets, routed(provider, true))

      for {failure, code, method} <- [
            {{:error, -32601, "method not found"}, -32601, "vendor_refusal"},
            {{:status, 429, [], "Too Many Requests"}, -32005, "vendor_quota"}
          ] do
        Fleet.script(public, method, [], {:answer, "unexpected"})
        Fleet.script(provider, method, [], failure)
        before = cursors(fleets)

        response =
          Rpc.call(tenant, method, [
            "0x02e2018001028252089411111111111111111111111111111111111111118080c0800101"
          ])

        assert response.body["error"]["code"] == code
        assert names(ledger(fleets, before, method)) == [provider.name]
      end
    end)
  end

  test "plain-text native-send throttling preserves shared read routes" do
    journey(fn tenant, [_public, provider] = fleets ->
      Tenant.replace!(tenant, fleets, routed(provider))

      reader =
        Tenant.open!(fleets, providers: Map.new(fleets, &{&1.name, %{"heads" => "passive"}}))

      method = "eth_sendPrivateRawTransaction"
      Fleet.script(provider, method, [], {:status, 429, [], "Too Many Requests"})

      try do
        for _ <- 1..6 do
          before = cursors(fleets)
          response = Rpc.call(tenant, method, [@raw])
          assert response.body["error"]["code"] == -32005

          assert response.body["error"]["data"]["route"] == metadata(provider, false)

          assert names(ledger(fleets, before, method)) == [provider.name]
          assert ledger(fleets, before, @lookup) == []

          assert Rpc.call(pinned(reader, provider), "eth_getBalance", @balance).body["result"] ==
                   "0x10"
        end
      after
        Tenant.close!(reader)
      end
    end)
  end

  test "native-send errors under a prefer route carry the route without hash confirmation" do
    journey(fn tenant, [public, provider] = fleets ->
      Tenant.replace!(tenant, fleets, routed(provider, true))
      method = "eth_sendBundle"
      params = [%{"txs" => [@raw], "blockNumber" => "0x1"}]
      Fleet.script(provider, method, [], {:error, -32005, "transaction provider quota"})
      Fleet.script(public, method, [], {:error, -32602, "fallback native rejection"})
      before = cursors(fleets)
      response = Rpc.call(tenant, method, params)
      assert response.body["error"]["code"] == -32602
      assert response.body["error"]["message"] == "fallback native rejection"
      assert response.body["error"]["data"]["route"] == metadata(provider, true)

      assert Enum.sort(names(ledger(fleets, before, method))) ==
               Enum.sort([provider.name, public.name])

      assert ledger(fleets, before, @lookup) == []
    end)
  end

  test "relay-native sends stay with transaction providers and preserve upstream results" do
    journey(fn tenant, [public, provider] = fleets ->
      Tenant.replace!(tenant, fleets, routed(provider))

      for {method, params} <- relay_native() do
        result = %{"accepted" => method}
        Fleet.script(provider, method, [], {:answer, result})
        before = cursors(fleets)
        response = Rpc.call(%{rpc_url: tenant.rpc_url <> "?include_meta=body"}, method, params)
        assert response.body["result"] == result

        assert response.body["lasso_meta"]["route"] == metadata(provider, false)

        assert names(ledger(fleets, before, method)) == [provider.name]
        assert ledger(fleets, before, @lookup) == []

        Fleet.script(provider, method, [], {:error, -32602, "native rejection"})
        before = cursors(fleets)
        response = Rpc.call(tenant, method, params)
        assert response.body["error"]["code"] == -32602
        assert response.body["error"]["message"] == "native rejection"

        assert response.body["error"]["data"]["route"] == metadata(provider, false)

        assert names(ledger(fleets, before, method)) == [provider.name]
        assert ledger(fleets, before, @lookup) == []
      end

      before = cursors(fleets)
      assert Rpc.call(tenant, "eth_getBalance", @balance).body["result"] == "0x10"
      assert names(ledger(fleets, before, "eth_getBalance")) == [public.name]
    end)
  end

  test "a private send from a WebSocket caller stays on the relay" do
    journey(fn tenant, [public, relay] = fleets ->
      Tenant.replace!(tenant, fleets, routed(relay))
      wire = Rpc.wire!(ws_url(tenant))

      try do
        for {method, params} <- relay_native() do
          result = %{"accepted" => method}
          Fleet.script(relay, method, [], {:answer, result})
          before = cursors(fleets)
          assert ws_call(wire, method, params)["result"] == result
          assert names(ledger(fleets, before, method)) == [relay.name]

          Fleet.script(relay, method, [], {:error, -32602, "native rejection"})
          before = cursors(fleets)
          error = ws_call(wire, method, params)["error"]
          assert error["code"] == -32602
          assert error["message"] == "native rejection"
          assert error["data"]["route"] == metadata(relay, false)
          assert names(ledger(fleets, before, method)) == [relay.name]
          assert ledger(fleets, before, @lookup) == []
        end

        before = cursors(fleets)
        assert ws_call(wire, "eth_getBalance", @balance)["result"] == "0x10"
        assert names(ledger(fleets, before, "eth_getBalance")) == [public.name]
      after
        Rpc.close!(wire)
      end
    end)
  end

  test "public pre-dispatch capacity rejection preserves the relay's complete error" do
    journey(fn tenant, [public, relay] = fleets ->
      overrides = Map.new(fleets, &{&1.name, %{"ws_url" => &1.ws_url}})

      Tenant.replace!(tenant, fleets, routed(relay, true, overrides))

      tokens = Enum.map(1..192, fn _ -> make_ref() end)
      Fleet.script(public, "vendor_hold", Enum.map(tokens, &{:hold, &1}))

      wires = Enum.map(1..12, fn _ -> Rpc.wire!(ws_url(tenant)) end)

      for {token, id} <- Enum.with_index(tokens, 1) do
        Rpc.send!(Enum.at(wires, rem(id, length(wires))), "vendor_hold", [], id)
        public_pid = public.pid
        assert_receive {:fleet, ^public_pid, %{action: {:hold, ^token}}}
      end

      try do
        Settle.await("public upstream capacity occupied", fn ->
          if length(ledger([public], [0], "vendor_hold")) == length(tokens),
            do: {:ok, :occupied},
            else: :pending
        end)

        Fleet.script(
          relay,
          @send,
          [],
          {:error, -32005, "relay quota", %{retry_after_ms: 1234, provider_detail: "retain-me"}}
        )

        before = cursors(fleets)

        response =
          Rpc.call(%{rpc_url: tenant.rpc_url <> "?transport=http&include_meta=body"}, @send, [
            @raw
          ])

        assert response.body["error"]["code"] == -32005
        assert response.body["error"]["message"] == "relay quota"
        assert response.body["error"]["data"]["retry_after_ms"] == 1234
        assert response.body["error"]["data"]["provider_detail"] == "retain-me"
        assert response.body["error"]["data"]["route"] == metadata(relay, true)
        assert names(ledger(fleets, before, @send)) == [relay.name]
      after
        for token <- tokens, do: Fleet.release(public, token, {:answer, "released"})

        # Every held request answers before its socket closes, so none is abandoned.
        for _ <- tokens, do: assert_receive({:rpc_frame, _, {:text, _}}, 5_000)

        Enum.each(wires, &Rpc.close!/1)
      end
    end)
  end

  test "a dispatched invalid-params rejection still confirms a known transaction" do
    journey(fn tenant, [_public, relay] = fleets ->
      Tenant.replace!(tenant, fleets, routed(relay))
      Fleet.script(relay, @send, [], {:error, -32602, "invalid transaction"})
      Fleet.script(relay, @lookup, [], {:answer, %{"hash" => hash()}})
      before = cursors(fleets)
      assert submit(tenant, fleets).body["result"] == hash()
      assert names(ledger(fleets, before, @send)) == [relay.name]
      assert names(ledger(fleets, before, @lookup)) == [relay.name]
    end)
  end

  test "a fallback rejection confirms the hash on the transaction provider that may have broadcast it" do
    journey(fn tenant, [public, relay] = fleets ->
      Tenant.replace!(tenant, fleets, routed(relay, true))
      Fleet.script(relay, @send, [], {:error, -32000, "internal server error"})
      Fleet.script(public, @send, [], {:error, -32000, "nonce too low"})
      Fleet.script(relay, @lookup, [], {:answer, %{"hash" => hash()}})
      before = cursors(fleets)
      response = submit(tenant, fleets)
      refute response.body["error"]
      assert response.body["result"] == hash()
      assert response.body["lasso_meta"]["route"] == metadata(relay, true)
      assert names(ledger(fleets, before, @send)) == [public.name, relay.name]
      assert names(ledger(fleets, before, @lookup)) == [public.name, relay.name]
    end)
  end

  test "an unrouted chain preserves zero-dispatch confirmation behavior" do
    journey(fn tenant, [public, relay] = fleets ->
      overrides = %{relay.name => %{"ws_url" => relay.ws_url, "heads" => "passive"}}
      Tenant.replace!(tenant, fleets, providers: overrides)
      Fleet.script(relay, @lookup, [], {:answer, %{"hash" => hash()}})
      lookup = %{rpc_url: tenant.rpc_url <> "?provider=" <> relay.name <> "&transport=ws"}
      Tenant.connected!(tenant, relay)

      Settle.await("unset WebSocket lookup ready", fn ->
        if Rpc.call(lookup, @lookup, [hash()]).body["result"] == %{"hash" => hash()},
          do: {:ok, :ready},
          else: :pending
      end)

      before = cursors(fleets)
      pinned_send = %{rpc_url: tenant.rpc_url <> "?provider=" <> public.name <> "&transport=ws"}
      response = Rpc.call(pinned_send, @send, [@raw])
      assert response.body["result"] == hash()
      assert names(ledger(fleets, before, @lookup)) == [relay.name]
      assert ledger(fleets, before, @send) == []
    end)
  end

  test "a send route bounds dispatch, pins, reads, recovery and pool fallback" do
    journey(fn tenant, [public, relay] = fleets ->
      # The relay answers each head round after the public provider, so its head is the
      # newest observation in every run.
      Fleet.pace(relay, 20)

      # An unset chain retains priority routing to the public provider.
      assert submit(tenant, fleets).body["result"] == hash()
      assert sends(public) != []
      assert sends(relay) == []

      Fleet.script(public, "eth_blockNumber", [], {:answer, "0x1000"})
      Fleet.script(relay, "eth_blockNumber", [], {:answer, "0x1"})
      assert Rpc.call(pinned(tenant, public), "eth_blockNumber").body["result"] == "0x1000"
      assert Rpc.call(pinned(tenant, relay), "eth_blockNumber").body["result"] == "0x1"

      Tenant.replace!(tenant, fleets, routed(relay))

      # Relay head evidence trails the read provider but still admits a send.
      before = cursors(fleets)
      accepted = submit(tenant, fleets)
      assert accepted.body["result"] == hash()
      assert accepted.body["lasso_meta"]["selected_provider"]["id"] == relay.name
      assert accepted.body["lasso_meta"]["route"] == metadata(relay, false)
      assert ledger(fleets, before, @send) |> names() == [relay.name]

      before = cursors(fleets)
      assert Rpc.call(tenant, "eth_getBalance", @balance).body["result"] == "0x10"
      assert ledger(fleets, before, "eth_getBalance") |> names() == [public.name]

      Fleet.script(relay, @lookup, [], {:answer, %{"hash" => hash()}})

      for {fleet, method, params, reason} <- [
            {public, @send, [@raw], "pin_outside_route"},
            {relay, "eth_getBalance", @balance, "provider_reserved"}
          ] do
        before = cursors(fleets)
        response = Rpc.call(pinned(tenant, fleet), method, params)
        assert response.body["error"]["code"] == -32_602
        assert response.body["error"]["data"]["reason"] == reason
        assert ledger(fleets, before, method) == []
        assert ledger(fleets, before, @lookup) == []
      end

      Fleet.script(relay, @lookup, [], {:answer, nil})

      # Titan's mined-byte response remains null; it never triggers public dispatch.
      Fleet.script(relay, "eth_getBalance", [], {:error, -32_601, "method not found"})
      Fleet.script(relay, "eth_blockNumber", [], {:error, -32_601, "method not found"})
      Fleet.script(relay, @send, [], {:answer, nil})
      Fleet.script(relay, @lookup, [], {:error, -32_601, "method not found"})
      before = cursors(fleets)
      response = submit(tenant, fleets)
      assert response.body["result"] == nil
      assert response.body["lasso_meta"]["route"] == metadata(relay, false)
      assert ledger(fleets, before, @send) |> names() == [relay.name]
      refute public.name in names(ledger(fleets, before, @lookup))

      Fleet.script(relay, @send, [], unavailable())
      before = cursors(fleets)
      response = submit(tenant, fleets)
      assert response.body["error"]["data"]["route"] == metadata(relay, false)
      assert ledger(fleets, before, @send) |> names() == [relay.name]
      refute public.name in names(ledger(fleets, before, @lookup))

      Fleet.script(relay, @lookup, [], {:answer, %{"hash" => hash()}})
      before = cursors(fleets)
      confirmed = submit(tenant, fleets)
      assert confirmed.body["result"] == hash()
      assert ledger(fleets, before, @lookup) |> names() == [relay.name]
      assert ledger(fleets, before, @send) |> names() == [relay.name]
      Fleet.script(relay, @lookup, [], {:answer, nil})

      Tenant.replace!(tenant, fleets, routed(relay, true))
      token = make_ref()
      Fleet.script(relay, @send, [{:hold, token}], unavailable())
      before = cursors(fleets)
      task = Task.async(fn -> submit(tenant, fleets) end)
      relay_pid = relay.pid

      assert_receive {:fleet, ^relay_pid,
                      %{request: %{"method" => @send}, action: {:hold, ^token}}}

      assert ledger([public], [hd(before)], @send) == []
      assert :ok = Fleet.release(relay, token, unavailable())
      response = Task.await(task, 5_000)
      assert response.body["result"] == hash(), inspect(response.body)
      assert response.body["lasso_meta"]["route"] == metadata(relay, true)

      assert Enum.sort(names(ledger(fleets, before, @send))) ==
               Enum.sort([public.name, relay.name])

      Tenant.replace!(tenant, fleets, routed(relay))

      Fleet.script(relay, @lookup, [], unavailable())

      closed =
        Enum.reduce_while(1..12, nil, fn _, _ ->
          before = cursors(fleets)
          response = submit(tenant, fleets)

          if get_in(response.body, ["error", "data", "reason"]) ==
               "transaction_providers_unavailable",
             do: {:halt, {response, before}},
             else: {:cont, nil}
        end)

      assert {closed_response, closed_cursor} = closed
      assert closed_response.body["error"]["code"] == -32_000
      assert closed_response.body["error"]["data"]["retry_after_ms"] > 0

      assert closed_response.body["error"]["data"]["error_type"] ==
               "transaction_provider_unavailable"

      assert ledger(fleets, closed_cursor, @send) == []
      refute public.name in names(ledger(fleets, closed_cursor, @lookup))

      before = cursors(fleets)
      native = Rpc.call(tenant, "eth_sendPrivateRawTransaction", [@raw])
      assert native.body["error"]["data"]["reason"] == "transaction_providers_unavailable"
      assert native.body["error"]["data"]["error_type"] == "transaction_provider_unavailable"
      assert native.body["error"]["data"]["next_action"] == @retry_request
      assert ledger(fleets, before, "eth_sendPrivateRawTransaction") == []
      assert ledger(fleets, before, @lookup) == []

      for routes <- [
            %{"sends" => %{"only" => []}},
            %{"sends" => %{"only" => ["missing"]}},
            %{"sends" => %{"only" => [relay.name, relay.name]}},
            %{"sends" => %{"only" => [relay.name], "prefer" => [public.name]}},
            %{"sends" => %{"first" => [relay.name]}}
          ] do
        Tenant.reject_replace!(tenant, fleets,
          providers: %{relay.name => %{"role" => "reserved"}},
          chain: %{"routes" => routes}
        )
      end
    end)
  end

  test "a held relay send times out without public sends or hash disclosure" do
    journey(fn tenant, [public, relay] = fleets ->
      Tenant.replace!(tenant, fleets, routed(relay))
      token = make_ref()
      Fleet.script(relay, @send, [], {:hold, token})
      before = cursors(fleets)
      task = Task.async(fn -> submit(tenant, fleets) end)
      relay_pid = relay.pid

      assert_receive {:fleet, ^relay_pid,
                      %{request: %{"method" => @send}, action: {:hold, ^token}}}

      response = Task.await(task, 5_000)
      assert response.body["error"]["data"]["route"] == metadata(relay, false)
      assert ledger(fleets, before, @send) |> names() == [relay.name]
      refute public.name in names(ledger(fleets, before, @lookup))
      Fleet.release(relay, token, {:answer, hash()})
    end)
  end

  test "an unresponsive relay leaves deadline for public fallback" do
    journey(fn tenant, [public, relay] = fleets ->
      Tenant.replace!(tenant, fleets, routed(relay, true))
      token = make_ref()
      Fleet.script(relay, @send, [], {:hold, token})
      before = cursors(fleets)
      response = submit(tenant, fleets)
      assert response.body["result"] == hash()

      assert names(ledger(fleets, before, @send)) |> Enum.sort() ==
               Enum.sort([public.name, relay.name])

      Fleet.release(relay, token, {:answer, hash()})
    end)
  end

  test "an exhausted fallback budget preserves the complete relay rejection" do
    journey(fn tenant, [public, relay] = fleets ->
      budget = %{"request_budget" => %{"requests_per_second" => 0.0833, "burst" => 1}}
      Tenant.replace!(tenant, fleets, routed(relay, true, %{public.name => budget}))

      Fleet.script(public, "eth_getBalance", [], {:answer, "0x42"})
      assert Rpc.call(pinned(tenant, public), "eth_getBalance", @balance).body["result"] == "0x42"
      Fleet.script(relay, @send, [], {:error, -32005, "relay quota", %{retry_after_ms: 1234}})
      before = cursors(fleets)

      response = Rpc.call(tenant, @send, [@raw], id: "relay-after-fallback-budget")

      assert response.body["error"] == %{
               "code" => -32005,
               "message" => "relay quota",
               "data" => %{
                 "code" => "provider_error",
                 "error_type" => "transaction_rejection",
                 "next_action" => "It is safe to resend the same signed transaction.",
                 "request_id" => "relay-after-fallback-budget",
                 "retryable" => true,
                 "retry_after_ms" => 1234,
                 "route" => metadata(relay, true)
               }
             }

      assert names(ledger(fleets, before, @send)) == [relay.name]

      Tenant.replace!(tenant, fleets, routed(relay, true))
      Fleet.script(public, "eth_getBalance", [], {:answer, "0x10"})
    end)
  end

  test "an only route whose provider budget is spent reports no transaction provider available" do
    journey(fn tenant, [_public, relay] = fleets ->
      budget = %{"request_budget" => %{"requests_per_second" => 0.0833, "burst" => 1}}
      Tenant.replace!(tenant, fleets, routed(relay, false, %{relay.name => budget}))
      assert submit(tenant, fleets).body["result"] == hash()
      before = cursors(fleets)

      response = submit(tenant, fleets)
      assert %{"code" => -32_000, "message" => message, "data" => data} = response.body["error"]
      assert message =~ "No transaction provider available"
      assert data["reason"] == "transaction_providers_unavailable"
      assert data["error_type"] == "transaction_provider_unavailable"
      assert data["retryable"] == true
      assert data["upstream_attempts"] == 0
      assert data["retry_after_ms"] > 0
      assert data["next_action"] == "It is safe to resend the same signed transaction."
      assert data["route"] == metadata(relay, false)
      assert ledger(fleets, before, @send) == []
    end)
  end

  test "private and bundle sends whose route's budget is spent report no transaction provider available" do
    journey(fn tenant, [_public, relay] = fleets ->
      budget = %{"request_budget" => %{"requests_per_second" => 0.0833, "burst" => 1}}
      Tenant.replace!(tenant, fleets, routed(relay, false, %{relay.name => budget}))
      assert submit(tenant, fleets).body["result"] == hash()
      wire = Rpc.wire!(ws_url(tenant))

      try do
        for {method, params} <- relay_native() do
          before = cursors(fleets)

          for error <- [
                Rpc.call(tenant, method, params).body["error"],
                ws_call(wire, method, params)["error"]
              ] do
            assert %{"code" => -32_000, "message" => message, "data" => data} = error
            assert message =~ "No transaction provider available"
            assert data["reason"] == "transaction_providers_unavailable"
            assert data["error_type"] == "transaction_provider_unavailable"
            assert data["retryable"] == true
            assert data["upstream_attempts"] == 0
            assert data["retry_after_ms"] > 0
            assert data["next_action"] == @retry_request
            assert data["route"] == metadata(relay, false)
          end

          assert ledger(fleets, before, method) == []
        end
      after
        Rpc.close!(wire)
      end
    end)
  end

  test "without a sends route, a bundle refused for a spent budget keeps the budget error" do
    journey(fn tenant, [_public, provider] = fleets ->
      budget = %{"request_budget" => %{"requests_per_second" => 0.0833, "burst" => 1}}
      Tenant.replace!(tenant, fleets, providers: %{provider.name => budget})
      {method, params} = List.keyfind!(relay_native(), "eth_sendBundle", 0)
      Fleet.script(provider, method, [], {:answer, %{"accepted" => method}})
      assert Rpc.call(pinned(tenant, provider), method, params).body["result"]

      before = cursors(fleets)
      error = Rpc.call(pinned(tenant, provider), method, params).body["error"]
      assert %{"code" => -32_005, "data" => data} = error
      assert data["reason"] == "upstream_request_budget_exhausted"
      assert data["retry_after_ms"] > 0
      assert ledger(fleets, before, method) == []
    end)
  end

  test "empty public selection preserves the relay rejection and read readiness" do
    journey(fn tenant, [public, relay] = fleets ->
      Tenant.replace!(tenant, fleets, routed(relay, true))
      instance = Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31337, public.name)
      breaker = {instance, :http}
      Lasso.Core.Support.CircuitBreaker.open(breaker)

      Settle.await("public circuit open", fn ->
        if Lasso.Core.Support.CircuitBreaker.get_state(breaker).state == :open,
          do: {:ok, :open},
          else: :pending
      end)

      try do
        Fleet.script(relay, @send, [], {:error, -32005, "relay quota", %{retry_after_ms: 1234}})
        response = submit(tenant, fleets)

        assert response.body["error"]["code"] == -32005
        assert response.body["error"]["message"] == "relay quota"
        assert response.body["error"]["data"]["retry_after_ms"] == 1234
        assert response.body["error"]["data"]["route"] == metadata(relay, true)

        assert %{status: "not_ready", eligible_upstreams: 0} =
                 Lasso.Providers.Readiness.check_chain(tenant.profile, 31337)
      after
        Lasso.Core.Support.CircuitBreaker.close(breaker)
      end
    end)
  end

  test "a retained subscription leaves a provider once it is reserved" do
    fleets = Enum.map(["ws-relay", "ws-read"], &Fleet.start!(self(), &1))
    [relay, read] = fleets

    for fleet <- fleets do
      Fleet.script(fleet, "eth_getBlockByNumber", [], {:answer, head(1000)})
      Fleet.script(fleet, "eth_blockNumber", [], {:answer, "0x3e8"})
    end

    overrides =
      Map.new(fleets, &{&1.name, %{"ws_url" => &1.ws_url, "subscribe_new_heads" => true}})

    tenant = Tenant.open!(fleets, providers: overrides)

    uri = %{
      URI.parse(tenant.rpc_url)
      | scheme: "ws",
        path: "/ws/rpc/profile/#{tenant.profile}/priority/31337"
    }

    wire = Rpc.wire!(URI.to_string(uri))
    backup_uri = %{uri | path: "/ws/rpc/profile/#{tenant.profile}/provider/#{read.name}/31337"}
    backup = Rpc.wire!(URI.to_string(backup_uri))

    try do
      Rpc.await_upstream_websocket(tenant, relay)
      Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)
      ref = wire.reference
      assert_receive {:rpc_frame, ^ref, {:text, bytes}}, 5_000
      subscription = Jason.decode!(bytes)["result"]

      original =
        Settle.await("original relay subscription", fn ->
          case Enum.find(Fleet.drain(relay), &(&1.request["method"] == "eth_subscribe")) do
            nil -> :pending
            report -> {:ok, report}
          end
        end)

      Fleet.notify(original, head(1000))
      assert_head(wire, subscription, 1000)
      completed = Settle.listen([:lasso, :subs, :failover, :completed])
      instance = Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31337, read.name)
      breaker = Lasso.Core.Support.CircuitBreaker.owner({instance, :ws})
      Lasso.Core.Support.CircuitBreaker.open(breaker)

      Settle.await("read circuit open", fn ->
        if Lasso.Core.Support.CircuitBreaker.get_state(breaker).state == :open,
          do: {:ok, :open},
          else: :pending
      end)

      Tenant.replace!(tenant, fleets, routed(relay, false, overrides))

      Settle.await("membership reconciliation pending", fn ->
        pool = Lasso.Core.Streaming.UpstreamSubscriptionPool.via(tenant.profile, 31337)
        if Map.get(:sys.get_state(pool), :membership_timer), do: {:ok, :pending}, else: :pending
      end)

      Lasso.Core.Support.CircuitBreaker.close(breaker)

      replacement =
        Settle.await("replacement read subscription", fn ->
          case Enum.find(Fleet.drain(read), &(&1.request["method"] == "eth_subscribe")) do
            nil -> :pending
            report -> {:ok, report}
          end
        end)

      Settle.event(completed, &(&1.chain_id == 31337 and &1.key == "{:newHeads}"))
      Fleet.notify(replacement, head(1001))
      assert_head(wire, subscription, 1001)
      Rpc.send!(wire, "eth_chainId", [], 2)
      assert_receive {:rpc_frame, ^ref, {:text, bytes}}, 5_000
      assert %{"id" => 2, "result" => chain_id} = Jason.decode!(bytes)
      assert String.downcase(chain_id) == "0x7a69"
    after
      if Process.alive?(wire.pid), do: Rpc.close!(wire)
      if Process.alive?(backup.pid), do: Rpc.close!(backup)
      Tenant.close!(tenant)
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp head(height) do
    hex = fn n -> "0x" <> String.pad_leading(Integer.to_string(n, 16), 64, "0") end

    %{
      "number" => "0x" <> Integer.to_string(height, 16),
      "hash" => hex.(height),
      "parentHash" => hex.(height - 1),
      "timestamp" => Fleet.block_timestamp()
    }
  end

  defp assert_head(wire, subscription, height) do
    ref = wire.reference
    assert_receive {:rpc_frame, ^ref, {:text, bytes}}, 5_000

    assert %{
             "method" => "eth_subscription",
             "params" => %{"subscription" => ^subscription, "result" => result}
           } = Jason.decode!(bytes)

    observed = String.to_integer(String.replace_prefix(result["number"], "0x", ""), 16)

    if observed < height,
      do: assert_head(wire, subscription, height),
      else: assert(observed == height)
  end

  defp journey(scenario) do
    fleets = Enum.map(["public", "relay"], &Fleet.start!(self(), &1))

    try do
      for fleet <- fleets do
        Fleet.script(fleet, @send, [], {:answer, hash()})
        Fleet.script(fleet, @lookup, [], {:answer, nil})
      end

      tenant =
        Tenant.open!(fleets, providers: Map.new(fleets, &{&1.name, %{"heads" => "passive"}}))

      owners = Tenant.serving_owners()

      try do
        scenario.(tenant, fleets)
        assert Rpc.call(tenant, "eth_getBalance", @balance).body["result"] == "0x10"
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

  defp submit(tenant, _fleets),
    do: Rpc.call(%{rpc_url: tenant.rpc_url <> "?include_meta=body"}, @send, [@raw])

  defp relay_native,
    do: [
      {"eth_sendRawTransactionConditional", [@raw, %{}]},
      {"eth_sendRawTransactionSync", [@raw]},
      {"eth_sendPrivateRawTransaction", [@raw]},
      {"eth_sendPrivateTransaction", [%{"tx" => @raw}]},
      {"eth_cancelPrivateTransaction", [%{"txHash" => hash()}]},
      {"eth_sendBundle", [%{"txs" => [@raw], "blockNumber" => "0x1"}]},
      {"eth_cancelBundle", [%{"replacementUuid" => "00000000-0000-0000-0000-000000000001"}]},
      {"mev_sendBundle", [%{"version" => "v0.1", "body" => [%{"tx" => @raw}]}]}
    ]

  defp pinned(tenant, fleet), do: %{rpc_url: tenant.rpc_url <> "?provider=" <> fleet.name}

  defp ws_url(tenant),
    do:
      tenant.rpc_url
      |> String.replace("http://", "ws://")
      |> String.replace("/rpc/", "/ws/rpc/")

  defp ws_call(wire, method, params) do
    id = System.unique_integer([:positive])
    ref = wire.reference
    Rpc.send!(wire, method, params, id)
    assert_receive {:rpc_frame, ^ref, {:text, bytes}}, 5_000
    assert %{"id" => ^id} = reply = Jason.decode!(bytes)
    reply
  end

  defp routed(relay, prefer \\ false, providers \\ %{}),
    do: [
      providers:
        Map.update(
          providers,
          relay.name,
          %{"role" => "reserved"},
          &Map.put(&1, "role", "reserved")
        ),
      chain: %{
        "routes" => %{"sends" => %{if(prefer, do: "prefer", else: "only") => [relay.name]}}
      }
    ]

  defp metadata(relay, prefer),
    do: %{
      "key" => "sends",
      "mode" => if(prefer, do: "prefer", else: "only"),
      "providers" => [relay.name]
    }

  defp unavailable, do: {:status, 503, [], "Service Unavailable"}
  defp cursors(fleets), do: Enum.map(fleets, &length(Fleet.drain(&1)))

  defp ledger(fleets, cursors, method),
    do:
      Enum.zip(fleets, cursors)
      |> Enum.flat_map(fn {f, n} -> Enum.drop(Fleet.drain(f), n) end)
      |> Enum.filter(&(&1.request["method"] == method))

  defp sends(fleet), do: Enum.filter(Fleet.drain(fleet), &(&1.request["method"] == @send))
  defp names(reports), do: Enum.map(reports, & &1.fleet)

  defp hash,
    do:
      "0x" <>
        Base.encode16(
          ExKeccak.hash_256(Base.decode16!(String.slice(@raw, 2..-1//1), case: :mixed)),
          case: :lower
        )
end
