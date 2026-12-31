defmodule Lasso.Harness.BatchSizeTest do
  use ExUnit.Case, async: false

  alias Lasso.RPC.Transport.WebSocket.Client
  alias Lasso.Test.Harness.{Fleet, Rpc, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-batch-1"]
  @method "eth_getBalance"

  # Each batch of 100 takes longer than the method's 2 s deadline.
  test "ethers-sized batches lose no call to waiting" do
    with_fleet(fn fleet, tenant ->
      Fleet.pace(fleet, 100)

      for count <- [50, 100] do
        assert %{status: 200, body: body} = post(tenant, batch(count))
        assert_all_served(body, count)
      end

      Fleet.pace(fleet, 50)
      wire = wire(tenant)
      ref = wire.reference

      for count <- [50, 100] do
        Client.cast(wire.pid, {:send, batch(count)})
        assert_receive {:rpc_frame, ^ref, {:text, body}}, 9_000
        assert_all_served(body, count)
      end

      Rpc.close!(wire)
    end)
  end

  test "a batch over the limit is refused whole, with the limit in the error" do
    with_fleet(fn _fleet, tenant ->
      assert_refused(tenant, 100)

      previous = Application.fetch_env(:lasso, :max_batch_requests)
      Application.put_env(:lasso, :max_batch_requests, 7)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:lasso, :max_batch_requests, value)
          :error -> Application.delete_env(:lasso, :max_batch_requests)
        end
      end)

      assert_refused(tenant, 7)
    end)
  end

  test "a disconnected client's queued calls are never sent" do
    with_fleet(fn fleet, tenant ->
      previous = Application.get_env(:lasso, :method_timeouts, %{})
      Application.put_env(:lasso, :method_timeouts, Map.put(previous, @method, 500))
      on_exit(fn -> Application.put_env(:lasso, :method_timeouts, previous) end)

      for {connect, running} <- [{&open_http/1, 4}, {&open_ws/1, 1}] do
        holds = for _ <- 1..running, do: {:hold, make_ref()}
        Fleet.script(fleet, @method, holds, {:answer, "0x1"})
        close = connect.(tenant)

        for _ <- 1..running,
            do: assert_receive({:fleet, _, %{action: {:hold, _}}}, 1_000)

        close.()
        # Past the running calls' deadlines, when their places would be free.
        refute_receive {:fleet, _, %{request: %{"method" => @method}}}, 1_000
      end
    end)
  end

  defp with_fleet(run) do
    fleet = Fleet.start!(self(), "batch-size")

    try do
      tenant = Tenant.open!([fleet])

      try do
        Fleet.script(fleet, @method, [], {:answer, "0x1"})
        run.(fleet, tenant)
      after
        Tenant.close!(tenant)
      end
    after
      Fleet.stop(fleet)
    end
  end

  defp open_http(tenant) do
    uri = URI.parse(tenant.rpc_url)
    body = Jason.encode!(batch(100))
    {:ok, socket} = :gen_tcp.connect(String.to_charlist(uri.host), uri.port, active: false)

    :ok =
      :gen_tcp.send(
        socket,
        "POST #{uri.path} HTTP/1.1\r\nHost: #{uri.host}\r\nContent-Type: application/json\r\n" <>
          "Content-Length: #{byte_size(body)}\r\n\r\n" <> body
      )

    fn -> :gen_tcp.close(socket) end
  end

  defp open_ws(tenant) do
    wire = wire(tenant)
    Client.cast(wire.pid, {:send, batch(100)})
    fn -> Rpc.close!(wire) end
  end

  defp assert_refused(tenant, limit) do
    assert %{status: 400, body: http} = post(tenant, batch(limit + 1))

    wire = wire(tenant)
    ref = wire.reference
    Client.cast(wire.pid, {:send, batch(limit + 1)})
    assert_receive {:rpc_frame, ^ref, {:text, ws}}, 1_000
    Rpc.close!(wire)

    for body <- [http, ws] do
      assert %{"id" => nil, "error" => error} = Jason.decode!(body)
      assert %{"code" => -32_600, "data" => %{"max_batch_size" => ^limit}} = error

      assert error["message"] ==
               "This batch has #{limit + 1} calls; the limit is #{limit}. Send at most " <>
                 "#{limit} calls per batch (ethers: batchMaxCount, viem: batchSize)."
    end
  end

  defp assert_all_served(body, count) do
    replies = Jason.decode!(body)
    assert Enum.map(replies, & &1["id"]) == Enum.to_list(1..count)
    assert Enum.reject(replies, &is_map_key(&1, "result")) == []
  end

  # ethers counts its own `eth_chainId` inside the batch.
  defp batch(count) do
    balances =
      for id <- 2..count do
        address = "0x" <> String.pad_leading(Integer.to_string(id, 16), 40, "0")
        %{jsonrpc: "2.0", id: id, method: @method, params: [address, "latest"]}
      end

    [%{jsonrpc: "2.0", id: 1, method: "eth_chainId", params: []} | balances]
  end

  defp post(tenant, batch) do
    Finch.build(
      :post,
      tenant.rpc_url,
      [{"content-type", "application/json"}],
      Jason.encode!(batch)
    )
    |> Finch.request!(Lasso.Finch)
  end

  defp wire(tenant) do
    tenant.rpc_url
    |> String.replace("http://", "ws://")
    |> String.replace("/rpc/", "/ws/rpc/")
    |> Rpc.wire!()
  end
end
