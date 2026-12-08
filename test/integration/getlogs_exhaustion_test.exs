defmodule Lasso.Integration.GetLogsExhaustionTest do
  use Lasso.Test.LassoIntegrationCase

  alias Lasso.Events.RoutingDecision
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.{Observability, RequestOptions, RequestPipeline}
  alias LassoWeb.RPCController.BatchExecutor

  defmodule ResponseLimitClient do
    def request(_provider, "eth_getLogs", _params, opts) do
      context = Keyword.fetch!(opts, :attempt_dispatch)
      :ok = Lasso.Core.Transport.AttemptProtocol.send_confirmed(context)
      {:terminal, kind, fields} = LassoCore.Attempt.Reply.limit_report(0)
      :ok = Lasso.Core.Transport.AttemptProtocol.terminal(context, kind, fields)
      {:error, {:response_limit, :response_too_large}}
    end

    defdelegate request(provider, method, params, opts), to: Lasso.Testing.BehaviorHttpClient
  end

  setup do
    previous = Application.get_env(:lasso, :method_timeouts, %{})
    Application.put_env(:lasso, :method_timeouts, Map.put(previous, "eth_getLogs", 800))
    on_exit(fn -> Application.put_env(:lasso, :method_timeouts, previous) end)
    :ok
  end

  for {label, failures, expected_cap} <- [
        {"deadline", [10_000, :always_timeout], nil},
        {"rate limit", [10_000, :rate_limit], nil},
        {"dispatch budget", [10_000, :rate_limit, :rate_limit], nil},
        {"smaller then larger stated number", [10_000, 20_000, :rate_limit], nil},
        {"larger then smaller stated number", [10_000, 5_000, :rate_limit], nil},
        {"uncapped refusal", [10_000, :uncapped, :rate_limit], nil},
        {"no advertised cap", [:uncapped, :rate_limit], nil},
        {"result count", [:result_limit, :rate_limit], nil},
        {"result count within configured cap",
         [{:configured_result, 2000}, {:configured_result, 2000}], 2000},
        {"configured cap", [{:configured, 100_000}, :rate_limit], 100_000},
        {"smaller configured cap first",
         [{:configured, 100_000}, {:configured, 200_000}, :rate_limit], 100_000},
        {"smaller configured cap last",
         [{:configured, 200_000}, {:configured, 100_000}, :rate_limit], 100_000}
      ] do
    test "HTTP retains range advice after #{label}", %{chain: chain} do
      failures = unquote(Macro.escape(failures))
      observer = self()

      providers =
        failures
        |> Enum.with_index(1)
        |> Enum.map(fn {failure, index} ->
          %{
            id: "reader_#{index}",
            priority: index,
            background_observations: false,
            capabilities: capabilities(failure),
            behavior:
              {:conditional,
               fn method, params, state ->
                 send(observer, {:attempt, index, method})
                 behavior = behavior(failure)

                 Lasso.Testing.MockProviderBehavior.execute_behavior(
                   behavior,
                   method,
                   params,
                   state
                 )
               end}
          }
        end)

      setup_providers(providers)
      {:ok, _} = Application.ensure_all_started(:inets)
      port = LassoWeb.Endpoint.config(:http)[:port]
      url = String.to_charlist("http://127.0.0.1:#{port}/rpc/priority/#{chain}")

      body =
        Jason.encode!(%{
          jsonrpc: "2.0",
          method: "eth_getLogs",
          params: query_params(failures),
          id: 1
        })

      assert {:ok, {{_, 200, _}, _, response}} =
               :httpc.request(:post, {url, [], ~c"application/json", body}, [], [])

      error = Jason.decode!(to_string(response))["error"]
      assert error["code"] == -32_005
      assert error["data"]["action"] == "reduce_block_range"

      assert error["data"]["max_block_range"] == unquote(expected_cap)
      refute Map.has_key?(error["data"], "retry_after_ms")
      for index <- 1..length(failures), do: assert_receive({:attempt, ^index, "eth_getLogs"})
    end
  end

  @range_then_errors [
    {"range", "query returned more than 10000 results"},
    {"terminal", "internal error"}
  ]

  for {label, providers, cause} <- [
        {"a depleted cursor", @range_then_errors, nil},
        {"a spent send cap", @range_then_errors ++ [{"last", "internal error"}],
         :dispatch_budget_exhausted}
      ] do
    test "a batch item attributes held range advice with #{label}", %{
      chain: chain
    } do
      providers = unquote(providers)
      expected_cause = unquote(cause)
      expected_retries = length(providers) - 1
      observer = self()
      request_id = "batch-range-#{chain}"
      terminal = [:lasso, :rpc, :request, :terminal]
      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler,
          terminal,
          fn _, _, metadata, _ ->
            if metadata.request_id == request_id, do: send(observer, {:terminal, metadata})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)
      :ok = Phoenix.PubSub.subscribe(Lasso.PubSub, Lasso.Topics.routing_decision("public"))

      setup_providers(
        for {{id, message}, priority} <- Enum.with_index(providers, 1) do
          error = JError.new(-32_000, message)

          %{
            id: id,
            priority: priority,
            background_observations: false,
            behavior:
              {:conditional,
               fn "eth_getLogs", _, _ ->
                 send(observer, {:upstream, id})
                 {:error, error}
               end}
          }
        end
      )

      opts = %RequestOptions{
        timeout_ms: 5_000,
        strategy: :priority,
        request_id: request_id,
        ingress_transport: :http,
        batch_item?: true
      }

      item = %{index: 0, deadline_us: System.monotonic_time(:microsecond) + 5_000_000}
      params = [%{"fromBlock" => "0x1", "toBlock" => "latest"}]

      assert %{items: [{%{index: 0}, {:error, error, ctx}}]} =
               BatchExecutor.run([item], fn _, scope ->
                 RequestPipeline.execute_owned(scope, chain, "eth_getLogs", params, opts)
               end)

      assert %JError{code: -32_005, provider_id: "range", retriable?: false} = error
      for {provider_id, _} <- providers, do: assert_receive({:upstream, ^provider_id})
      refute_received {:upstream, _}

      assert %{
               executed_channel: %{provider_id: "range"},
               selected_provider: %{id: "range"},
               attempted_channels: attempts,
               retries: ^expected_retries
             } = Observability.build_client_metadata(ctx)

      assert Enum.map(attempts, & &1.channel.provider_id) == Enum.map(providers, &elem(&1, 0))

      assert_receive {:terminal, %{request_id: ^request_id, provider_id: "range"}}, 2_000

      assert_receive %RoutingDecision{
                       request_id: ^request_id,
                       provider_id: "range",
                       failover_count: ^expected_retries,
                       exhaustion_cause: ^expected_cause
                     },
                     2_000
    end
  end

  test "a local log response limit ends the walk", %{chain: chain} do
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, ResponseLimitClient)
    on_exit(fn -> Application.put_env(:lasso, :http_client, previous) end)

    setup_providers([
      %{id: "limited", priority: 1, behavior: :healthy},
      %{id: "backup", priority: 2, behavior: :healthy}
    ])

    opts = %RequestOptions{timeout_ms: 5_000, strategy: :priority}
    params = [%{"fromBlock" => "0x1", "toBlock" => "latest"}]

    assert {:error,
            %JError{code: -32_005, retriable?: false, data: %{action: :reduce_block_range}},
            ctx} =
             RequestPipeline.execute_via_channels(chain, "eth_getLogs", params, opts)

    assert %{attempted_channels: [%{channel: %{provider_id: "limited"}}]} =
             Observability.build_client_metadata(ctx)
  end

  defp query_params([{:configured_result, _cap} | _]),
    do: [%{fromBlock: "0x1", toBlock: "0x64"}]

  defp query_params(_failures),
    do: [%{fromBlock: "0x1000000", toBlock: "0x1010000"}]

  defp capabilities({:configured_result, cap}), do: %{limits: %{max_block_range: cap}}
  defp capabilities({:configured, cap}), do: %{limits: %{max_block_range: cap}}
  defp capabilities(_failure), do: %{}

  defp behavior({:configured_result, _cap}), do: behavior(:result_limit)

  defp behavior({:configured, _cap}), do: behavior(:uncapped)

  defp behavior(10_000),
    do: {:error, JError.new(-32_000, "range too large, max 10,000 blocks")}

  defp behavior(cap) when is_integer(cap),
    do: {:error, JError.new(-32_000, "range too large, max #{cap} blocks")}

  defp behavior(:result_limit),
    do: {:error, JError.new(-32_000, "query returned more than 10000 results")}

  defp behavior(:uncapped), do: {:error, JError.new(-32_000, "range too large")}

  defp behavior(:rate_limit),
    do:
      {:error,
       JError.new(-32_005, "rate limit exceeded",
         category: :rate_limit,
         retriable?: true,
         data: %{retry_after_ms: 60_000}
       )}

  defp behavior(:always_timeout), do: :always_timeout
end
