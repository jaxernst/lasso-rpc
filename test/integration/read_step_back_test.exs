defmodule Lasso.ReadStepBackTest do
  use ExUnit.Case, async: false

  alias Lasso.Operator.Commands
  alias Lasso.Test.Harness.Fleet

  @moduletag :integration

  setup do
    directory = Application.fetch_env!(:lasso, :backend_config)[:config][:profiles_dir]
    path = Path.join(directory, "public.yml")
    contents = File.read!(path)
    client = Application.fetch_env!(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    :ets.match_delete(:lasso_instance_state, {{:read_step_back, :_, :_}, :_, :_})

    on_exit(fn ->
      File.write!(path, contents)
      assert :ok = Commands.reload()
      Application.put_env(:lasso, :http_client, client)
    end)

    {:ok, path: path}
  end

  @hang {[], {:hold, :hang}}
  @answer {[], {:answer, "0x10"}}

  test "a route that hangs twice on a method follows the others for that method only", ctx do
    publish(ctx, [
      %{"eth_getBalance" => @hang, "eth_getTransactionCount" => @answer},
      %{"eth_getBalance" => @answer, "eth_getTransactionCount" => @answer}
    ])

    assert %{"result" => "0x10"} = read()
    assert %{"result" => "0x10"} = read()
    assert asked() == [2, 2]

    assert %{"result" => "0x10"} = read()
    assert asked() == [2, 3]

    assert %{"result" => "0x10"} = read("eth_getTransactionCount")
    assert asked("eth_getTransactionCount") == [1, 0]
  end

  test "a route that answers between two hangs keeps its place", ctx do
    publish(ctx, [
      %{"eth_getBalance" => {[{:hold, :hang}, {:answer, "0x10"}], {:hold, :hang}}},
      %{"eth_getBalance" => @answer}
    ])

    for _ <- 1..4, do: assert(%{"result" => "0x10"} = read())
    assert asked() == [4, 3]
  end

  test "a read too heavy for every route moves no route back", ctx do
    too_heavy = {:error, -32_000, "execution timeout"}

    publish(ctx, [
      %{"eth_getBalance" => {[{:hold, :hang}, {:hold, :hang}], {:answer, "0x10"}}},
      %{"eth_getBalance" => {[too_heavy, too_heavy], {:answer, "0x10"}}}
    ])

    for _ <- 1..2, do: assert(%{"error" => _} = read())
    assert %{"result" => "0x10"} = read()
    assert asked() == [3, 2]
  end

  test "a provider that is removed and added again starts without its step back", ctx do
    publish(ctx, [%{"eth_getBalance" => @hang}, %{"eth_getBalance" => @answer}])
    for _ <- 1..3, do: assert(%{"result" => "0x10"} = read())
    assert asked() == [2, 3]

    [hung, healthy] = Process.get(:fleets)
    configure(ctx, [{healthy, 2}])
    Process.sleep(1_000)
    Fleet.script(hung, "eth_getBalance", [], {:answer, "0x10"})
    configure(ctx, [{hung, 1}, {healthy, 2}])

    assert %{"result" => "0x10"} = read()
    assert asked() == [3, 3]
  end

  defp read(method \\ "eth_getBalance") do
    port = LassoWeb.Endpoint.config(:http)[:port]

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/profile/public/priority/31337",
        [{"content-type", "application/json"}],
        Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: []})
      )
      |> Finch.request(Lasso.Finch, receive_timeout: 5_000)

    Jason.decode!(response.body)
  end

  defp asked(method \\ "eth_getBalance") do
    calls = Enum.flat_map(Process.get(:fleets), &Fleet.drain/1)
    counts = Enum.frequencies(for %{request: %{"method" => ^method}} = c <- calls, do: c.fleet)
    for n <- 1..length(Process.get(:fleets)), do: Map.get(counts, "p#{n}", 0)
  end

  defp publish(ctx, scripts) do
    fleets =
      for {methods, n} <- Enum.with_index(scripts, 1) do
        fleet = Fleet.start!(self(), "p#{n}")
        for {m, {calls, fallback}} <- methods, do: Fleet.script(fleet, m, calls, fallback)
        fleet
      end

    Process.put(:fleets, fleets)
    configure(ctx, Enum.with_index(fleets, 1))
  end

  defp configure(ctx, routes) do
    providers =
      for {fleet, n} <- routes do
        %{
          id: fleet.name,
          url: fleet.url,
          priority: n,
          background_observations: false,
          subscribe_new_heads: false
        }
      end

    config = %{chains: %{anvil: %{chain_id: 31_337, providers: providers}}}
    File.write!(ctx.path, "---\nname: public\nslug: public\n---\n" <> Jason.encode!(config))
    assert :ok = Commands.reload()
  end
end
