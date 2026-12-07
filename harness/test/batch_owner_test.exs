defmodule Lasso.Harness.BatchOwnerTest do
  use ExUnit.Case, async: false

  alias Lasso.RPC.AttemptProjection
  alias Lasso.Test.Harness.{Fleet, Rpc, Tenant}

  @moduletag :harness
  @balance "eth_getBalance"
  @balance_params ["0x1111111111111111111111111111111111111111", "latest"]
  @logs "eth_getLogs"
  @log_params [%{"fromBlock" => "0x1", "toBlock" => "0x1"}]

  @tag feature: ["core-failover-9"]
  test "a longer-budget batch item starts while four earlier answers finish" do
    with_batch_fixture(
      fn
        @balance -> Process.sleep(800)
        _method -> :ok
      end,
      fn tenant ->
        replies = batch(tenant, mixed_items())

        assert Enum.map(replies, & &1["id"]) == Enum.to_list(1..5)
        assert Enum.map(replies, & &1["result"]) == ["0x1", "0x1", "0x1", "0x1", []]
      end
    )
  end

  @tag feature: ["core-failover-9"]
  test "a batch serves the same in-time answer as a single after a 1250 ms write" do
    with_batch_fixture(
      fn
        @balance -> Process.sleep(1_250)
        _method -> :ok
      end,
      fn tenant ->
        single = Rpc.call(tenant, @balance, @balance_params)
        assert %{"result" => "0x1"} = single.body

        assert [%{"id" => 1, "result" => "0x1"}] =
                 batch(tenant, [item(1, @balance, @balance_params)])
      end
    )
  end

  @tag feature: ["core-failover-9"]
  test "a stalled batch owner frees its slot and becomes the sole error when it exits" do
    observer = self()
    release = make_ref()

    with_batch_fixture(
      fn
        @balance -> wait_at_writer(observer, release)
        @logs -> send(observer, {:logs_writer, release})
        _method -> :ok
      end,
      fn tenant ->
        task = Task.async(fn -> batch(tenant, mixed_items()) end)

        owners =
          for _ <- 1..4, reduce: [] do
            seen ->
              receive do
                {:balance_writer, ^release, owner} -> [owner | seen]
              after
                1_000 -> seen
              end
          end

        try do
          assert [stalled | finishing] = owners
          assert length(finishing) == 3
          assert_receive {:logs_writer, ^release}, 1_000
          assert Enum.all?(owners, &Process.alive?/1)
          refute Task.yield(task, 0)

          Enum.each(finishing, &send(&1, release))
          Process.exit(stalled, :kill)
          replies = Task.await(task, 2_000)

          assert Enum.map(replies, & &1["id"]) == Enum.to_list(1..5)
          assert %{"id" => 5, "result" => []} = List.last(replies)
          assert Enum.count(replies, &(&1["result"] == "0x1")) == 3

          assert [%{"code" => -32_000, "data" => %{"reason" => "owner_down"}}] =
                   for(%{"error" => error} <- replies, do: error)
        after
          Enum.each(owners, &send(&1, release))
          Task.shutdown(task, :brutal_kill)
        end
      end
    )
  end

  @tag feature: ["core-failover-9"]
  test "closing a TCP batch ends its owner while the local writer is blocked" do
    assert_disconnected_owner_stops(fn tenant ->
      uri = URI.parse(tenant.rpc_url)
      body = Jason.encode!([item(1, @balance, @balance_params)])
      path = if uri.query, do: uri.path <> "?" <> uri.query, else: uri.path
      {:ok, socket} = :gen_tcp.connect(String.to_charlist(uri.host), uri.port, active: false)

      :ok =
        :gen_tcp.send(socket, [
          "POST ",
          path,
          " HTTP/1.1\r\n",
          "Host: ",
          uri.host,
          "\r\n",
          "Content-Type: application/json\r\n",
          "Content-Length: ",
          Integer.to_string(byte_size(body)),
          "\r\n\r\n",
          body
        ])

      fn -> :gen_tcp.close(socket) end
    end)
  end

  @tag feature: ["core-failover-9"]
  test "closing a WebSocket ends its owner while the local writer is blocked" do
    assert_disconnected_owner_stops(fn tenant ->
      wire =
        tenant.rpc_url
        |> String.replace("http://", "ws://")
        |> String.replace("/rpc/", "/ws/rpc/")
        |> Rpc.wire!()

      Rpc.send!(wire, @balance, @balance_params)
      fn -> Rpc.close!(wire) end
    end)
  end

  defp assert_disconnected_owner_stops(request) do
    observer = self()
    release = make_ref()

    with_batch_fixture(
      fn @balance -> wait_at_writer(observer, release) end,
      fn tenant ->
        close = request.(tenant)
        assert_receive {:balance_writer, ^release, owner}, 1_000
        monitor = Process.monitor(owner)
        closed_at = System.monotonic_time(:millisecond)
        close.()

        try do
          refute_receive {:DOWN, ^monitor, :process, ^owner, _reason}, 1_300
          assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}, 6_000
          assert System.monotonic_time(:millisecond) - closed_at >= 5_000
        after
          send(owner, release)
        end
      end,
      2_000
    )
  end

  defp wait_at_writer(observer, release) do
    monitor = Process.monitor(observer)
    send(observer, {:balance_writer, release, self()})

    receive do
      ^release -> :ok
      {:DOWN, ^monitor, :process, ^observer, _reason} -> :ok
    end

    Process.demonitor(monitor, [:flush])
  end

  defp with_batch_fixture(write, run, balance_timeout \\ 100) do
    previous = Application.fetch_env(:lasso, :method_timeouts)
    timeouts = Application.get_env(:lasso, :method_timeouts, %{})

    Application.put_env(
      :lasso,
      :method_timeouts,
      Map.merge(timeouts, %{@balance => balance_timeout, @logs => 600})
    )

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:lasso, :method_timeouts, value)
        :error -> Application.delete_env(:lasso, :method_timeouts)
      end
    end)

    fleet = Fleet.start!(self(), "batch-owner")

    try do
      tenant = Tenant.open!([fleet], chain: %{"head_policy" => "off"})

      try do
        Fleet.script(fleet, @balance, [], {:answer, "0x1"})
        Fleet.script(fleet, @logs, [], {:answer, []})
        profile = tenant.profile
        :ok = :meck.new(AttemptProjection, [:passthrough, :no_link])

        try do
          :ok =
            :meck.expect(AttemptProjection, :process, fn event, dispatcher, instance_id ->
              if event.fact.identity.profile == profile, do: write.(event.method)
              :meck.passthrough([event, dispatcher, instance_id])
            end)

          run.(tenant)
        after
          :meck.unload(AttemptProjection)
        end
      after
        Tenant.close!(tenant)
      end
    after
      Fleet.stop(fleet)
    end
  end

  defp mixed_items do
    Enum.map(1..4, &item(&1, @balance, @balance_params)) ++ [item(5, @logs, @log_params)]
  end

  defp item(id, method, params), do: %{jsonrpc: "2.0", id: id, method: method, params: params}

  defp batch(tenant, items) do
    response =
      Finch.build(
        :post,
        tenant.rpc_url,
        [{"content-type", "application/json"}],
        Jason.encode!(items)
      )
      |> Finch.request!(Lasso.Finch)

    assert response.status == 200
    Jason.decode!(response.body)
  end
end
