defmodule Lasso.Integration.HedgeSearchSeedDiagTest do
  use Lasso.Test.LassoIntegrationCase

  alias Lasso.BlockSync.Registry
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Providers.Catalog
  alias Lasso.Testing.ChainHelper

  @balance ["0x0000000000000000000000000000000000000001", "0x64"]

  defmodule Denies do
    def acquire(:dispatch, %{provider_id: provider_id}) do
      case :persistent_term.get({__MODULE__, provider_id}, nil) do
        observer when is_pid(observer) ->
          send(observer, {:denied, provider_id, System.monotonic_time(:millisecond)})
          {:deny, 100, :test_capacity}

        nil ->
          {:ok, nil}
      end
    end

    def acquire(_kind, _facts), do: {:ok, nil}
    def release(_lease), do: :ok
  end

  setup do
    capacity = Application.get_env(:lasso, :provider_capacity)
    breaker = Application.get_env(:lasso, :circuit_breaker)
    Application.put_env(:lasso, :provider_capacity, Denies)

    on_exit(fn ->
      restore(:provider_capacity, capacity)
      restore(:circuit_breaker, breaker)
    end)
  end

  defp restore(key, nil), do: Application.delete_env(:lasso, key)
  defp restore(key, value), do: Application.put_env(:lasso, key, value)

  @tag timeout: :infinity
  test "print the runner's serial and hedged reads for three search seeds" do
    cases = [
      {1943, 938,
       [
         %{reply: {:missing, 769}, head: 99},
         %{reply: {:hang, 0}, head: 99},
         %{reply: {:revert, 750}, head: 100, open: true},
         %{reply: {:ok, 215}, head: 100}
       ]},
      {17178, nil,
       [
         %{reply: {:missing, 875}, head: 99},
         %{reply: {:hang, 0}, head: 99},
         %{reply: {:missing, 307}, head: 100, denied: true},
         %{reply: {:ok, 2}, head: 100}
       ]},
      {5043, 372,
       [
         %{reply: {:missing, 231}, head: 100},
         %{reply: {:missing, 245}, head: 99},
         %{reply: {:invalid, 585}, head: 100, open: true},
         %{reply: {:ok, 690}, head: 99}
       ]}
    ]

    for {seed, recovery, fleet} <- cases, origin <- [:system, :client], run <- 1..2 do
      if recovery,
        do: Application.put_env(:lasso, :circuit_breaker, recovery_timeout: recovery),
        else: Application.delete_env(:lasso, :circuit_breaker)

      read = read(seed, fleet, origin)

      IO.puts(
        "SEED DIAG #{seed} #{origin} run=#{run} outcome=#{inspect(read.outcome)} " <>
          "elapsed=#{read.elapsed} calls=#{inspect(read.calls)} " <>
          "denied=#{inspect(read.denied)} steers=#{inspect(read.steers, limit: :infinity)}"
      )
    end
  end

  defp read(seed, fleet, origin) do
    chain = 1_000_000_000 + System.unique_integer([:positive, :monotonic])
    tag = "seed-#{seed}-#{origin}-#{System.unique_integer([:positive])}"
    started = :atomics.new(1, signed: true)
    observer = self()

    specs =
      fleet
      |> Enum.with_index()
      |> Enum.map(fn {provider, index} ->
        %{
          id: "#{tag}-#{index}",
          priority: 10 * (index + 1),
          behavior: behaviour(provider, {tag, index}, started, observer)
        }
      end)

    setup_providers(specs, chain: chain)

    for {provider, index} <- Enum.with_index(fleet) do
      instance = Catalog.lookup_instance_id("public", chain, "#{tag}-#{index}")
      :ok = Registry.put_height(chain, instance, provider.head, :http, %{})

      if Map.get(provider, :open) do
        CircuitBreaker.open({instance, :http})
        assert CircuitBreaker.get_state({instance, :http}).state == :open
      end

      if Map.get(provider, :denied),
        do: :persistent_term.put({Denies, "#{tag}-#{index}"}, observer)
    end

    handler = "seed-diag-#{tag}"

    :telemetry.attach(
      handler,
      [:lasso, :rpc, :null_recovery, :decision],
      fn _event, _measurements, metadata, pid -> send(pid, {:steer, metadata}) end,
      observer
    )

    now = System.monotonic_time(:millisecond)
    :atomics.put(started, 1, now)

    options = %RequestOptions{
      profile: "public",
      strategy: :priority,
      timeout_ms: 2_000,
      request_origin: origin
    }

    result = RequestPipeline.execute_via_channels(chain, "eth_getBalance", @balance, options)
    elapsed = System.monotonic_time(:millisecond) - now
    run = observe(tag, now, %{calls: [], denied: [], steers: []})
    :telemetry.detach(handler)

    for index <- 0..(length(fleet) - 1),
        do: :persistent_term.erase({Denies, "#{tag}-#{index}"})

    ChainHelper.remove_chain("public", chain)
    Map.merge(run, %{outcome: outcome(result), elapsed: elapsed})
  end

  defp outcome({:ok, result, _ctx}), do: {:ok, result}
  defp outcome({:error, error, _ctx}), do: {:error, Map.take(error, [:code, :message])}

  defp observe(tag, now, run) do
    pending? = Enum.any?(run.calls, &match?({_index, _started, nil, _ok?}, &1))

    receive do
      {:call_started, ^tag, index, at} ->
        observe(tag, now, %{run | calls: run.calls ++ [{index, at - now, nil, nil}]})

      {:call_ended, ^tag, index, at, reply} ->
        open = Enum.find_index(run.calls, &match?({^index, _started, nil, _reply}, &1))

        calls =
          List.update_at(run.calls, open, fn {^index, started, nil, nil} ->
            {index, started, at - now, reply}
          end)

        observe(tag, now, %{run | calls: calls})

      {:denied, provider_id, at} ->
        index = provider_id |> String.split("-") |> List.last() |> String.to_integer()
        observe(tag, now, %{run | denied: run.denied ++ [{index, at - now}]})

      {:steer, metadata} ->
        steer = Map.take(metadata, [:result, :reason, :steered_next])
        observe(tag, now, %{run | steers: run.steers ++ [steer]})
    after
      if(pending?, do: 6_000, else: 200) -> run
    end
  end

  defp behaviour(provider, call, started, observer) do
    block = "0x" <> Integer.to_string(provider.head, 16)

    {:conditional,
     fn
       "eth_blockNumber", _params, _state ->
         {:ok, block}

       "eth_chainId" = method, params, state ->
         Lasso.Testing.MockProviderBehavior.execute_behavior(:healthy, method, params, state)

       _method, _params, _state ->
         call(provider, call, started, observer)
     end}
  end

  defp call(provider, {tag, index}, _started, observer) do
    send(observer, {:call_started, tag, index, System.monotonic_time(:millisecond)})
    {kind, delay} = provider.reply

    reply =
      case kind do
        :hang ->
          Process.sleep(5_000)
          {:error, %{code: -32_000, message: "internal error"}}

        kind ->
          Process.sleep(delay)
          reply(kind)
      end

    label = if match?({:ok, _}, reply), do: :ok, else: kind
    send(observer, {:call_ended, tag, index, System.monotonic_time(:millisecond), label})
    reply
  end

  defp reply(:ok), do: {:ok, "0x1"}
  defp reply(:missing), do: {:error, %{code: -32_000, message: "header not found"}}
  defp reply(:revert), do: {:error, %{code: 3, message: "execution reverted", data: "0x"}}
  defp reply(:invalid), do: {:error, %{code: -32_602, message: "invalid params"}}
end
