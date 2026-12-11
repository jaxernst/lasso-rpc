defmodule Lasso.Harness.WebSocketBatchTest do
  use ExUnit.Case, async: false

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
end
