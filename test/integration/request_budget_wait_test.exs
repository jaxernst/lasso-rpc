defmodule Lasso.RequestBudgetWaitTest do
  use ExUnit.Case, async: false

  alias Lasso.Operator.Commands
  alias Lasso.Test.Harness.Fleet

  @moduletag :integration

  setup do
    directory = Application.fetch_env!(:lasso, :backend_config)[:config][:profiles_dir]
    path = Path.join(directory, "public.yml")
    contents = File.read!(path)
    client = Application.fetch_env!(:lasso, :http_client)
    timeouts = Application.get_env(:lasso, :method_timeouts)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    owner = self()

    fleets =
      for name <- ["first", "second"] do
        fleet = Fleet.start!(self(), name)

        for method <- ["eth_getBalance", "eth_sendRawTransaction"],
            do:
              Fleet.script(fleet, method, [], {:respond, arrive(owner, name, {:answer, "0x10"})})

        fleet
      end

    on_exit(fn ->
      File.write!(path, contents)
      assert :ok = Commands.reload()
      Application.put_env(:lasso, :http_client, client)

      if timeouts,
        do: Application.put_env(:lasso, :method_timeouts, timeouts),
        else: Application.delete_env(:lasso, :method_timeouts)
    end)

    {:ok, path: path, fleets: fleets}
  end

  test "a burst over the budgets that fits within a second is answered in full", ctx do
    publish(ctx, [%{requests_per_second: 10, burst: 2}, %{requests_per_second: 10, burst: 2}])

    replies = concurrently(20)

    assert Enum.all?(replies, &(&1.body["result"] == "0x10")), inspect(errors(replies))
    assert length(arrivals()) == 20
  end

  test "no provider is sent more than its budget allows, however many reads wait", ctx do
    budgets = [%{requests_per_second: 10, burst: 2}, %{requests_per_second: 5, burst: 1}]
    publish(ctx, budgets)

    replies = concurrently(60)
    arrived = arrivals()

    assert Enum.count(replies, &(&1.body["result"] == "0x10")) == length(arrived)
    assert Enum.all?(errors(replies), &(&1["code"] == -32005))

    for {name, %{requests_per_second: rps, burst: burst}} <-
          Enum.zip(["first", "second"], budgets) do
      times = for {^name, at} <- arrived, do: at

      for {from, i} <- Enum.with_index(times), {to, j} <- Enum.with_index(times), j > i do
        assert j - i + 1 <= burst + rps * (to - from) / 1_000 + 1,
               "#{name} sent #{j - i + 1} in #{to - from} ms"
      end
    end
  end

  test "a read with a short deadline fails on time when no budget frees in it", ctx do
    Application.put_env(:lasso, :method_timeouts, %{"eth_getBalance" => 500})
    publish(ctx, [%{requests_per_second: 4, burst: 1}])

    replies = concurrently(4)

    assert Enum.count(replies, &(&1.body["result"] == "0x10")) == 2
    assert Enum.all?(errors(replies), &(&1["code"] == -32005))
    assert Enum.all?(replies, &(&1.ms < 500 + 100)), inspect(Enum.map(replies, & &1.ms))
  end

  test "a budget with room sends at once, as without a budget", ctx do
    publish(ctx, [nil])
    unbudgeted = median_ms(for _ <- 1..20, do: timed_rpc())
    assert length(arrivals()) == 20

    publish(ctx, [%{requests_per_second: 1_000, burst: 100}])
    replies = for _ <- 1..20, do: timed_rpc()

    assert Enum.all?(
             replies,
             &match?(%{"result" => "0x10", "lasso_meta" => %{"budget_refusals" => []}}, &1.body)
           )

    assert length(arrivals()) == 20
    assert median_ms(replies) <= unbudgeted + 10
  end

  test "200 waiting reads finish in the time the budget allows and none is starved", ctx do
    publish(ctx, [%{requests_per_second: 200, burst: 20}])

    started = System.monotonic_time(:millisecond)
    replies = concurrently(200)
    elapsed = System.monotonic_time(:millisecond) - started

    assert Enum.all?(replies, &(&1.body["result"] == "0x10")), inspect(errors(replies))
    assert length(arrivals()) == 200
    # 180 sends past the burst at 200/s need 0.9 s.
    assert elapsed in 800..1_400, "took #{elapsed} ms"
    assert Enum.max(Enum.map(replies, & &1.ms)) < 1_400
  end

  test "a read refused by one provider and held by another's budget waits only for the budget",
       ctx do
    [first, _second] = ctx.fleets

    Fleet.script(
      first,
      "eth_getBalance",
      [],
      {:respond, arrive(self(), "first", {:status, 503, [], "busy"})}
    )

    publish(ctx, [nil, %{requests_per_second: 4, burst: 1}])

    replies = concurrently(2)

    assert Enum.all?(replies, &(&1.body["result"] == "0x10")), inspect(errors(replies))
    assert Enum.frequencies(Enum.map(arrivals(), &elem(&1, 0))) == %{"first" => 2, "second" => 2}
  end

  test "a write over the budget is not sent", ctx do
    publish(ctx, [%{requests_per_second: 4, burst: 1}])

    [sent, held] = for tx <- ["0x02", "0x03"], do: timed_rpc("eth_sendRawTransaction", [tx])

    assert sent.body["result"] == "0x10"
    assert held.body["error"]["data"]["upstream_attempts"] == 0
    assert length(arrivals()) == 1
  end

  defp arrive(owner, name, action) do
    fn _request ->
      send(owner, {:arrived, name, System.monotonic_time(:millisecond)})
      action
    end
  end

  defp concurrently(count) do
    1..count
    |> Task.async_stream(fn _ -> timed_rpc() end,
      max_concurrency: count,
      timeout: 10_000
    )
    |> Enum.map(fn {:ok, reply} -> reply end)
  end

  defp timed_rpc(method \\ "eth_getBalance", params \\ []) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    started = System.monotonic_time(:millisecond)

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/profile/public/priority/31337?include_meta=body",
        [{"content-type", "application/json"}],
        Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params})
      )
      |> Finch.request(Lasso.Finch, receive_timeout: 5_000)

    %{body: Jason.decode!(response.body), ms: System.monotonic_time(:millisecond) - started}
  end

  defp median_ms(replies),
    do: Enum.at(Enum.sort(Enum.map(replies, & &1.ms)), div(length(replies), 2))

  defp errors(replies), do: for(%{body: %{"error" => error}} <- replies, do: error)

  defp arrivals(seen \\ []) do
    receive do
      {:arrived, name, at} -> arrivals([{name, at} | seen])
    after
      200 -> Enum.sort_by(seen, &elem(&1, 1))
    end
  end

  defp publish(ctx, budgets) do
    providers =
      for {{fleet, budget}, priority} <- Enum.with_index(Enum.zip(ctx.fleets, budgets), 1) do
        %{
          id: fleet.name,
          url: fleet.url,
          priority: priority,
          background_observations: false,
          subscribe_new_heads: false
        }
        |> then(&if(budget, do: Map.put(&1, :request_budget, budget), else: &1))
      end

    config = %{chains: %{anvil: %{chain_id: 31337, providers: providers}}}
    File.write!(ctx.path, "---\nname: public\nslug: public\n---\n" <> Jason.encode!(config))
    assert :ok = Commands.reload()
  end
end
