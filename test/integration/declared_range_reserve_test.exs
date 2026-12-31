defmodule Lasso.DeclaredRangeReserveTest do
  use ExUnit.Case, async: false

  alias Lasso.Operator.Commands
  alias Lasso.Test.Harness.Fleet

  @moduletag :integration

  # A 2 s deadline, so a first try that keeps time back stops at 1.2 s.
  @deadline_ms 2_000
  @slow {:after, 1_600, {:answer, []}}
  @prompt {:answer, []}
  @hung {:hold, :never_released}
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

  # The first provider's quota refusal rests it, so later reads keep it for last.
  defp rest_first([first, second | _]) do
    Fleet.script(first, "eth_getBalance", [], @quota)
    Fleet.script(second, "eth_getBalance", [], {:answer, "0x10"})
    assert %{"result" => "0x10"} = call("eth_getBalance", [address(), "latest"])
  end

  # 46 blocks, as `max_block_range` counts them.
  defp logs,
    do: call("eth_getLogs", [%{address: address(), fromBlock: "0x1", toBlock: "0x2f"}])

  defp address, do: "0x" <> String.duplicate("1", 40)

  defp call(method, params) do
    port = LassoWeb.Endpoint.config(:http)[:port]

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/profile/public/priority/31337",
        [{"content-type", "application/json"}],
        Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params})
      )
      |> Finch.request(Lasso.Finch, receive_timeout: 10_000)

    Jason.decode!(response.body)
  end

  defp asked(fleets) do
    for fleet <- fleets,
        do: Enum.count(Fleet.drain(fleet), &match?(%{request: %{"method" => "eth_getLogs"}}, &1))
  end

  defp publish(ctx, providers) do
    pairs =
      for {{range, action}, n} <- Enum.with_index(providers, 1) do
        fleet = Fleet.start!(self(), "p#{n}")
        Fleet.script(fleet, "eth_getLogs", [], action)

        entry = %{
          id: fleet.name,
          url: fleet.url,
          priority: n,
          background_observations: false,
          subscribe_new_heads: false
        }

        limits = %{capabilities: %{limits: %{max_block_range: range}}}
        {fleet, if(range, do: Map.merge(entry, limits), else: entry)}
      end

    {fleets, entries} = Enum.unzip(pairs)
    chain = %{chain_id: 31_337, timeouts: %{eth_getLogs: @deadline_ms}, providers: entries}
    config = %{chains: %{anvil: chain}}
    File.write!(ctx.path, "---\nname: public\nslug: public\n---\n" <> Jason.encode!(config))
    assert :ok = Commands.reload()
    fleets
  end
end
