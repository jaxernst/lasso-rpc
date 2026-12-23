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

  test "a read refused by three providers for quota is answered by the fourth", ctx do
    publish(ctx, [@too_many, @quota, @too_many, {:answer, "0x10"}])

    assert %{"result" => "0x10"} = read()
    assert asked() == [1, 1, 1, 1]
  end

  test "a read every provider refuses asks each once and ends with the usual error", ctx do
    publish(ctx, List.duplicate(@too_many, 4))

    assert %{"error" => %{"code" => -32_005}} = read()
    assert asked() == [1, 1, 1, 1]
  end

  test "ten providers that all refuse are each asked once", ctx do
    publish(ctx, List.duplicate(@quota, 10))

    assert %{"error" => %{"code" => -32_005}} = read()
    assert asked() == List.duplicate(1, 10)
  end

  test "server errors still spend the three tries", ctx do
    publish(ctx, [@unavailable, @unavailable, @unavailable, {:answer, "0x10"}])

    assert %{"error" => _} = read()
    assert asked() == [1, 1, 1, 0]
  end

  test "a transaction send refused for quota moves on as before", ctx do
    publish(ctx, [@too_many, @too_many, @too_many, {:answer, "0x" <> String.duplicate("a", 64)}])

    assert %{"result" => "0x" <> _} = read("eth_sendRawTransaction", ["0x02"])
    assert asked("eth_sendRawTransaction") == [1, 1, 1, 1]
  end

  test "a provider refusing over HTTP is asked again over its WebSocket", ctx do
    owner = self()

    publish(ctx, [@quota, {:answer, "0x10"}], true, fn fleet ->
      Fleet.script(
        fleet,
        "fixture_upgrade",
        [],
        {:respond,
         fn _ ->
           send(owner, :upgraded)
           {:answer, true}
         end}
      )
    end)

    assert_receive :upgraded, 3_000
    assert_receive :upgraded, 3_000
    Process.sleep(300)

    assert %{"result" => "0x10"} = read()

    assert for(
             %{request: %{"method" => "eth_getBalance"}} = c <- calls(),
             do: {c.fleet, c.transport}
           ) ==
             [{"p1", :http}, {"p1", :ws}, {"p2", :http}]
  end

  defp read(method \\ "eth_getBalance", params \\ []) do
    port = LassoWeb.Endpoint.config(:http)[:port]

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/profile/public/priority/31337",
        [{"content-type", "application/json"}],
        Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params})
      )
      |> Finch.request(Lasso.Finch, receive_timeout: 5_000)

    Jason.decode!(response.body)
  end

  defp asked(method \\ "eth_getBalance") do
    counts = Enum.frequencies(for %{request: %{"method" => ^method}} = c <- calls(), do: c.fleet)
    for n <- 1..length(Process.get(:fleets)), do: Map.get(counts, "p#{n}", 0)
  end

  defp calls,
    do:
      Enum.flat_map(Process.get(:fleets), &Enum.filter(Fleet.drain(&1), fn c -> c[:request] end))

  defp publish(ctx, actions, ws \\ false, prepare \\ fn _fleet -> :ok end) do
    fleets =
      for {action, n} <- Enum.with_index(actions, 1) do
        fleet = Fleet.start!(self(), "p#{n}")

        for m <- ["eth_getBalance", "eth_sendRawTransaction"],
            do: Fleet.script(fleet, m, [], action)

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
