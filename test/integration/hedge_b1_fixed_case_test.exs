defmodule Lasso.Integration.HedgeB1FixedCaseTest do
  use Lasso.Test.LassoIntegrationCase

  @moduletag timeout: 20_000

  import Phoenix.ConnTest
  import Plug.Conn

  alias Lasso.Testing.MockProviderBehavior

  @endpoint LassoWeb.Endpoint

  # The hedge finds the block missing on its provider, which gets the block soon after, and the
  # retry beside the first attempt sends to a provider that hangs. When the first attempt fails,
  # the next provider's circuit is open, and the retry beside the hung attempt would wait there;
  # the hedge's provider, ready to be asked again, goes first.
  test "a hedge ready to be asked again goes before a wait at an open circuit",
       %{chain: chain} do
    setup_providers([
      %{id: "ready-first", priority: 10, behavior: lacks_block_after("ready-first", 700)},
      %{id: "ready-return", priority: 20, behavior: lacks_block_once("ready-return")},
      %{id: "ready-hangs", priority: 30, behavior: answers_after("ready-hangs", 3_000)},
      %{id: "ready-open", priority: 40, behavior: answers_after("ready-open", 0)}
    ])

    instance = Lasso.Providers.Catalog.lookup_instance_id("public", chain, "ready-open")
    Lasso.Core.Support.CircuitBreaker.open({instance, :http})
    assert Lasso.Core.Support.CircuitBreaker.get_state({instance, :http}).state == :open

    {elapsed_ms, response} =
      timed(fn ->
        rpc(chain, "eth_getBalance", ["0x0000000000000000000000000000000000000001", "0x1"])
      end)

    assert %{"result" => "0x1"} = response
    assert response["lasso_meta"]["selected_provider"]["id"] == "ready-return"
    assert elapsed_ms < 1_500
    assert calls("ready-first") == 1
    assert calls("ready-return") == 2
    assert calls("ready-open") == 0
    assert calls("ready-hangs") == 1
  end

  defp answers_after(provider_id, delay_ms, result \\ "0x1") do
    observer = self()

    {:conditional,
     fn
       "eth_chainId" = method, params, state ->
         MockProviderBehavior.execute_behavior(:healthy, method, params, state)

       "eth_blockNumber" = method, params, state ->
         MockProviderBehavior.execute_behavior(:healthy, method, params, state)

       _method, _params, _state ->
         send(observer, {:upstream_call, provider_id})
         Process.sleep(delay_ms)
         {:ok, result}
     end}
  end

  defp lacks_block_after(provider_id, delay_ms) do
    observer = self()

    {:conditional,
     fn
       method, params, state when method in ["eth_chainId", "eth_blockNumber"] ->
         MockProviderBehavior.execute_behavior(:healthy, method, params, state)

       _method, _params, _state ->
         send(observer, {:upstream_call, provider_id})
         Process.sleep(delay_ms)
         {:error, %{code: -32_000, message: "header not found"}}
     end}
  end

  defp lacks_block_once(provider_id) do
    observer = self()
    asked = :counters.new(1, [])

    {:conditional,
     fn
       method, params, state when method in ["eth_chainId", "eth_blockNumber"] ->
         MockProviderBehavior.execute_behavior(:healthy, method, params, state)

       _method, _params, _state ->
         send(observer, {:upstream_call, provider_id})
         :counters.add(asked, 1, 1)

         if :counters.get(asked, 1) == 1,
           do: {:error, %{code: -32_000, message: "header not found"}},
           else: {:ok, "0x1"}
     end}
  end

  defp calls(provider_id) do
    Stream.repeatedly(fn ->
      receive do
        {:upstream_call, ^provider_id} -> :call
      after
        50 -> nil
      end
    end)
    |> Enum.take_while(& &1)
    |> length()
  end

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {System.monotonic_time(:millisecond) - started, result}
  end

  defp rpc(chain, method, params) do
    build_conn()
    |> put_req_header("content-type", "application/json")
    |> post(
      "/rpc/priority/#{chain}?include_meta=body",
      Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})
    )
    |> json_response(200)
  end
end
