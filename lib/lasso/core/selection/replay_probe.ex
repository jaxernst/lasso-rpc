defmodule Lasso.RPC.Selection.ReplayProbe do
  @moduledoc false

  require Logger

  # Ordinary builds expand the probes to their original expressions.
  @compiled System.get_env("LASSO_SELECTOR_TRACE", "") != ""

  defmacro cursor_fields do
    if @compiled, do: [replay_phase: nil, replay_version: nil], else: []
  end

  defmacro request(method, strategy, do: body) do
    if @compiled do
      quote do
        unquote(__MODULE__).with_request(unquote(method), unquote(strategy), fn ->
          unquote(body)
        end)
      end
    else
      body
    end
  end

  defmacro note(event) do
    if @compiled do
      quote do: unquote(__MODULE__).record(fn -> unquote(event) end)
    end
  end

  defmacro read(key, do: body) do
    if @compiled do
      quote do: unquote(__MODULE__).input(unquote(key), fn -> unquote(body) end)
    else
      body
    end
  end

  defmacro operation(name, cursor, args, do: body) do
    if @compiled do
      quote do
        unquote(__MODULE__).observe(unquote(name), unquote(cursor), unquote(args), fn ->
          unquote(body)
        end)
      end
    else
      body
    end
  end

  defmacro initialize(cursor, strategy, before_effects) do
    if @compiled do
      quote do
        unquote(__MODULE__).start_phase(
          unquote(cursor),
          unquote(strategy),
          unquote(before_effects)
        )
      end
    else
      cursor
    end
  end

  def start_phase(cursor, strategy, before_effects) do
    if Process.get({__MODULE__, :events}) do
      phase = System.unique_integer([:positive])
      cursor = %{cursor | replay_phase: phase, replay_version: phase}
      record(fn -> {:initial, initialization(cursor, strategy, before_effects)} end)
      cursor
    else
      cursor
    end
  end

  defmacro rank(function, args) do
    if @compiled do
      quote do
        args = [unquote_splicing(args)]

        unquote(__MODULE__).record(fn ->
          {:rank, unquote(function), unquote(__MODULE__).rank_inputs(unquote(function), args)}
        end)

        apply(LassoCore.Rank, unquote(function), args)
      end
    else
      quote do: LassoCore.Rank.unquote(function)(unquote_splicing(args))
    end
  end

  def with_request(method, strategy, run) do
    case System.get_env("LASSO_SELECTOR_TRACE") do
      file when is_binary(file) and file != "" ->
        previous = Process.put({__MODULE__, :events}, [])

        try do
          run.()
        after
          events = Process.get({__MODULE__, :events}) |> Enum.reverse()
          restore({__MODULE__, :events}, previous)

          append(file, %{
            version: 1,
            method: method,
            strategy: to_string(strategy),
            events: events
          })
        end

      _ ->
        run.()
    end
  end

  defp append(file, request) do
    line = request |> :erlang.term_to_binary([:compressed]) |> Base.encode64()

    # One append per request, including concurrent requests and trial nodes.
    case File.write(file, line <> "\n", [:append]) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("selector recording write failed: #{reason}")
    end
  end

  def record(event) do
    case Process.get({__MODULE__, :events}) do
      nil -> :ok
      events -> Process.put({__MODULE__, :events}, [event.() | events])
    end
  end

  def observe(name, cursor, args, run) do
    if Process.get({__MODULE__, :events}) do
      previous = Process.put({__MODULE__, :inputs}, [])

      try do
        {result, version} = version_result(run.())
        inputs = Process.get({__MODULE__, :inputs}) |> Enum.reverse()

        record(fn ->
          {:operation, name, cursor.replay_phase, cursor.replay_version, version,
           operation_args(name, args), inputs, outcome(result)}
        end)

        result
      after
        restore({__MODULE__, :inputs}, previous)
      end
    else
      run.()
    end
  end

  defp version_result({:ok, channel, cursor}) do
    {cursor, version} = version_result(cursor)
    {{:ok, channel, cursor}, version}
  end

  defp version_result({terminal, cursor}) when terminal in [:done, :stale] do
    {cursor, version} = version_result(cursor)
    {{terminal, cursor}, version}
  end

  defp version_result(%{replay_version: _} = cursor) do
    version = System.unique_integer([:positive])
    {%{cursor | replay_version: version}, version}
  end

  defp version_result(result), do: {result, nil}

  def input(key, live) do
    case Process.get({__MODULE__, :offline}) do
      nil ->
        result = live.()

        if inputs = Process.get({__MODULE__, :inputs}) do
          Process.put({__MODULE__, :inputs}, [{key, sanitize(key, result)} | inputs])
        end

        result

      {[{^key, value} | rest], nil, []} ->
        Process.put({__MODULE__, :offline}, {rest, nil, []})
        value

      {_inputs, nil, _assumed} ->
        throw({:unreached, key})

      {inputs, available, assumed} ->
        case List.keytake(inputs, key, 0) do
          {{^key, value}, rest} ->
            Process.put({__MODULE__, :offline}, {rest, available, assumed})
            value

          nil ->
            fallback(key, inputs, available, assumed)
        end
    end
  end

  defp fallback(key, inputs, available, assumed) do
    case Map.fetch(available, key) do
      {:ok, value} ->
        value

      :error ->
        Process.put({__MODULE__, :offline}, {inputs, available, [key | assumed]})
        assume(key)
    end
  end

  def offline(inputs, available, run) do
    previous = Process.put({__MODULE__, :offline}, {inputs, available, []})

    try do
      result = run.()
      {remaining, _, assumed} = Process.get({__MODULE__, :offline})
      {:ok, result, remaining, assumed}
    catch
      {:unreached, key} -> {:unreached, key}
    after
      restore({__MODULE__, :offline}, previous)
    end
  end

  # A different rank can reach a route the live walk never assessed.
  # Evaluate it as available while retaining every actual observation in the tape.
  defp assume({:channel, _, {id, transport, instance}}),
    do: {:ok, %{provider_id: id, transport: transport, instance_id: instance}}

  defp assume({:candidate, {id, transport, instance}}),
    do: %{
      id: id,
      instance_id: instance,
      circuit_state: %{transport => :closed},
      rate_limited: %{transport => false}
    }

  defp assume({:gate, _}), do: {:closed, false}
  defp assume({:half_open_tier, _}), do: 2
  defp assume(:catalog_current), do: true
  defp assume({:learned_refusal, _}), do: false
  defp assume({:adapter_refusal, _}), do: nil
  defp assume({:vendor, _}), do: nil
  defp assume({:head_class, _}), do: 0

  defp restore(key, nil), do: Process.delete(key)
  defp restore(key, value), do: Process.put(key, value)

  def route({:ranked, candidate, transport}), do: route({candidate, transport})
  def route({provider, transport}), do: {provider.id, transport, provider.instance_id}
  def route(channel), do: {channel.provider_id, channel.transport, channel.instance_id}

  def rank_inputs(:by_instance, [groups, draws]) do
    [Enum.map(groups, &Enum.map(&1, fn {item, rate} -> {route(item), rate} end)), draws]
  end

  def rank_inputs(:by_latency, [entries, beta, draws]), do: [entries(entries), beta, draws]
  def rank_inputs(_function, [items]), do: [entries(items)]
  defp entries(items), do: Enum.map(items, fn {item, a, b} -> {route(item), a, b} end)

  def initialization(cursor, strategy, before_effects) do
    filters = cursor.filters
    plan = cursor.plan

    %{
      phase: cursor.replay_phase,
      chain: plan.chain_id,
      method: cursor.method,
      strategy: strategy,
      block_age: age(filters),
      listed: plan.route && plan.route.providers,
      before_effects: Enum.map(before_effects, &route/1),
      ranked: Enum.map(cursor.descriptors, &route/1),
      deferred: cursor.deferred_routes,
      limit: cursor.limit,
      diversity: cursor.diversity_seen,
      filters: Map.take(filters, [:include_half_open, :exclude_rate_limited]),
      providers: Enum.map(plan.providers, &provider/1),
      ranked_cursor: is_nil(cursor.learned_scope)
    }
  end

  defp age(%{requires_archival: true}), do: :archive
  defp age(%{request_facts: nil}), do: :unknown

  defp age(%{request_facts: %{block_facts: facts}, reference_height: height}) do
    case facts do
      %{block: {:tag, tag, _}} -> tag
      %{block: :omitted} -> :latest
      %{block: {:number, block}} when is_integer(height) and block >= height -> :current
      %{block: {:number, _}} when is_integer(height) -> :recent
      %{range: {_, _}} -> :range
      %{block: {:hash, _}} -> :hash
      _ -> :unknown
    end
  end

  defp provider(provider), do: Map.take(provider, [:id, :instance_id, :transports])

  defp candidate(nil), do: nil

  defp candidate(candidate) do
    Map.take(candidate, [:id, :instance_id, :transports, :circuit_state, :rate_limited])
  end

  defp channel(channel), do: Map.take(channel, [:provider_id, :instance_id, :transport])

  defp sanitize({:candidate, _}, {:error, value}), do: {:error, candidate(value)}
  defp sanitize({:candidate, _}, value), do: candidate(value)
  defp sanitize({:channel, _, _}, {:ok, value}), do: {:ok, channel(value)}

  defp sanitize({:channel, _, _}, {:error, reason})
       when reason in [
              :registry_unavailable,
              :registry_timeout,
              :provider_not_found,
              :channel_uncached
            ],
       do: {:error, reason}

  defp sanitize({:channel, _, _}, {:error, _}), do: {:error, :channel_lookup_failed}
  defp sanitize(_key, value), do: value

  defp operation_args(:prepend_preview, [channels]), do: [Enum.map(channels, &channel/1)]
  defp operation_args(_name, args), do: args

  def outcome({:ok, channel, _cursor}), do: {:ok, route(channel)}
  def outcome({:ok, channel}), do: {:ok, route(channel)}
  def outcome({terminal, _cursor}) when terminal in [:done, :stale], do: terminal
  def outcome(:unavailable), do: :unavailable
  def outcome(%{descriptors: descriptors}), do: {:cursor, Enum.map(descriptors, &route/1)}
end
