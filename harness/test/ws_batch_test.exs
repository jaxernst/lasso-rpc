defmodule Lasso.Harness.WebSocketBatchTest do
  use ExUnit.Case, async: false

  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.RPC.Transport.WebSocket.Client
  alias Lasso.Test.Harness.{Fleet, Rpc, Tenant}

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
      Client.cast(wire.pid, {:send, [%{jsonrpc: "2.0", method: "eth_chainId"}]})
      assert_receive {:outcome, %{batch_position: 0}}
      refute_receive {:rpc_frame, ^ref, {:text, _}}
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
        Lasso.Test.Harness.Settle.await("upstream subscribed", fn ->
          case Enum.find(Fleet.drain(fleet), &(&1.request["method"] == "eth_subscribe")) do
            nil -> :pending
            report -> {:ok, report}
          end
        end)

      Client.cast(
        wire.pid,
        {:send, [%{jsonrpc: "2.0", method: "eth_chainId", id: 2, lasso_meta: "notify"}]}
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
end
