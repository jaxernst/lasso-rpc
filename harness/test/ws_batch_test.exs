defmodule Lasso.Harness.WebSocketBatchTest do
  use ExUnit.Case, async: false

  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.RPC.Response.Capacity
  alias Lasso.RPC.Transport.WebSocket.Client
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}
  alias LassoWeb.RPCController.BatchExecutor

  @moduletag :harness
  @moduletag feature: ["core-outcome-1"]

  test "returns one ordered array and publishes Outcomes for replies and notifications" do
    fleet = Fleet.start!(self(), "ws-batch-outcomes")
    tenant = Tenant.open!([fleet])

    owner = self()
    previous = Application.fetch_env(:lasso, :outcome_callback)
    Application.put_env(:lasso, :outcome_callback, &send(owner, {:outcome, &1}))

    on_exit(fn ->
      case previous do
        {:ok, callback} -> Application.put_env(:lasso, :outcome_callback, callback)
        :error -> Application.delete_env(:lasso, :outcome_callback)
      end
    end)

    wire =
      tenant
      |> Tenant.credentials()
      |> Map.fetch!(:rpc_url)
      |> String.replace("http://", "ws://")
      |> String.replace("/rpc/", "/ws/rpc/")
      |> Rpc.wire!()

    ref = wire.reference
    Fleet.script(fleet, "eth_getBalance", [], {:answer, "0x1234"})

    try do
      Client.cast(
        wire.pid,
        {:send,
         [
           %{
             jsonrpc: "2.0",
             method: "eth_getBalance",
             params: ["0x1", "latest"],
             id: "forwarded"
           },
           %{jsonrpc: "2.0", method: "eth_chainId", id: nil},
           42,
           %{jsonrpc: "2.0", method: "eth_subscribe", params: ["newHeads"], id: "sub"},
           %{jsonrpc: "2.0", method: "eth_chainId"}
         ]}
      )

      assert_receive {:rpc_frame, ^ref, {:text, bytes}}, 2_000

      assert [
               %{"id" => "forwarded", "result" => "0x1234"},
               %{"id" => nil, "result" => "0x7A69"},
               %{"id" => nil, "error" => %{"code" => -32_600}},
               %{"id" => "sub", "error" => %{"code" => -32_601}}
             ] = Jason.decode!(bytes)

      for {position, billable?} <-
            Enum.with_index([true, false, false, false, false], fn b, i -> {i, b} end) do
        assert_receive {:outcome,
                        %{
                          batch_position: ^position,
                          billable?: ^billable?,
                          ingress_transport: :ws
                        }}
      end

      refute_receive {:outcome, _}
      notifications = [%{jsonrpc: "2.0", method: "eth_getBalance", params: ["0x1", "latest"]}]
      Client.cast(wire.pid, {:send, notifications})

      assert_receive {:outcome,
                      %{
                        batch_position: 0,
                        ending: :upstream_success,
                        attempts: 1,
                        billable?: true,
                        ingress_transport: :ws
                      } = ws_outcome}

      refute_receive {:rpc_frame, ^ref, {:text, _}}

      http =
        Finch.build(
          :post,
          tenant.rpc_url,
          [{"content-type", "application/json"}],
          Jason.encode!(notifications)
        )

      trace = :trace.session_create(:http_batch_outcome, self(), [])

      try do
        :trace.function(trace, {BatchExecutor, :run, 2}, [{:_, [], [{:return_trace}]}], [])
        :trace.process(trace, :all, true, [:call])
        assert {:ok, %{status: 204, body: ""}} = Finch.request(http, Lasso.Finch)

        assert_receive {:trace, _, :return_from, {BatchExecutor, :run, 2},
                        %{items: [{_, {:ok, _, %{outcome: completed}}}]}}

        assert_receive {:outcome, %{ingress_transport: :http, billable?: true} = http_outcome}
        assert http_outcome === completed

        assert without_timing_and_ingress(ws_outcome) == without_timing_and_ingress(http_outcome)
      after
        :trace.session_destroy(trace)
      end

      refute_receive {:outcome, _}

      oversize = List.duplicate(%{jsonrpc: "2.0", method: "eth_chainId", id: 1}, 101)

      for batch <- [[], oversize] do
        Client.cast(wire.pid, {:send, batch})
        assert_receive {:rpc_frame, ^ref, {:text, bytes}}
        assert %{"id" => nil, "error" => %{"code" => -32_600}} = Jason.decode!(bytes)

        assert_receive {:outcome,
                        %{
                          scope: :envelope,
                          item_count: nil,
                          method: nil,
                          http_status: nil,
                          ingress_transport: :ws,
                          billable?: false
                        }}

        refute_receive {:outcome, _}
      end
    after
      if Process.alive?(wire.pid), do: Rpc.close!(wire)
      Tenant.close!(tenant)
      Fleet.stop(fleet)
    end
  end

  test "a completed batch notification stays billable when a later item loses its caller" do
    fleet = Fleet.start!(self(), "ws-batch-notification")
    tenant = Tenant.open!([fleet])
    owner = self()
    hold = make_ref()
    previous = Application.fetch_env(:lasso, :outcome_callback)
    Application.put_env(:lasso, :outcome_callback, &send(owner, {:outcome, &1}))

    on_exit(fn ->
      case previous do
        {:ok, callback} -> Application.put_env(:lasso, :outcome_callback, callback)
        :error -> Application.delete_env(:lasso, :outcome_callback)
      end
    end)

    wire =
      tenant.rpc_url
      |> String.replace_prefix("http:", "ws:")
      |> String.replace("/rpc/", "/ws/rpc/")
      |> Rpc.wire!()

    ref = wire.reference
    Fleet.script(fleet, "eth_getBalance", [], {:answer, "0x1234"})
    Fleet.script(fleet, "eth_gasPrice", [{:hold, hold}], {:answer, "0x1"})

    try do
      Client.cast(
        wire.pid,
        {:send,
         [
           %{jsonrpc: "2.0", method: "eth_getBalance", params: ["0x1", "latest"]},
           %{jsonrpc: "2.0", method: "eth_gasPrice", id: 2}
         ]}
      )

      assert_receive {:fleet, _, %{action: {:hold, ^hold}}}, 2_000

      assert_receive {:outcome,
                      %{
                        method: "eth_getBalance",
                        batch_position: 0,
                        ending: :upstream_success,
                        attempts: 1,
                        billable?: true
                      }}

      Rpc.close!(wire)

      assert_receive {:outcome,
                      %{
                        batch_position: 1,
                        ending: :caller_gone,
                        attempts: nil,
                        billable?: false
                      }},
                     2_000

      refute_receive {:outcome, %{batch_position: 0}}
      refute_received {:rpc_frame, ^ref, {:text, _}}
    after
      Fleet.release(fleet, hold, {:answer, "0x1"})
      if Process.alive?(wire.pid), do: Rpc.close!(wire)
      Tenant.close!(tenant)
      Fleet.stop(fleet)
    end
  end

  test "a batch refused before owner startup reports capacity with zero attempts" do
    fleet = Fleet.start!(self(), "ws-batch-refused")
    tenant = Tenant.open!([fleet])
    owner = self()
    previous_limit = Application.get_env(:lasso, :ws_connection_inflight_byte_limit)
    Application.put_env(:lasso, :ws_connection_inflight_byte_limit, 1)
    Application.put_env(:lasso, :outcome_callback, &send(owner, {:outcome, &1}))

    on_exit(fn ->
      Application.delete_env(:lasso, :outcome_callback)

      if previous_limit,
        do: Application.put_env(:lasso, :ws_connection_inflight_byte_limit, previous_limit),
        else: Application.delete_env(:lasso, :ws_connection_inflight_byte_limit)
    end)

    wire =
      tenant.rpc_url
      |> String.replace("http://", "ws://")
      |> String.replace("/rpc/", "/ws/rpc/")
      |> Rpc.wire!()

    ref = wire.reference

    try do
      Client.cast(
        wire.pid,
        {:send, [%{jsonrpc: "2.0", method: "eth_getBalance", params: ["0x1", "latest"], id: 1}]}
      )

      assert_receive {:rpc_frame, ^ref, {:text, bytes}}
      assert [%{"id" => 1, "error" => %{"code" => -32_008}}] = Jason.decode!(bytes)

      assert_receive {:outcome,
                      %{
                        batch_position: 0,
                        ending: :capacity_rejection,
                        attempts: 0,
                        billable?: false
                      }}

      refute_receive {:fleet, _, %{request: %{"method" => "eth_getBalance"}}}
    after
      if Process.alive?(wire.pid), do: Rpc.close!(wire)
      Tenant.close!(tenant)
      Fleet.stop(fleet)
    end
  end

  test "local batch metadata leaves an open subscription alive" do
    fleet = Fleet.start!(self(), "ws-batch-metadata")

    tenant =
      Tenant.open!([fleet],
        providers: %{fleet.name => %{"ws_url" => fleet.ws_url, "subscribe_new_heads" => true}}
      )

    wire =
      tenant.rpc_url
      |> String.replace("http://", "ws://")
      |> String.replace("/rpc/", "/ws/rpc/")
      |> Rpc.wire!()

    ref = wire.reference

    try do
      Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)
      assert_receive {:rpc_frame, ^ref, {:text, subscribed}}, 5_000
      assert %{"id" => 1, "result" => subscription} = Jason.decode!(subscribed)

      upstream =
        Settle.await("upstream subscribed", fn ->
          case Enum.find(Fleet.drain(fleet), &(&1.request["method"] == "eth_subscribe")) do
            nil -> :pending
            report -> {:ok, report}
          end
        end)

      Client.cast(
        wire.pid,
        {:send, [%{jsonrpc: "2.0", method: "eth_chainId", id: 2, lasso_meta: "NoTiFy"}]}
      )

      assert_receive {:rpc_frame, ^ref, {:text, reply}}, 1_000
      assert [%{"id" => 2, "result" => "0x7A69"}] = Jason.decode!(reply)
      assert_receive {:rpc_frame, ^ref, {:text, metadata}}, 1_000

      assert %{"method" => "lasso_meta", "params" => %{"transport" => "ws"}} =
               Jason.decode!(metadata)

      hash = "0x" <> String.duplicate("1", 64)

      Fleet.notify(upstream, %{
        "number" => "0x10",
        "hash" => hash,
        "parentHash" => hash,
        "timestamp" => Fleet.block_timestamp()
      })

      assert_receive {:rpc_frame, ^ref, {:text, notification}}, 1_000

      assert %{
               "method" => "eth_subscription",
               "params" => %{"subscription" => ^subscription, "result" => %{"number" => "0x10"}}
             } = Jason.decode!(notification)
    after
      if Process.alive?(wire.pid), do: Rpc.close!(wire)
      Tenant.close!(tenant)
      Fleet.stop(fleet)
    end
  end

  test "a queued item whose lease was reclaimed returns outcome unavailable" do
    fleet = Fleet.start!(self(), "ws-batch-lost-lease")
    tenant = Tenant.open!([fleet])
    owner = self()
    token = make_ref()
    Fleet.script(fleet, "eth_getBalance", [], {:hold, token})
    Application.put_env(:lasso, :outcome_callback, &send(owner, {:outcome, &1}))

    wire =
      tenant.rpc_url
      |> String.replace("http://", "ws://")
      |> String.replace("/rpc/", "/ws/rpc/")
      |> Rpc.wire!()

    ref = wire.reference

    Code.ensure_loaded!(BatchExecutor)
    Code.ensure_loaded!(Capacity)
    trace = :trace.session_create(:batch_capacity_handoff, self(), [])
    :trace.function(trace, {BatchExecutor, :run, 3}, true, [])
    :trace.function(trace, {Capacity, :deliver, 4}, true, [])
    :trace.send(trace, false, [])
    :trace.process(trace, :new, true, [:call, :send])

    try do
      Client.cast(
        wire.pid,
        {:send, [%{jsonrpc: "2.0", method: "eth_getBalance", params: ["0x1", "latest"], id: 1}]}
      )

      assert_receive {:fleet, _, %{action: {:hold, ^token}}}

      assert_receive {:trace, batch, :call, {BatchExecutor, :run, _}}
      assert :erlang.suspend_process(batch)

      try do
        :trace.send(trace, [{[batch, :_], [], []}], [])
        assert :ok = Fleet.release(fleet, token, {:answer, "0x1234"})
        assert_receive {:trace, item, :call, {Capacity, :deliver, [result, ^batch, _, _]}}
        assert_receive {:trace, ^item, :send, _, ^batch}
        assert lease = Capacity.lease(result)

        monitor = Process.monitor(item)
        Process.exit(item, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^item, :killed}, 1_000
        assert :ok = UpstreamAdmission.release(lease, :test_handoff_lost)
      after
        :erlang.resume_process(batch)
      end

      assert_receive {:rpc_frame, ^ref, {:text, bytes}}
      assert [%{"id" => 1, "error" => %{"code" => -32_000}}] = Jason.decode!(bytes)

      assert_receive {:outcome,
                      %{batch_position: 0, ending: :local_error, attempts: nil, billable?: false}}
    after
      :trace.session_destroy(trace)
      Application.delete_env(:lasso, :outcome_callback)
      if Process.alive?(wire.pid), do: Rpc.close!(wire)
      Tenant.close!(tenant)
      Fleet.stop(fleet)
    end
  end

  test "disconnect bounds the batch owner while serialized responses stall in release" do
    fleet = Fleet.start!(self(), "ws-batch-release")
    tenant = Tenant.open!([fleet])
    Fleet.script(fleet, "eth_getBalance", [], {:answer, "0x1234"})

    wire =
      tenant.rpc_url
      |> String.replace("http://", "ws://")
      |> String.replace("/rpc/", "/ws/rpc/")
      |> Rpc.wire!()

    owner = self()
    handler = make_ref()
    gate = :atomics.new(1, [])
    shards = for {_, pid, _, _} <- Supervisor.which_children(UpstreamAdmission), do: pid

    hook = fn
      state, {:in, {:"$gen_call", {batch_owner, _}, {:release, _, :batch_serialized}}}, _ ->
        send(owner, {:batch_release_stalled, batch_owner})
        wait_for_release(gate, System.monotonic_time(:millisecond) + 7_000)
        state

      state, _, _ ->
        state
    end

    for shard <- shards, do: :ok = :sys.install(shard, {handler, hook, nil})

    :ok =
      :telemetry.attach(
        handler,
        [:lasso, :upstream_admission, :released],
        fn
          _, _, %{reason: reason, retained?: true}, _
          when reason in [:batch_serialized, :owner_down] ->
            send(owner, :batch_lease_released)

          _, _, _, _ ->
            :ok
        end,
        nil
      )

    try do
      Client.cast(
        wire.pid,
        {:send,
         for id <- 1..3 do
           %{jsonrpc: "2.0", method: "eth_getBalance", params: ["0x1", "latest"], id: id}
         end}
      )

      assert_receive {:batch_release_stalled, batch_owner}, 2_000
      monitor = Process.monitor(batch_owner)
      # Allow a small scheduling margin around the five-second owner watchdog.
      deadline = System.monotonic_time(:millisecond) + 5_500
      remaining = fn -> max(0, deadline - System.monotonic_time(:millisecond)) end

      Rpc.close!(wire)
      assert_receive {:DOWN, ^monitor, :process, ^batch_owner, :killed}, remaining.()
      :atomics.put(gate, 1, 1)
      for _ <- 1..3, do: assert_receive(:batch_lease_released, remaining.())
    after
      :atomics.put(gate, 1, 1)
      for shard <- shards, do: :sys.remove(shard, handler)
      :telemetry.detach(handler)
      if Process.alive?(wire.pid), do: Rpc.close!(wire)
      Tenant.close!(tenant)
      Fleet.stop(fleet)
    end
  end

  defp wait_for_release(gate, deadline) do
    if :atomics.get(gate, 1) == 0 and System.monotonic_time(:millisecond) < deadline do
      Process.sleep(5)
      wait_for_release(gate, deadline)
    end
  end

  defp without_timing_and_ingress(outcome) do
    outcome
    |> Map.drop([
      :ingress_transport,
      :transport,
      :op_id,
      :elapsed_us,
      :lasso_overhead_ms,
      :end_to_end_latency_ms,
      :selection_latency_ms,
      :upstream_latency_ms
    ])
    |> update_in(
      [:learning_decision, :attempts],
      &Enum.map(&1, fn attempt -> Map.delete(attempt, :io_duration_us) end)
    )
  end
end
