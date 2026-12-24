defmodule Lasso.Integration.GetLogsBusyRangeTest do
  use Lasso.Test.LassoIntegrationCase

  alias Lasso.JSONRPC.Error, as: JError

  # 500 blocks: within the wide provider's declared 1,000 and beyond what the narrow one serves.
  @range [%{fromBlock: "0x1000000", toBlock: "0x10001f3"}]
  # 2,000 blocks: beyond every provider.
  @too_wide [%{fromBlock: "0x1000000", toBlock: "0x10007cf"}]

  for {order, names} <- [
        {"refusal then rate limit", [:narrow, :wide]},
        {"rate limit then refusal", [:wide, :narrow]}
      ] do
    test "a provider that takes the range and is due back soon earns a retry, #{order}", %{
      chain: chain
    } do
      providers(chain, unquote(names), declared: 1_000, rest_ms: 2_000)

      error = rpc_error(chain, @range)
      assert error["code"] == -32_005
      assert error["data"]["reason"] == "log_range_providers_busy"
      assert error["data"]["retry_after_ms"] in 1_900..2_200
      refute Map.has_key?(error["data"], "action")
      assert_receive {:attempt, "narrow"}
      assert_receive {:attempt, "wide"}
    end

    test "a range no provider takes whole keeps the range error, #{order}", %{chain: chain} do
      providers(chain, unquote(names), declared: 1_000, rest_ms: 2_000)

      error = rpc_error(chain, @too_wide)
      assert error["data"]["action"] == "reduce_block_range"
      refute Map.has_key?(error["data"], "retry_after_ms")
      refute Map.has_key?(error["data"], "full_range_retry_after_ms")
    end

    test "a busy provider with no declared limit keeps the range error, #{order}", %{
      chain: chain
    } do
      providers(chain, unquote(names), declared: nil, rest_ms: 2_000)

      error = rpc_error(chain, @range)
      assert error["data"]["action"] == "reduce_block_range"
      refute Map.has_key?(error["data"], "retry_after_ms")
      refute Map.has_key?(error["data"], "full_range_retry_after_ms")
    end
  end

  test "a second read whose refusal lengthens the rest is answered from the new rest",
       %{chain: chain} do
    providers(chain, [:narrow, :wide], declared: 1_000, rest_ms: 3_000)
    assert rpc_error(chain, @range)["data"]["reason"] == "log_range_providers_busy"
    assert_receive {:attempt, "wide"}

    error = rpc_error(chain, @range)
    assert error["data"]["reason"] == "log_range_providers_busy", inspect(error)
    assert error["data"]["retry_after_ms"] in 2_900..3_300
    assert_receive {:attempt, "wide"}
  end

  test "a second read during the same rest is told to narrow, with when the whole range is due",
       %{chain: chain} do
    providers(chain, [:narrow, :wide], declared: 1_000, rest_ms: 3_000, later_rest_ms: 1_000)
    assert rpc_error(chain, @range)["data"]["reason"] == "log_range_providers_busy"
    assert_receive {:attempt, "wide"}

    error = rpc_error(chain, @range)
    assert error["data"]["action"] == "reduce_block_range", inspect(error)
    assert error["data"]["full_range_retry_after_ms"] in 1..3_000
    refute Map.has_key?(error["data"], "retry_after_ms")
  end

  test "a long rest is answered with the range error and when the whole range is due", %{
    chain: chain
  } do
    providers(chain, [:narrow, :wide], declared: 1_000, rest_ms: 60_000)

    error = rpc_error(chain, @range)
    assert error["data"]["action"] == "reduce_block_range"
    assert error["data"]["full_range_retry_after_ms"] in 59_000..60_000
    refute Map.has_key?(error["data"], "retry_after_ms")
  end

  test "a range every declared limit refuses is answered without a call", %{chain: chain} do
    providers(chain, [:narrow, :wide], declared: 1_000, narrow_declared: 100, rest_ms: 2_000)

    error = rpc_error(chain, @too_wide)
    assert error["data"]["action"] == "reduce_block_range"
    assert error["data"]["max_block_range"] == 1_000
    refute Map.has_key?(error["data"], "retry_after_ms")
    refute_received {:attempt, _}
  end

  test "a read refused by the one provider asked, between two whose limits rule it out, is told to narrow",
       %{chain: chain} do
    observer = self()

    [{"first", 1, 1_000}, {"asked", 2, nil}, {"third", 3, 1_000}]
    |> Enum.map(fn {id, priority, cap} ->
      %{
        id: id,
        priority: priority,
        background_observations: false,
        capabilities: limit(cap),
        behavior:
          {:conditional,
           fn method, params, state ->
             if method == "eth_getLogs", do: send(observer, {:attempt, id})

             behavior =
               if method == "eth_getLogs",
                 do: {:error, JError.new(-32_000, "exceed maximum block range: 5000")},
                 else: :healthy

             Lasso.Testing.MockProviderBehavior.execute_behavior(behavior, method, params, state)
           end}
      }
    end)
    |> setup_providers(chain: chain)

    error = rpc_error(chain, [%{fromBlock: "0x1000000", toBlock: "0x100176f"}])
    assert error["code"] == -32_005, inspect(error)
    assert error["data"]["action"] == "reduce_block_range"
    assert_receive {:attempt, "asked"}
    refute_received {:attempt, "first"}
    refute_received {:attempt, "third"}
  end

  defp providers(chain, names, opts) do
    observer = self()
    opts = Keyword.put(opts, :asks, :counters.new(1, []))

    names
    |> Enum.with_index(1)
    |> Enum.map(fn {name, priority} ->
      %{
        id: Atom.to_string(name),
        priority: priority,
        background_observations: false,
        capabilities: capabilities(name, opts),
        behavior:
          {:conditional,
           fn method, params, state ->
             if method == "eth_getLogs", do: send(observer, {:attempt, Atom.to_string(name)})

             Lasso.Testing.MockProviderBehavior.execute_behavior(
               behavior(name, method, opts),
               method,
               params,
               state
             )
           end}
      }
    end)
    |> setup_providers(chain: chain)
  end

  defp capabilities(:wide, opts), do: limit(opts[:declared])
  defp capabilities(:narrow, opts), do: limit(opts[:narrow_declared])

  defp limit(nil), do: %{}
  defp limit(cap), do: %{limits: %{max_block_range: cap}}

  defp behavior(:narrow, "eth_getLogs", _opts),
    do: {:error, JError.new(-32_000, "range too large, max 100 blocks")}

  # The first refusal states rest_ms, later ones later_rest_ms when given.
  defp behavior(:wide, "eth_getLogs", opts) do
    asked = :counters.get(opts[:asks], 1)
    :counters.add(opts[:asks], 1, 1)
    wait_ms = if asked == 0, do: opts[:rest_ms], else: opts[:later_rest_ms] || opts[:rest_ms]

    {:error,
     JError.new(429, "Too Many Requests",
       category: :rate_limit,
       retriable?: true,
       data: %{retry_after_ms: wait_ms}
     )}
  end

  defp behavior(_name, _method, _opts), do: :healthy

  defp rpc_error(chain, params) do
    {:ok, _} = Application.ensure_all_started(:inets)
    port = LassoWeb.Endpoint.config(:http)[:port]
    url = String.to_charlist("http://127.0.0.1:#{port}/rpc/priority/#{chain}")
    body = Jason.encode!(%{jsonrpc: "2.0", method: "eth_getLogs", params: params, id: 1})

    assert {:ok, {{_, 200, _}, _, response}} =
             :httpc.request(:post, {url, [], ~c"application/json", body}, [], [])

    Jason.decode!(to_string(response))["error"]
  end
end
