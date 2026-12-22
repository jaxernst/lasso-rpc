defmodule Lasso.Integration.HedgedReadTest do
  use Lasso.Test.LassoIntegrationCase

  @moduletag timeout: 20_000

  import Phoenix.ConnTest
  import Plug.Conn

  alias Lasso.RPC.{RequestOptions, RequestPipeline}
  alias Lasso.Testing.MockProviderBehavior

  @endpoint LassoWeb.Endpoint
  @balance ["0x0000000000000000000000000000000000000001", "latest"]

  # Denies a provider's first dispatch, then admits every later one.
  defmodule DeniesOnce do
    def acquire(:dispatch, %{provider_id: provider_id}) do
      case :persistent_term.get({__MODULE__, provider_id}, nil) do
        nil ->
          {:ok, nil}

        denied ->
          if :atomics.add_get(denied, 1, 1) == 1,
            do: {:deny, 100, :test_capacity},
            else: {:ok, nil}
      end
    end

    def acquire(_kind, _facts), do: {:ok, nil}
    def release(_lease), do: :ok
  end

  test "a read stuck on its first provider is answered by a hedge to the next", %{chain: chain} do
    setup_providers([
      %{id: "stuck", priority: 10, behavior: answers_after("stuck", 3_000)},
      %{id: "next", priority: 20, behavior: answers_after("next", 0)}
    ])

    {elapsed_ms, response} = timed(fn -> rpc(chain, "eth_getBalance", @balance) end)

    assert %{"result" => "0x1"} = response
    assert response["lasso_meta"]["selected_provider"]["id"] == "next"
    assert elapsed_ms < 1_000
    assert calls("stuck") == 1
    assert calls("next") == 1
  end

  test "a first provider that starts hanging holds no read past its hedge point", %{chain: chain} do
    hang = :counters.new(1, [])

    setup_providers([
      %{id: "hangs", priority: 10, behavior: hangs_when(hang)},
      %{id: "answers", priority: 20, behavior: answers_after("answers", 0)}
    ])

    for _ <- 1..5, do: assert(%{"result" => "0x1"} = rpc(chain, "eth_getBalance", @balance))
    :counters.put(hang, 1, 1)

    for _ <- 1..8 do
      {elapsed_ms, response} = timed(fn -> rpc(chain, "eth_getBalance", @balance) end)
      assert %{"result" => "0x1"} = response
      assert elapsed_ms < 500
    end
  end

  test "a slow first answer that arrives before its hedge's answer is served", %{chain: chain} do
    setup_providers([
      %{id: "slow", priority: 10, behavior: answers_after("slow", 350)},
      %{id: "slower", priority: 20, behavior: answers_after("slower", 1_000)}
    ])

    {elapsed_ms, response} = timed(fn -> rpc(chain, "eth_getBalance", @balance) end)

    assert %{"result" => "0x1"} = response
    assert response["lasso_meta"]["selected_provider"]["id"] == "slow"
    assert elapsed_ms < 900
    assert calls("slow") == 1
    assert calls("slower") == 1
  end

  test "a sole provider keeps the whole deadline without a hedge", %{chain: chain} do
    setup_providers([%{id: "only", priority: 10, behavior: answers_after("only", 500)}])

    {elapsed_ms, response} = timed(fn -> rpc(chain, "eth_getBalance", @balance) end)

    assert %{"result" => "0x1"} = response
    assert [%{"outcome" => "success", "role" => nil}] = attempts(response)
    assert elapsed_ms >= 500
    assert calls("only") == 1
  end

  test "a state read at a block number stuck on its first provider is answered by a hedge",
       %{chain: chain} do
    setup_providers([
      %{id: "pinned-stuck", priority: 10, behavior: answers_after("pinned-stuck", 3_000)},
      %{id: "pinned-next", priority: 20, behavior: answers_after("pinned-next", 0)}
    ])

    {elapsed_ms, response} =
      timed(fn ->
        rpc(chain, "eth_getBalance", ["0x0000000000000000000000000000000000000001", "0x1"])
      end)

    assert %{"result" => "0x1"} = response
    assert response["lasso_meta"]["selected_provider"]["id"] == "pinned-next"
    assert elapsed_ms < 1_000
    assert calls("pinned-stuck") == 1
    assert calls("pinned-next") == 1
  end

  # Serially a read stops after three providers. A hedge takes one of those turns, so a state
  # read at a block number gets one more send and still reaches the fourth provider; at a tag it
  # keeps the cap.
  for {selector, sends} <- [{"0x1", [1, 1, 1, 1]}, {"latest", [1, 1, 1, 0]}] do
    @tag selector: selector, sends: sends
    test "a state read at #{selector} that every provider lacks sends #{Enum.sum(sends)} times",
         %{chain: chain, selector: selector, sends: sends} do
      setup_providers([
        %{id: "lacks-slow", priority: 10, behavior: lacks_block_after("lacks-slow", 400)},
        %{id: "lacks-b", priority: 20, behavior: lacks_block_after("lacks-b", 0)},
        %{id: "lacks-c", priority: 30, behavior: lacks_block_after("lacks-c", 0)},
        %{id: "lacks-d", priority: 40, behavior: lacks_block_after("lacks-d", 0)}
      ])

      response =
        rpc(chain, "eth_getBalance", ["0x0000000000000000000000000000000000000001", selector])

      assert %{"error" => _} = response
      assert Enum.map(~w(lacks-slow lacks-b lacks-c lacks-d), &calls/1) == sends
    end
  end

  # The block can reach the hedge's provider while the first attempt is still in flight, so the
  # serial walk, asking that provider later, would get the answer.
  test "a hedge that found the block missing is asked once more when the walk runs out",
       %{chain: chain} do
    setup_providers([
      %{id: "late-first", priority: 10, behavior: lacks_block_after("late-first", 400)},
      %{id: "late-hedge", priority: 20, behavior: lacks_block_once("late-hedge")}
    ])

    response =
      rpc(chain, "eth_getBalance", ["0x0000000000000000000000000000000000000001", "0x1"])

    assert %{"result" => "0x1"} = response
    assert response["lasso_meta"]["selected_provider"]["id"] == "late-hedge"
    assert calls("late-first") == 1
    assert calls("late-hedge") == 2
  end

  test "a hedge passes a provider whose circuit is open", %{chain: chain} do
    setup_providers([
      %{id: "open-hangs", priority: 10, behavior: answers_after("open-hangs", 3_000)},
      %{id: "open-circuit", priority: 20, behavior: answers_after("open-circuit", 0)},
      %{id: "open-next", priority: 30, behavior: answers_after("open-next", 0)}
    ])

    instance = Lasso.Providers.Catalog.lookup_instance_id("public", chain, "open-circuit")
    breaker = {instance, :http}
    Lasso.Core.Support.CircuitBreaker.open(breaker)
    assert Lasso.Core.Support.CircuitBreaker.get_state(breaker).state == :open

    {elapsed_ms, response} = timed(fn -> rpc(chain, "eth_getBalance", @balance) end)

    assert %{"result" => "0x1"} = response
    assert response["lasso_meta"]["selected_provider"]["id"] == "open-next"
    assert elapsed_ms < 1_000
    assert calls("open-hangs") == 1
    assert calls("open-circuit") == 0
    assert calls("open-next") == 1
  end

  # The second provider's circuit is open when the hedge is due and half-open by the time the
  # first attempt fails, so the serial walk would reach it; the hedge waits rather than end the
  # read.
  test "a hedge keeps a provider whose circuit is open for the walk's later turn",
       %{chain: chain} do
    original = Application.get_env(:lasso, :circuit_breaker)
    Application.put_env(:lasso, :circuit_breaker, recovery_timeout: 700)

    on_exit(fn ->
      if original,
        do: Application.put_env(:lasso, :circuit_breaker, original),
        else: Application.delete_env(:lasso, :circuit_breaker)
    end)

    setup_providers([
      %{id: "reopen-first", priority: 10, behavior: lacks_block_after("reopen-first", 1_100)},
      %{id: "reopen-next", priority: 20, behavior: answers_after("reopen-next", 0)}
    ])

    instance = Lasso.Providers.Catalog.lookup_instance_id("public", chain, "reopen-next")
    breaker = {instance, :http}
    Lasso.Core.Support.CircuitBreaker.open(breaker)
    assert Lasso.Core.Support.CircuitBreaker.get_state(breaker).state == :open

    {elapsed_ms, response} = timed(fn -> rpc(chain, "eth_getBalance", @balance) end)

    assert %{"result" => "0x1"} = response
    assert response["lasso_meta"]["selected_provider"]["id"] == "reopen-next"
    assert elapsed_ms >= 1_100
    assert calls("reopen-first") == 1
    assert calls("reopen-next") == 1
  end

  # The hedge finds the block missing on its provider, which gets the block soon after, and the
  # retry beside the first attempt passes over a provider whose circuit is open. When the first
  # attempt fails, the hedge's provider is asked again rather than wait behind the open circuit.
  test "a hedge ready to be asked again goes before a provider kept for its open circuit",
       %{chain: chain} do
    setup_providers([
      %{id: "kept-first", priority: 10, behavior: lacks_block_after("kept-first", 400)},
      %{id: "kept-return", priority: 20, behavior: lacks_block_once("kept-return")},
      %{id: "kept-open", priority: 30, behavior: answers_after("kept-open", 0)},
      %{id: "kept-hangs", priority: 40, behavior: answers_after("kept-hangs", 3_000)}
    ])

    instance = Lasso.Providers.Catalog.lookup_instance_id("public", chain, "kept-open")
    Lasso.Core.Support.CircuitBreaker.open({instance, :http})
    assert Lasso.Core.Support.CircuitBreaker.get_state({instance, :http}).state == :open

    {elapsed_ms, response} =
      timed(fn ->
        rpc(chain, "eth_getBalance", ["0x0000000000000000000000000000000000000001", "0x1"])
      end)

    assert %{"result" => "0x1"} = response
    assert response["lasso_meta"]["selected_provider"]["id"] == "kept-return"
    assert elapsed_ms < 1_000
    assert calls("kept-first") == 1
    assert calls("kept-return") == 2
    assert calls("kept-open") == 0
    assert calls("kept-hangs") == 1
  end

  # The hedge's provider has no dispatch capacity at the hedge point and has it again when the
  # first attempt fails, where the serial walk sends to it.
  test "a hedge keeps a provider whose dispatch capacity denies it", %{chain: chain} do
    denied = :atomics.new(1, [])
    :persistent_term.put({DeniesOnce, "capacity-next"}, denied)
    original = Application.get_env(:lasso, :provider_capacity)
    Application.put_env(:lasso, :provider_capacity, DeniesOnce)

    on_exit(fn ->
      :persistent_term.erase({DeniesOnce, "capacity-next"})

      if original,
        do: Application.put_env(:lasso, :provider_capacity, original),
        else: Application.delete_env(:lasso, :provider_capacity)
    end)

    setup_providers([
      %{id: "capacity-first", priority: 10, behavior: lacks_block_after("capacity-first", 400)},
      %{id: "capacity-next", priority: 20, behavior: answers_after("capacity-next", 0)}
    ])

    {elapsed_ms, response} = timed(fn -> rpc(chain, "eth_getBalance", @balance) end)

    assert %{"result" => "0x1"} = response
    assert response["lasso_meta"]["selected_provider"]["id"] == "capacity-next"
    assert elapsed_ms >= 400
    assert :atomics.get(denied, 1) == 2
    assert calls("capacity-first") == 1
    assert calls("capacity-next") == 1
  end

  test "a hedge's error waits while the first attempt can still answer", %{chain: chain} do
    setup_providers([
      %{id: "answers-late", priority: 10, behavior: answers_after("answers-late", 400)},
      %{id: "rejects-fast", priority: 20, behavior: rejects_params("rejects-fast")}
    ])

    response = rpc(chain, "eth_getBalance", @balance)

    assert %{"result" => "0x1"} = response
    assert response["lasso_meta"]["selected_provider"]["id"] == "answers-late"
    assert calls("answers-late") == 1
    assert calls("rejects-fast") == 1
  end

  test "a block read at a block number waits on its provider without a hedge", %{chain: chain} do
    setup_providers([
      %{id: "block-slow", priority: 10, behavior: answers_after("block-slow", 400)},
      %{id: "block-next", priority: 20, behavior: answers_after("block-next", 0)}
    ])

    response = rpc(chain, "eth_getBlockTransactionCountByNumber", ["0x1"])

    assert %{"result" => "0x1"} = response
    assert response["lasso_meta"]["selected_provider"]["id"] == "block-slow"
    assert calls("block-slow") == 1
    assert calls("block-next") == 0
  end

  test "a system read waits on its provider without a hedge", %{chain: chain} do
    setup_providers([
      %{id: "system-slow", priority: 10, behavior: answers_after("system-slow", 400)},
      %{id: "system-next", priority: 20, behavior: answers_after("system-next", 0)}
    ])

    options = %RequestOptions{
      profile: "public",
      strategy: :priority,
      timeout_ms: 2_000,
      request_origin: :system
    }

    {elapsed_ms, result} =
      timed(fn ->
        RequestPipeline.execute_via_channels(chain, "eth_getBalance", @balance, options)
      end)

    assert {:ok, _response, _ctx} = result
    assert elapsed_ms >= 400
    assert calls("system-slow") == 1
    assert calls("system-next") == 0
  end

  @log_filters [
    {"a block range", %{"fromBlock" => "0x1", "toBlock" => "0x1"}},
    {"a tag range", %{"fromBlock" => "latest", "toBlock" => "latest"}},
    {"a block hash", %{"blockHash" => "0x" <> String.duplicate("ab", 32)}}
  ]

  for {shape, filter} <- @log_filters do
    @tag filter: filter
    test "a log read over #{shape} waits on its provider without a hedge", %{
      chain: chain,
      filter: filter
    } do
      setup_providers([
        %{id: "logs-slow", priority: 10, behavior: answers_after("logs-slow", 400, [])},
        %{id: "logs-next", priority: 20, behavior: answers_after("logs-next", 0, [])}
      ])

      response = rpc(chain, "eth_getLogs", [filter])

      assert %{"result" => []} = response
      assert response["lasso_meta"]["selected_provider"]["id"] == "logs-slow"
      assert calls("logs-slow") == 1
      assert calls("logs-next") == 0
    end
  end

  test "a raw transaction is sent once without a hedge", %{chain: chain} do
    setup_providers([
      %{id: "send-slow", priority: 10, behavior: answers_after("send-slow", 400, "0x12")},
      %{id: "send-next", priority: 20, behavior: answers_after("send-next", 0, "0x12")}
    ])

    response = rpc(chain, "eth_sendRawTransaction", ["0x02"])

    assert %{"result" => "0x12"} = response
    assert calls("send-slow") == 1
    assert calls("send-next") == 0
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

  defp rejects_params(provider_id) do
    observer = self()

    {:conditional,
     fn
       method, params, state when method in ["eth_chainId", "eth_blockNumber"] ->
         MockProviderBehavior.execute_behavior(:healthy, method, params, state)

       _method, _params, _state ->
         send(observer, {:upstream_call, provider_id})
         {:error, %{code: -32_602, message: "invalid argument 0: hex string has length 0"}}
     end}
  end

  defp hangs_when(hang) do
    {:conditional,
     fn
       method, params, state when method in ["eth_chainId", "eth_blockNumber"] ->
         MockProviderBehavior.execute_behavior(:healthy, method, params, state)

       _method, _params, _state ->
         if :counters.get(hang, 1) == 1, do: Process.sleep(3_000)
         {:ok, "0x1"}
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

  defp attempts(response) do
    Enum.map(response["lasso_meta"]["attempted_channels"], &Map.put_new(&1, "role", nil))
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
