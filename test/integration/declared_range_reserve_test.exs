defmodule Lasso.DeclaredRangeReserveTest do
  use ExUnit.Case, async: false

  alias Lasso.Config.ConfigStore
  alias Lasso.Operator.Commands
  alias Lasso.RPC.Providers.CapabilityObservation
  alias Lasso.Test.Harness.Fleet
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  # A 2 s deadline, so a first try that keeps time back stops at 1.2 s.
  @deadline_ms 2_000
  @slow {:after, 1_400, {:answer, []}}
  @prompt {:answer, []}
  @hung {:hold, :never_released}
  @logs_only %{supported_methods: ["eth_getLogs"]}
  @denies_call %{unsupported_methods: ["eth_call"]}
  @denies_state %{unsupported_categories: ["state"]}
  @quota {:error, -32_005, "Too many requests", %{retry_after_ms: 60_000}}

  setup do
    directory = Application.fetch_env!(:lasso, :backend_config)[:config][:profiles_dir]
    path = Path.join(directory, "public.yml")
    contents = File.read!(path)
    client = Application.fetch_env!(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)

    on_exit(fn ->
      File.write!(path, contents)
      assert :ok = Commands.reload()
      Application.put_env(:lasso, :http_client, client)
    end)

    {:ok, path: path}
  end

  test "a slow read gets the whole deadline when every other provider declares a smaller range",
       ctx do
    fleets = publish(ctx, [{25, @prompt}, {nil, @slow}, {7, @prompt}])

    assert %{"result" => []} = logs()
    assert asked(fleets) == [0, 1, 0]
  end

  test "a resting provider that declares a smaller range keeps no time back", ctx do
    fleets = publish(ctx, [{7, @prompt}, {nil, @slow}])
    rest_first(fleets)

    assert %{"result" => []} = logs()
    assert asked(fleets) == [0, 1]
  end

  test "a hung provider still leaves time for one that accepts the range", ctx do
    fleets = publish(ctx, [{nil, @hung}, {7, @prompt}, {46, @prompt}])

    assert %{"result" => []} = logs()
    assert asked(fleets) == [1, 0, 1]
  end

  test "a hung provider still leaves time for a resting one that accepts the range", ctx do
    fleets = publish(ctx, [{nil, @prompt}, {nil, @hung}, {7, @prompt}])
    rest_first(fleets)

    assert %{"result" => []} = logs()
    assert asked(fleets) == [1, 1, 0]
  end

  test "a slow eth_call gets the whole deadline when the other provider only serves logs", ctx do
    fleets = publish(ctx, [{nil, @slow}, {@logs_only, @prompt}])

    assert %{"result" => []} = eth_call()
    assert asked(fleets, "eth_call") == [1, 0]
  end

  test "providers that declare a method or its category unsupported keep no time back", ctx do
    fleets = publish(ctx, [{nil, @slow}, {@denies_call, @prompt}, {@denies_state, @prompt}])

    assert %{"result" => []} = eth_call()
    assert asked(fleets, "eth_call") == [1, 0, 0]
  end

  # Load balancing shuffles the providers, and one that is passed over before the slow one was
  # never in its way. Eight reads leave a 1 in 65,536 chance that all of them hide the loss.
  test "a load-balanced eth_call keeps no time back for providers that never serve it", ctx do
    peers = for declared <- [@logs_only, @denies_call, @denies_state], do: {declared, @prompt}
    fleets = publish(ctx, [{nil, @slow} | peers])

    answers =
      1..8
      |> Task.async_stream(fn _ -> eth_call("load-balanced") end,
        max_concurrency: 8,
        timeout: 15_000
      )
      |> Enum.map(fn {:ok, answer} -> answer["result"] end)

    assert answers == List.duplicate([], 8)
    assert asked(fleets, "eth_call") == [8, 0, 0, 0]
  end

  test "a hung provider still leaves time for one that serves the method", ctx do
    fleets = publish(ctx, [{nil, @hung}, {@logs_only, @prompt}, {nil, @prompt}])

    assert %{"result" => []} = eth_call()
    assert asked(fleets, "eth_call") == [1, 0, 1]
  end

  test "a load-balanced eth_call still reaches the provider that serves the method", ctx do
    fleets = publish(ctx, [{nil, @hung}, {@logs_only, @prompt}, {nil, @prompt}])

    assert %{"result" => []} = eth_call("load-balanced")
    assert [_hung, 0, 1] = asked(fleets, "eth_call")
  end

  test "a provider only a probe refuses still keeps time back as a last resort", ctx do
    fleets = publish(ctx, [{nil, @hung}, {nil, @prompt}])
    probe_refuses("eth_call")

    assert %{"result" => []} = eth_call()
    assert asked(fleets, "eth_call") == [1, 1]
  end

  # Every provider keeps its place and gets a probe's refusal, which a profile file can't hold.
  defp probe_refuses(method) do
    {:ok, chain} = ConfigStore.get_chain("public", 31_337)
    observed = CapabilityObservation.capture(%{unsupported_methods: [method]})
    providers = Enum.map(chain.providers, &%{&1 | capabilities: observed})
    attrs = chain |> Map.from_struct() |> Map.put(:providers, providers)
    assert :ok = ChainHelper.put_chain("public", 31_337, attrs)
  end

  # The first provider's quota refusal rests it, so later reads keep it for last.
  defp rest_first([first, second | _]) do
    Fleet.script(first, "eth_getBalance", [], @quota)
    Fleet.script(second, "eth_getBalance", [], {:answer, "0x10"})
    assert %{"result" => "0x10"} = call("eth_getBalance", [address(), "latest"])
  end

  # 46 blocks, as `max_block_range` counts them.
  defp logs,
    do: call("eth_getLogs", [%{address: address(), fromBlock: "0x1", toBlock: "0x2f"}])

  defp eth_call(strategy \\ "priority"),
    do: call("eth_call", [%{to: address(), data: "0x"}, "latest"], strategy)

  defp address, do: "0x" <> String.duplicate("1", 40)

  defp call(method, params, strategy \\ "priority") do
    port = LassoWeb.Endpoint.config(:http)[:port]

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/profile/public/#{strategy}/31337",
        [{"content-type", "application/json"}],
        Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params})
      )
      |> Finch.request(Lasso.Finch, receive_timeout: 10_000)

    Jason.decode!(response.body)
  end

  defp asked(fleets, method \\ "eth_getLogs") do
    for fleet <- fleets,
        do: Enum.count(Fleet.drain(fleet), &match?(%{request: %{"method" => ^method}}, &1))
  end

  # Each provider is what it declares, as a block range or whole capabilities, and its answer.
  defp publish(ctx, providers) do
    pairs =
      for {{declared, action}, n} <- Enum.with_index(providers, 1) do
        fleet = Fleet.start!(self(), "p#{n}")
        for method <- ["eth_getLogs", "eth_call"], do: Fleet.script(fleet, method, [], action)

        entry = %{
          id: fleet.name,
          url: fleet.url,
          priority: n,
          background_observations: false,
          subscribe_new_heads: false
        }

        {fleet, Map.merge(entry, capabilities(declared))}
      end

    {fleets, entries} = Enum.unzip(pairs)
    timeouts = %{eth_getLogs: @deadline_ms, eth_call: @deadline_ms}
    chain = %{chain_id: 31_337, timeouts: timeouts, providers: entries}
    config = %{chains: %{anvil: chain}}
    File.write!(ctx.path, "---\nname: public\nslug: public\n---\n" <> Jason.encode!(config))
    assert :ok = Commands.reload()
    fleets
  end

  defp capabilities(nil), do: %{}
  defp capabilities(%{} = declared), do: %{capabilities: declared}
  defp capabilities(range), do: %{capabilities: %{limits: %{max_block_range: range}}}
end
