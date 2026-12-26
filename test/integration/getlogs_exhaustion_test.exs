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

  @stated_cap "Block range is too large: query exceeds max block range 10000 for this profile's providers; reduce the eth_getLogs block range"
  @wide_cap "Block range is too large: query exceeds max block range 20000 for this profile's providers; reduce the eth_getLogs block range"
  @unknown_cap "Block range is too large: query exceeds max results or max block range of this profile's providers; reduce the eth_getLogs block range"
  @results "query exceeds max results: eth_getLogs response is too big for one request; reduce the block range"
  @limited_plan "eth_getLogs is limited to a 5 range, upgrade from discover plan at quicknode.com to increase the limit"
  @one_block_plan "Under the Free tier plan, you can make eth_getLogs requests with up to a 1 block range. Upgrade to PAYG for expanded block range."
  @small_plan "Under the Free tier plan, you can make eth_getLogs requests with up to a 10 block range. Based on your parameters, this block range should work: [0x1000000, 0x1000009]. Upgrade to PAYG for expanded block range."

  for {label, failures, expected_cap, expected_message} <- [
        {"deadline", [10_000, :always_timeout], 10_000, @stated_cap},
        {"rate limit", [10_000, :rate_limit], 10_000, @stated_cap},
        {"dispatch budget", [10_000, :rate_limit, :rate_limit], 10_000, @stated_cap},
        {"smaller then larger stated number", [10_000, 20_000, :rate_limit], 20_000, @wide_cap},
        {"larger then smaller stated number", [20_000, 10_000, :rate_limit], 20_000, @wide_cap},
        {"uncapped refusal", [10_000, :uncapped, :rate_limit], 10_000, @stated_cap},
        {"no advertised cap", [:uncapped, :rate_limit], nil, @unknown_cap},
        {"result count", [:result_limit, :rate_limit], nil, @results},
        {"result count within configured cap",
         [{:configured_result, 2000}, {:configured_result, 2000}], nil, @results},
        {"stated cap over the request", [{:narrow, "range too large, max 100000 blocks"}], nil,
         @unknown_cap},
        {"span over a stated limit",
         [{:narrow, "range 65537 exceeds limit of 10000"}, :rate_limit], 10_000, @stated_cap},
        {"span over a per-request allowance",
         [
           {:narrow,
            "query spans 65537 blocks (0x1000000-0x1010000), but only 10000 are allowed for this request; narrow the block range, or add an address filter"},
           :rate_limit
         ], 10_000, @stated_cap},
        {"logs over a limit", [{:narrow, "logs matched by query exceeds limit of 10000"}], nil,
         @results},
        {"results with a suggested range",
         [{:narrow, "query exceeds max results 20000, retry with the range 16777216-16787216"}],
         10_000, @results <> " Try with this block range [0x1000000, 0x1002710]"},
        {"geth's stated cap", [{:narrow, "exceed maximum block range 10000"}], 10_000,
         @stated_cap},
        {"a suggested range past toBlock",
         [{:narrow, "query exceeds max results 20000, retry with the range 16777216-16842753"}],
         nil, @results},
        {"a small plan's stated width", [{:refuse, -32_600, @small_plan}], 9,
         "Block range is too large: query exceeds max block range 9 for this profile's providers; reduce the eth_getLogs block range Try with this block range [0x1000000, 0x1000009]"},
        {"a free plan's range",
         [{:refuse, 35, "ranges over 100 blocks are not supported on free plan"}], 100,
         "Block range is too large: query exceeds max block range 100 for this profile's providers; reduce the eth_getLogs block range"},
        {"a plan of one block", [{:refuse, -32_600, @one_block_plan}], nil, @unknown_cap},
        {"a plan of one block beside a plan of 100",
         [
           {:refuse, -32_600, @one_block_plan},
           {:refuse, 35, "ranges over 100 blocks are not supported on free plan"}
         ], 100,
         "Block range is too large: query exceeds max block range 100 for this profile's providers; reduce the eth_getLogs block range"},
        {"two wordings with different caps",
         [
           {:narrow, "range 65537 exceeds limit of 20000"},
           {:narrow, "exceed maximum block range 10000"}
         ], 20_000, @wide_cap}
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
      assert error["message"] == unquote(expected_message)
      assert error["data"]["action"] == "reduce_block_range"

      assert error["data"]["max_block_range"] == unquote(expected_cap)
      refute Map.has_key?(error["data"], "retry_after_ms")
      for index <- 1..length(failures), do: assert_receive({:attempt, ^index, "eth_getLogs"})
    end
  end

  test "HTTP serves a read a small plan refuses from the next provider", %{chain: chain} do
    observer = self()
    logs = [%{"blockNumber" => "0x1000001", "data" => "0x01"}]

    setup_providers([
      %{
        id: "small_plan",
        priority: 1,
        background_observations: false,
        behavior:
          {:conditional,
           fn "eth_getLogs", params, _state ->
             send(observer, {:upstream, "small_plan", params})
             {:error, JError.new(-32_600, @limited_plan)}
           end}
      },
      %{
        id: "server",
        priority: 2,
        background_observations: false,
        behavior:
          {:conditional,
           fn "eth_getLogs", params, _state ->
             send(observer, {:upstream, "server", params})
             {:ok, logs}
           end}
      }
    ])

    {:ok, _} = Application.ensure_all_started(:inets)
    port = LassoWeb.Endpoint.config(:http)[:port]
    url = String.to_charlist("http://127.0.0.1:#{port}/rpc/priority/#{chain}")
    filter = %{"fromBlock" => "0x1000000", "toBlock" => "0x1010000"}
    body = Jason.encode!(%{jsonrpc: "2.0", method: "eth_getLogs", params: [filter], id: 1})

    assert {:ok, {{_, 200, _}, _, response}} =
             :httpc.request(:post, {url, [], ~c"application/json", body}, [], [])

    assert Jason.decode!(to_string(response))["result"] == logs
    assert_receive {:upstream, "small_plan", [^filter]}
    assert_receive {:upstream, "server", [^filter]}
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

  for {label, params, action} <- [
        {"a block range", [%{"fromBlock" => "0x1", "toBlock" => "latest"}], :reduce_block_range},
        {"one block", [%{"fromBlock" => "0x1", "toBlock" => "0x1"}], :narrow_filter},
        {"a blockHash", [%{"blockHash" => "0x" <> String.duplicate("1", 64)}], :narrow_filter}
      ] do
    test "a local log response limit ends the walk for #{label}", %{chain: chain} do
      previous = Application.get_env(:lasso, :http_client)
      Application.put_env(:lasso, :http_client, ResponseLimitClient)
      on_exit(fn -> Application.put_env(:lasso, :http_client, previous) end)

      setup_providers([
        %{id: "limited", priority: 1, behavior: :healthy},
        %{id: "backup", priority: 2, behavior: :healthy}
      ])

      opts = %RequestOptions{timeout_ms: 5_000, strategy: :priority}
      action = unquote(action)

      assert {:error, %JError{code: -32_005, retriable?: false, data: %{action: ^action}}, ctx} =
               RequestPipeline.execute_via_channels(
                 chain,
                 "eth_getLogs",
                 unquote(Macro.escape(params)),
                 opts
               )

      assert %{attempted_channels: [%{channel: %{provider_id: "limited"}}]} =
               Observability.build_client_metadata(ctx)
    end
  end

  defp query_params([{:configured_result, _cap} | _]),
    do: [%{fromBlock: "0x1", toBlock: "0x64"}]

  defp query_params(_failures),
    do: [%{fromBlock: "0x1000000", toBlock: "0x1010000"}]

  defp capabilities({:configured_result, cap}), do: %{limits: %{max_block_range: cap}}
  defp capabilities(_failure), do: %{}

  defp behavior({:configured_result, _cap}), do: behavior(:result_limit)

  defp behavior({:narrow, message}), do: {:error, JError.new(-32_602, message)}
  defp behavior({:refuse, code, message}), do: {:error, JError.new(code, message)}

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
