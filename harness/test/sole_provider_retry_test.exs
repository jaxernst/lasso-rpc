defmodule Lasso.Harness.SoleProviderRetryTest do
  @moduledoc """
  What a chain's only provider is sent when it fails a request. With `retry_sole_provider` on, a
  read that failed in transit is sent once more; nothing else is, and the calls each fixture
  received are the evidence.
  """
  use ExUnit.Case, async: false
  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.RPC.{RequestOptions, RequestPipeline}
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant, Unique}

  @moduletag :harness
  @moduletag feature: ["core-failover-15"]

  @read "eth_getBalance"
  @unavailable {:status, 503, [], "<html>unavailable</html>"}
  @on [chain: %{"retry_sole_provider" => true}]

  setup do
    %{mismatch: Settle.listen([:lasso, :rpc, :runner_send_mismatch])}
  end

  test "without the option a transient failure on the only provider reaches the client", ctx do
    with_tenant(1, [], fn tenant, [only] = fleets ->
      Fleet.script(only, @read, [@unavailable], {:answer, "0x1"})
      assert {%{"error" => _}, [_]} = call(tenant, fleets)
    end)

    refute_mismatch(ctx)
  end

  test "a transient failure on the only provider recovers with one more call", ctx do
    json_body = {:status, 503, [], %{error: %{code: -32_000, message: "Service unavailable"}}}
    bad_gateway = {:status, 502, [], "Bad Gateway"}

    with_tenant(1, @on, fn tenant, [only] = fleets ->
      for failure <- [@unavailable, json_body, bad_gateway, {:disconnect, 1011}] do
        Fleet.script(only, @read, [failure], {:answer, "0x1"})

        assert {%{"result" => "0x1"}, [_, _]} = call(tenant, fleets),
               inspect(failure)
      end
    end)

    refute_mismatch(ctx)
  end

  test "a provider that keeps failing gets two calls and the client its usual error", ctx do
    [off, on] =
      for opts <- [[], @on] do
        with_tenant(1, opts, fn tenant, [only] = fleets ->
          Fleet.script(only, @read, [], @unavailable)
          {%{"error" => error}, sends} = call(tenant, fleets)
          {Map.take(error, ["code", "message"]), length(sends)}
        end)
      end

    assert {error, 1} = off
    assert {^error, 2} = on
    refute_mismatch(ctx)
  end

  test "an error that is not transient is not repeated", ctx do
    for failure <- [
          {:status, 500, [], "Internal Server Error"},
          {:status, 404, [], "Not Found"},
          {:status, 429, [], "Too Many Requests"},
          {:status, 200, [], %{error: %{code: -32_602, message: "invalid params"}}},
          {:status, 200, [], %{error: %{code: 3, message: "execution reverted"}}},
          {:status, 503, [], %{error: %{code: -32_005, message: "rate limit exceeded"}}}
        ] do
      with_tenant(1, @on, fn tenant, [only] = fleets ->
        Fleet.script(only, @read, [failure], {:answer, "0x1"})
        assert {%{"error" => _}, [_]} = call(tenant, fleets), inspect(failure)
      end)
    end

    refute_mismatch(ctx)
  end

  test "a transaction and an unknown method are never repeated", ctx do
    raw = "0x02f86c0180843b9aca0082520894111111111111111111111111111111111111111180c0"

    for {method, params} <- [
          {"eth_sendRawTransaction", [raw]},
          {"custom_unknownMethod", []}
        ] do
      with_tenant(1, @on, fn tenant, [only] = fleets ->
        Fleet.script(only, method, [], @unavailable)
        Fleet.script(only, "eth_getTransactionByHash", [], {:answer, nil})
        assert {%{"error" => _}, [_]} = call(tenant, fleets, method, params), method
      end)
    end

    refute_mismatch(ctx)
  end

  test "a chain with two providers fails over and repeats neither", ctx do
    with_tenant(2, @on, fn tenant, [first, second] = fleets ->
      Fleet.script(first, @read, [@unavailable], {:answer, "0x1"})
      Fleet.script(second, @read, [], {:answer, "0x2"})
      assert {%{"result" => "0x2"}, sends} = call(tenant, fleets)
      assert Enum.map(sends, & &1.fleet) == [first.name, second.name]

      for fleet <- fleets, do: Fleet.script(fleet, @read, [], @unavailable)
      assert {%{"error" => _}, [_, _] = sends} = call(tenant, fleets)
      assert Enum.sort(Enum.map(sends, & &1.fleet)) == Enum.sort([first.name, second.name])
    end)

    refute_mismatch(ctx)
  end

  test "a read without time for the wait and another attempt answers at once", ctx do
    previous = Application.fetch_env(:lasso, :method_timeouts)
    timeouts = Application.get_env(:lasso, :method_timeouts, %{})
    Application.put_env(:lasso, :method_timeouts, Map.put(timeouts, @read, 120))

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:lasso, :method_timeouts, value)
        :error -> Application.delete_env(:lasso, :method_timeouts)
      end
    end)

    with_tenant(1, @on, fn tenant, [only] = fleets ->
      Fleet.script(only, @read, [@unavailable], {:answer, "0x1"})
      assert {%{"error" => _}, [_]} = call(tenant, fleets)
    end)

    refute_mismatch(ctx)
  end

  test "a repeat the provider's request budget refuses leaves the first error", ctx do
    budget = %{"requests_per_second" => 0.0833, "burst" => 1}

    [free, budgeted] =
      for fields <- [%{}, %{"request_budget" => budget}] do
        fleet = Fleet.start!(self(), "only-#{Unique.integer()}")
        opts = if fields == %{}, do: [], else: @on

        tenant = Tenant.open!([fleet], [providers: %{fleet.name => fields}] ++ opts)

        try do
          Fleet.script(fleet, @read, [@unavailable], {:answer, "0x1"})
          assert {%{"error" => error}, [_]} = call(tenant, [fleet])
          Map.take(error, ["code", "message"])
        after
          Tenant.close!(tenant)
          Fleet.stop(fleet)
        end
      end

    assert budgeted == free
    refute_mismatch(ctx)
  end

  test "an open circuit gets no repeat", ctx do
    opened = Settle.listen([:lasso, :circuit_breaker, :open])

    with_tenant(1, @on, fn tenant, [only] = fleets ->
      instance = Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, only.name)
      Fleet.script(only, @read, [], @unavailable)

      counts =
        for _ <- 1..10 do
          {%{"error" => _}, sends} = call(tenant, fleets)
          length(sends)
        end

      Settle.event(opened, &(&1.instance_id == instance and &1.transport == :http))
      # The fifth failure opens the circuit, and it is the third read's first.
      assert counts == [2, 2, 1, 0, 0, 0, 0, 0, 0, 0]
    end)

    refute_mismatch(ctx)
  end

  test "a caller that leaves during the wait costs no second call", ctx do
    with_tenant(1, @on, fn tenant, [only] ->
      caller = spawn(fn -> Process.sleep(:infinity) end)

      Fleet.script(
        only,
        @read,
        [
          {:respond,
           fn _request ->
             spawn(fn ->
               Process.sleep(40)
               Process.exit(caller, :kill)
             end)

             @unavailable
           end}
        ],
        {:answer, "0x1"}
      )

      scope =
        ExecutionScope.monitored(self(), caller, System.monotonic_time(:microsecond) + 5_000_000)

      options = %RequestOptions{
        profile: tenant.profile,
        strategy: :priority,
        transport: :http,
        timeout_ms: 5_000
      }

      before = length(Fleet.drain(only))

      result =
        RequestPipeline.execute_owned(scope, 31_337, @read, [address(), "latest"], options)

      assert elem(result, 0) == :error
      assert length(Fleet.drain(only)) == before + 1
    end)

    refute_mismatch(ctx)
  end

  defp with_tenant(count, opts, scenario) do
    fleets = for _ <- 1..count, do: Fleet.start!(self(), "only-#{Unique.integer()}")

    try do
      tenant = Tenant.open!(fleets, opts)

      try do
        scenario.(tenant, fleets)
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp call(tenant, fleets, method \\ @read, params \\ nil) do
    params = params || [address(), "latest"]

    {response, sends} =
      Settle.closed(
        fn -> Rpc.call(Tenant.credentials(tenant), method, params) end,
        fleets,
        %{method: method, params: params}
      )

    {response.body, sends}
  end

  defp refute_mismatch(%{mismatch: %{id: ref}}),
    do: refute_received({:surface, ^ref, _event, _measurements, _metadata})

  defp address do
    "0x" <> (Unique.integer() |> Integer.to_string(16) |> String.pad_leading(40, "0"))
  end
end
