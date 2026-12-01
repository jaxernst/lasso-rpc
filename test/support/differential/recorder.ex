defmodule Lasso.Test.Differential.Recorder do
  @moduledoc """
  Records what one build does with each client request, without touching its code.

  Erlang call tracing watches the request entry point and every observation writer. A
  request session is the outermost `RequestPipeline.execute_owned/5` call in one process,
  including the confirmation lookups it runs inside itself. For each client session the
  recorder keeps, in order, the observation writes and capacity releases made by its process,
  the physical arrivals at each fake upstream (matched by the session's wire identifier), and
  the caller's answer. Sessions belong to the test or scenario that was running when they
  began. Background work of the runtime is not a client session and is not recorded.
  """
  use GenServer

  alias Lasso.Test.Differential.Trace

  @entry {Lasso.RPC.RequestPipeline, :execute_owned, 5}
  @wire {Lasso.RPC.PreparedRequest, :new, 2}
  @routes [{Lasso.RPC.Channel, :request, 3}, {Lasso.RPC.Channel, :request, 4}]
  @test_start {ExUnit.Runner, :run_test, 3}

  @writers [
    {Lasso.Core.Support.CircuitBreaker, :report_canonical, 3},
    {Lasso.Providers.ProbeCoordinator, :probe_soon, 2},
    {Lasso.RPC.AttemptProjection, :process, 3},
    {Lasso.RPC.ProviderKnowledge, :record_attempt, 5},
    {Lasso.RPC.ProviderKnowledge.ShadowAgreement, :observe, 5},
    {Lasso.RPC.ProviderKnowledge.ShadowAgreement, :record, 1},
    {Lasso.RPC.ProviderKnowledge.AppliedEffects, :record_exclusion, 2},
    {Lasso.Core.Support.CredentialHealth, :observe_success, 1},
    {Lasso.Core.Support.CredentialHealth, :observe_failure, 1},
    {Lasso.RPC.Selection.Exhaustion, :record, 3},
    {Lasso.RPC.Selection.Exhaustion, :log_failure, 3},
    {Lasso.RPC.RequestProjection, :record_and_enqueue, 7},
    {Lasso.Core.Transport.UpstreamAdmission, :release, 2}
  ]

  @telemetry {:telemetry, :execute, 3}

  def start do
    {:ok, pid} = GenServer.start(__MODULE__, nil, name: __MODULE__)
    pid
  end

  @doc "Labels the sessions that start from now on, for scenarios run outside ExUnit's runner."
  def label(label), do: GenServer.call(__MODULE__, {:label, label}, :infinity)

  @doc "Notes a fake upstream so routes can be named by it."
  def upstream(name, urls) do
    if pid = Process.whereis(__MODULE__), do: send(pid, {:upstream, name, urls})
    :ok
  end

  @doc "Notes one physical arrival at a fake upstream."
  def arrival(name, transport, request) do
    if pid = Process.whereis(__MODULE__),
      do: send(pid, {:arrival, name, transport, request["method"], request["id"]})

    :ok
  end

  @doc "Waits until every trace message sent so far is handled and returns the sessions by label."
  def collect do
    ref = :erlang.trace_delivered(:all)

    receive do
      {:trace_delivered, :all, ^ref} -> :ok
    end

    GenServer.call(__MODULE__, :collect, :infinity)
  end

  @impl true
  def init(_) do
    for {module, _, _} <- [@entry, @wire, @test_start, @telemetry | @routes ++ @writers],
        do: Code.ensure_loaded!(module)

    :erlang.trace_pattern(@entry, [{:_, [], [{:return_trace}, {:exception_trace}]}], [:local])
    :erlang.trace_pattern(@test_start, true, [:local])

    for mfa <- [@wire | @routes ++ @writers], do: :erlang.trace_pattern(mfa, true, [:global])

    :erlang.trace_pattern(@telemetry, [{[[:lasso | :_], :_, :_], [], []}], [:global])
    :erlang.trace(:all, true, [:call, {:tracer, self()}])
    :erlang.trace(self(), false, [:call])

    {:ok,
     %{
       label: nil,
       stacks: %{},
       sessions: %{},
       order: [],
       wires: %{},
       instances: %{},
       upstreams: %{},
       next: 0
     }}
  end

  @impl true
  def handle_call({:label, label}, _from, state), do: {:reply, :ok, %{state | label: label}}

  def handle_call(:collect, _from, state) do
    sessions =
      state.order
      |> Enum.reverse()
      |> Enum.map(&Map.fetch!(state.sessions, &1))
      |> Enum.filter(& &1.client?)
      |> Enum.map(&Trace.session(&1, state.instances, state.upstreams))
      |> Enum.group_by(& &1.label, &Map.delete(&1, :label))

    {:reply, sessions, %{state | sessions: %{}, order: [], wires: %{}, stacks: %{}}}
  end

  @impl true
  def handle_info({:trace, _pid, :call, {ExUnit.Runner, :run_test, [_config, test, _]}}, state),
    do: {:noreply, %{state | label: "#{inspect(test.module)} #{test.name}"}}

  def handle_info({:trace, pid, :call, {Lasso.RPC.RequestPipeline, :execute_owned, args}}, state) do
    [_scope, _chain, method, _params, opts] = args

    case Map.get(state.stacks, pid, []) do
      [] ->
        id = state.next

        session = %{
          label: state.label,
          client?: opts.request_origin == :client,
          method: method,
          profile: opts.profile,
          events: [],
          arrivals: [],
          answer: nil
        }

        {:noreply,
         %{
           state
           | stacks: Map.put(state.stacks, pid, [id]),
             sessions: Map.put(state.sessions, id, session),
             order: [id | state.order],
             next: id + 1
         }}

      [id | _] = stack ->
        {:noreply, %{state | stacks: Map.put(state.stacks, pid, [id | stack])}}
    end
  end

  def handle_info(
        {:trace, pid, kind, {Lasso.RPC.RequestPipeline, :execute_owned, 5}, value},
        state
      )
      when kind in [:return_from, :exception_from] do
    case Map.get(state.stacks, pid, []) do
      [id] ->
        state = update_session(state, id, &%{&1 | answer: {kind, value}})
        {:noreply, %{state | stacks: Map.delete(state.stacks, pid)}}

      [_ | stack] ->
        {:noreply, %{state | stacks: Map.put(state.stacks, pid, stack)}}

      [] ->
        {:noreply, state}
    end
  end

  def handle_info({:trace, pid, :call, {Lasso.RPC.PreparedRequest, :new, [_, wire]}}, state) do
    case Map.get(state.stacks, pid) do
      [id | _] -> {:noreply, %{state | wires: Map.put(state.wires, wire, id)}}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:trace, _pid, :call, {Lasso.RPC.Channel, :request, [channel | _]}}, state),
    do: {:noreply, note_channel(state, channel)}

  def handle_info({:trace, pid, :call, {module, function, args}}, state) do
    state = Enum.reduce(args, state, &note_channel(&2, &1))

    case Map.get(state.stacks, pid) do
      [id | _] ->
        {:noreply,
         update_session(state, id, &%{&1 | events: [{module, function, args} | &1.events]})}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:upstream, name, urls}, state),
    do:
      {:noreply, %{state | upstreams: Enum.reduce(urls, state.upstreams, &Map.put(&2, &1, name))}}

  def handle_info({:arrival, name, transport, method, wire}, state) do
    case Map.get(state.wires, wire) do
      nil ->
        {:noreply, state}

      id ->
        {:noreply,
         update_session(state, id, &%{&1 | arrivals: [{name, transport, method} | &1.arrivals]})}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp update_session(state, id, fun) do
    case Map.fetch(state.sessions, id) do
      {:ok, session} -> %{state | sessions: Map.put(state.sessions, id, fun.(session))}
      :error -> state
    end
  end

  defp note_channel(state, %Lasso.RPC.Channel{instance_id: id, provider_id: provider})
       when is_binary(id),
       do: %{state | instances: Map.put(state.instances, id, provider)}

  defp note_channel(state, _term), do: state
end
