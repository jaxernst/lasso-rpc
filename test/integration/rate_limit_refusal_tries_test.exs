defmodule Lasso.RateLimitRefusalTriesTest do
  use ExUnit.Case, async: false

  alias Lasso.Operator.Commands
  alias Lasso.Test.Harness.Fleet

  @moduletag :integration

  setup do
    directory = Application.fetch_env!(:lasso, :backend_config)[:config][:profiles_dir]
    path = Path.join(directory, "public.yml")
    contents = File.read!(path)
    client = Application.fetch_env!(:lasso, :http_client)
    ws_client = Application.fetch_env!(:lasso, :ws_client_module)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)

    on_exit(fn ->
      File.write!(path, contents)
      assert :ok = Commands.reload()
      Application.put_env(:lasso, :http_client, client)
      Application.put_env(:lasso, :ws_client_module, ws_client)
    end)

    {:ok, path: path}
  end

  @too_many {:status, 429, [], "Too Many Requests"}
  @quota {:error, -32_005, "Too many requests"}
  @unavailable {:status, 503, [], "Service Unavailable"}
  @answers %{
    "eth_getBalance" => "0x10",
    "eth_sendRawTransaction" => "0x" <> String.duplicate("a", 64)
  }

  test "a read refused by three providers for quota is answered by the fourth", ctx do
    publish(ctx, [@too_many, @quota, @too_many, :answer])

    assert %{"result" => "0x10"} = read()
    assert asked() == [1, 1, 1, 1]
  end

  test "a read every provider refuses asks each once and ends with the usual error", ctx do
    publish(ctx, List.duplicate(@too_many, 4))

    assert read()["error"] == %{"code" => -32_005, "message" => "Rate limited by provider"}
    assert asked() == [1, 1, 1, 1]
  end

  # A resting provider is ordered behind the others but not skipped, so while all ten rest
  # each read still asks each of them once.
  test "ten refusing providers are each asked once per read, also while they rest", ctx do
    publish(ctx, List.duplicate(@quota, 10))

    for _ <- 1..2 do
      assert read()["error"] == %{"code" => -32_005, "message" => "Too many requests"}
      assert asked() == List.duplicate(1, 10)
    end
  end

  test "server errors still spend the three tries", ctx do
    publish(ctx, [@unavailable, @unavailable, @unavailable, :answer])

    assert %{"error" => _} = read()
    assert asked() == [1, 1, 1, 0]
  end

  test "a transaction send refused for quota moves on as before", ctx do
    publish(ctx, [@too_many, @too_many, @too_many, :answer])

    assert %{"result" => "0x" <> _} = read("eth_sendRawTransaction", ["0x02"])
    assert asked("eth_sendRawTransaction") == [1, 1, 1, 1]
  end

  test "each item of a batch moves past providers that refuse it for quota", ctx do
    publish(ctx, [@too_many, @quota, @too_many, :answer])

    replies =
      post(for id <- 1..2, do: %{jsonrpc: "2.0", id: id, method: "eth_getBalance", params: []})

    assert Enum.map(replies, & &1["result"]) == ["0x10", "0x10"]
  end

  test "a provider refusing over HTTP is asked over its WebSocket only after the others", ctx do
    publish_ws(ctx, [@quota, :answer])

    assert %{"result" => "0x10"} = read()
    assert routes() == [{"p1", :http}, {"p2", :http}]
  end

  test "a provider's WebSocket can still answer once the other providers refuse", ctx do
    split = fn _request, transport -> if transport == :ws, do: {:answer, "0x10"}, else: @quota end
    publish_ws(ctx, [{:respond, split}, @quota])

    assert %{"result" => "0x10"} = read()
    assert routes() == [{"p1", :http}, {"p1", :ws}, {"p2", :http}]
  end

  defp read(method \\ "eth_getBalance", params \\ []),
    do: post(%{jsonrpc: "2.0", id: 1, method: method, params: params})

  defp post(body) do
    port = LassoWeb.Endpoint.config(:http)[:port]

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/profile/public/priority/31337",
        [{"content-type", "application/json"}],
        Jason.encode!(body)
      )
      |> Finch.request(Lasso.Finch, receive_timeout: 5_000)

    Jason.decode!(response.body)
  end

  defp routes,
    do:
      for(%{request: %{"method" => "eth_getBalance"}} = c <- calls(), do: {c.fleet, c.transport})

  # Reads wait until every WebSocket is connected, so its route is a candidate.
  defp publish_ws(ctx, actions) do
    owner = self()
    upgraded = {:respond, fn _ -> send(owner, :upgraded) && {:answer, true} end}
    publish(ctx, actions, true, &Fleet.script(&1, "fixture_upgrade", [], upgraded))
    for _ <- actions, do: assert_receive(:upgraded, 3_000)
    Process.sleep(300)
  end

  defp asked(method \\ "eth_getBalance") do
    counts = Enum.frequencies(for %{request: %{"method" => ^method}} = c <- calls(), do: c.fleet)
    for n <- 1..length(Process.get(:fleets)), do: Map.get(counts, "p#{n}", 0)
  end

  # The fleet log is cumulative, so each call returns only what arrived since the last one.
  defp calls do
    for fleet <- Process.get(:fleets) do
      log = Enum.filter(Fleet.drain(fleet), & &1[:request])
      seen = Process.get({:seen, fleet.pid}, 0)
      Process.put({:seen, fleet.pid}, length(log))
      Enum.drop(log, seen)
    end
    |> List.flatten()
  end

  defp publish(ctx, actions, ws \\ false, prepare \\ fn _fleet -> :ok end) do
    fleets =
      for {action, n} <- Enum.with_index(actions, 1) do
        fleet = Fleet.start!(self(), "p#{n}")

        for {method, answer} <- @answers,
            do:
              Fleet.script(
                fleet,
                method,
                [],
                if(action == :answer, do: {:answer, answer}, else: action)
              )

        prepare.(fleet)

        fleet
      end

    Process.put(:fleets, fleets)

    providers =
      for {fleet, n} <- Enum.with_index(fleets, 1) do
        %{
          id: fleet.name,
          url: fleet.url,
          priority: n,
          background_observations: false,
          subscribe_new_heads: false
        }
        |> then(&if(ws, do: Map.put(&1, :ws_url, fleet.ws_url), else: &1))
      end

    config = %{chains: %{anvil: %{chain_id: 31_337, providers: providers}}}
    File.write!(ctx.path, "---\nname: public\nslug: public\n---\n" <> Jason.encode!(config))
    assert :ok = Commands.reload()
  end
end
