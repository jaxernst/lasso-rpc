defmodule Lasso.Integration.TurnOpenDiagTest do
  use Lasso.Test.LassoIntegrationCase

  @moduletag timeout: 20_000

  import Phoenix.ConnTest
  import Plug.Conn

  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Testing.MockProviderBehavior

  @endpoint LassoWeb.Endpoint
  @balance ["0x0000000000000000000000000000000000000001", "latest"]

  for n <- 1..3 do
    test "diagnostic #{n}: what sends an open provider after its turn", %{chain: chain} do
      run(chain, unquote(n))
    end
  end

  defp run(chain, n) do
    original = Application.get_env(:lasso, :circuit_breaker)
    Application.put_env(:lasso, :circuit_breaker, recovery_timeout: 500)

    on_exit(fn ->
      if original,
        do: Application.put_env(:lasso, :circuit_breaker, original),
        else: Application.delete_env(:lasso, :circuit_breaker)
    end)

    first = "turn-first-#{n}"
    open = "turn-open-#{n}"
    hedge = "turn-hedge-#{n}"

    setup_providers([
      %{id: first, priority: 10, behavior: fails_after(first, 400)},
      %{id: open, priority: 20, behavior: fails_after(open, 0, :answer)},
      %{id: hedge, priority: 30, behavior: fails_after(hedge, 700)}
    ])

    instance = Lasso.Providers.Catalog.lookup_instance_id("public", chain, open)
    breaker = {instance, :http}
    Process.register(self(), :diag_turn_open)
    on_exit(fn -> if Process.whereis(:diag_turn_open), do: Process.unregister(:diag_turn_open) end)

    t0 = System.monotonic_time(:millisecond)
    CircuitBreaker.open(breaker)
    observer = self()
    poller = spawn(fn -> poll(breaker, observer, nil) end)

    sent_at = System.monotonic_time(:millisecond)
    response = rpc(chain, "eth_getBalance", @balance)
    done_at = System.monotonic_time(:millisecond)
    Process.exit(poller, :kill)
    Process.unregister(:diag_turn_open)

    events =
      Stream.repeatedly(fn ->
        receive do
          {:diag, at, term} -> {at - t0, term}
          {:upstream_call, provider_id, at} -> {at - t0, {:upstream_call, provider_id}}
          {:breaker, at, state} -> {at - t0, {:breaker, state}}
        after
          100 -> nil
        end
      end)
      |> Enum.take_while(& &1)
      |> Enum.sort_by(&elem(&1, 0))

    timeline =
      [{0, :breaker_opened}, {sent_at - t0, :request_sent}] ++
        events ++ [{done_at - t0, {:response, Map.has_key?(response, "result")}}]

    lines = Enum.map_join(timeline, "\n", fn {at, term} -> "#{at}ms #{inspect(term)}" end)
    IO.puts("TURN-OPEN DIAG #{n}\n#{lines}")
    flunk("TURN-OPEN DIAG #{n}\n#{lines}")
  end

  defp poll(breaker, observer, last) do
    state = CircuitBreaker.get_state(breaker).state

    if state != last,
      do: send(observer, {:breaker, System.monotonic_time(:millisecond), state})

    Process.sleep(5)
    poll(breaker, observer, state)
  end

  defp fails_after(provider_id, delay_ms, outcome \\ :error) do
    observer = self()

    {:conditional,
     fn
       method, params, state when method in ["eth_chainId", "eth_blockNumber"] ->
         MockProviderBehavior.execute_behavior(:healthy, method, params, state)

       _method, _params, _state ->
         send(observer, {:upstream_call, provider_id, System.monotonic_time(:millisecond)})
         Process.sleep(delay_ms)

         if outcome == :answer,
           do: {:ok, "0x1"},
           else: {:error, %{code: -32_000, message: "internal error"}}
     end}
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
