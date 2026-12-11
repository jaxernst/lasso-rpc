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
end
