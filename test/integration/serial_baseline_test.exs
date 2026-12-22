defmodule Lasso.Integration.SerialBaselineTest do
  use Lasso.Test.LassoIntegrationCase

  alias Lasso.Testing.{ChainHelper, MockProviderBehavior}

  @balance ["0x0000000000000000000000000000000000000001", "latest"]
  @delays [60, 430, 870]
  @clears [310, 680, 1_130, 1_590, :always]
  @arrivals [290, 720, 1_170]
  @slow 1_500
  @behaviours [answer: 2, fail: 3, missing: 2, catchup: 1, slow: 1]
  @first 1
  @cases 3_000

  defmodule DeniesUntil do
    def acquire(:dispatch, %{provider_id: provider_id}) do
      case :persistent_term.get({__MODULE__, provider_id}, nil) do
        {until, observer} ->
          now = System.monotonic_time(:millisecond)

          if now < until do
            send(observer, {:denied, provider_id, now})
            {:deny, 100, :test_capacity}
          else
            {:ok, nil}
          end

        nil ->
          {:ok, nil}
      end
    end

    def acquire(_kind, _facts), do: {:ok, nil}
    def release(_lease), do: :ok
  end

  setup do
    original = Application.get_env(:lasso, :provider_capacity)
    Application.put_env(:lasso, :provider_capacity, DeniesUntil)

    on_exit(fn ->
      if original,
        do: Application.put_env(:lasso, :provider_capacity, original),
        else: Application.delete_env(:lasso, :provider_capacity)
    end)
  end

  @tag timeout: :infinity
  test "prints each seed's serial read" do
    for seed <- @first..(@first + @cases - 1) do
      :rand.seed(:exsss, {seed, 13, 17})
      fleet = fleet()
      run = read(seed, fleet, :system)
      calls = Enum.map(run.calls, fn {index, _started, _ended, ok?} -> {index, ok?} end)

      IO.puts(
        "SERIAL BASELINE seed=#{seed} outcome=#{inspect(run.outcome)} " <>
          "answered=#{inspect(run.answered)} calls=#{inspect(calls)} " <>
          "denied=#{inspect(Enum.map(run.denied, &elem(&1, 0)))} fleet=#{inspect(fleet)}"
      )
    end
  end

  defp read(seed, fleet, origin) do
    chain = 1_000_000_000 + System.unique_integer([:positive, :monotonic])
    tag = "baseline-#{seed}-#{origin}-#{System.unique_integer([:positive])}"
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
    now = System.monotonic_time(:millisecond)
    :atomics.put(started, 1, now)

    for {%{denied_until: until}, index} <- Enum.with_index(fleet), until != nil do
      until = if until == :always, do: now + 60_000, else: now + until
      :persistent_term.put({DeniesUntil, "#{tag}-#{index}"}, {until, observer})
    end

    options = %RequestOptions{
      profile: "public",
      strategy: :priority,
      timeout_ms: 8_000,
      request_origin: origin
    }

    result = RequestPipeline.execute_via_channels(chain, "eth_getBalance", @balance, options)
    run = observe(tag, now, %{calls: [], denied: []})

    for index <- 0..(length(fleet) - 1),
        do: :persistent_term.erase({DeniesUntil, "#{tag}-#{index}"})

    ChainHelper.remove_chain("public", chain)

    answered =
      if match?({:ok, _, _}, result),
        do: Enum.find_value(run.calls, :unknown, fn {index, _, _, ok?} -> if ok?, do: index end)

    Map.merge(run, %{answered: answered, outcome: outcome(result)})
  end

  defp outcome({:ok, _result, _ctx}), do: :ok
  defp outcome({:error, error, _ctx}), do: {:error, Map.take(error, [:code, :category, :message])}

  defp observe(tag, now, run) do
    pending? = Enum.any?(run.calls, &match?({_index, _started, nil, _ok?}, &1))

    receive do
      {:call_started, ^tag, index, at} ->
        observe(tag, now, %{run | calls: run.calls ++ [{index, at - now, nil, false}]})

      {:call_ended, ^tag, index, at, ok?} ->
        open = Enum.find_index(run.calls, &match?({^index, _started, nil, _ok?}, &1))

        calls =
          List.update_at(run.calls, open, fn {^index, started, nil, false} ->
            {index, started, at - now, ok?}
          end)

        observe(tag, now, %{run | calls: calls})

      {:call_started, _earlier, _index, _at} ->
        observe(tag, now, run)

      {:call_ended, _earlier, _index, _at, _ok?} ->
        observe(tag, now, run)

      {:denied, provider_id, at} ->
        if String.starts_with?(provider_id, tag <> "-") do
          index = provider_id |> String.split("-") |> List.last() |> String.to_integer()
          observe(tag, now, %{run | denied: run.denied ++ [{index, at - now}]})
        else
          observe(tag, now, run)
        end
    after
      if(pending?, do: @slow + 500, else: 100) -> run
    end
  end

  defp behaviour(provider, call, started, observer) do
    {:conditional,
     fn
       method, params, state when method in ["eth_chainId", "eth_blockNumber"] ->
         MockProviderBehavior.execute_behavior(:healthy, method, params, state)

       _method, _params, _state ->
         call(provider, call, started, observer)
     end}
  end

  defp call(provider, {tag, index}, started, observer) do
    send(observer, {:call_started, tag, index, System.monotonic_time(:millisecond)})
    {kind, delay} = provider.behaviour
    Process.sleep(delay)
    elapsed = System.monotonic_time(:millisecond) - :atomics.get(started, 1)

    reply =
      case kind do
        :answer -> {:ok, "0x1"}
        :slow -> {:ok, "0x1"}
        :fail -> {:error, %{code: -32_000, message: "internal error"}}
        :missing -> {:error, %{code: -32_000, message: "header not found"}}
        {:catchup, at} when elapsed >= at -> {:ok, "0x1"}
        {:catchup, _at} -> {:error, %{code: -32_000, message: "header not found"}}
      end

    ended = System.monotonic_time(:millisecond)
    send(observer, {:call_ended, tag, index, ended, match?({:ok, _}, reply)})
    reply
  end

  defp fleet do
    size = 1 + :rand.uniform(3)

    for _index <- 1..size do
      behaviour =
        case pick(@behaviours) do
          :slow -> {:slow, @slow}
          :catchup -> {{:catchup, Enum.random(@arrivals)}, Enum.random(@delays)}
          kind -> {kind, Enum.random(@delays)}
        end

      until = if :rand.uniform(100) <= 35, do: Enum.random(@clears)
      %{behaviour: behaviour, denied_until: until}
    end
  end

  defp pick(weighted) do
    roll = :rand.uniform(Enum.sum(Keyword.values(weighted)))

    Enum.reduce_while(weighted, roll, fn {choice, weight}, left ->
      if left <= weight, do: {:halt, choice}, else: {:cont, left - weight}
    end)
  end
end
