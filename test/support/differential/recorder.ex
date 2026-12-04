defmodule Lasso.Test.Differential.Recorder do
  @moduledoc """
  Records what one build shows its clients, its upstreams and its operator, without touching
  its code.

  A request session is the outermost `RequestPipeline.execute_owned/5` call in one process,
  whether a client or the system made it. The session owns that process and every process it
  spawns, so a send made by a worker stays with its request. Each session keeps the physical
  arrivals at the fake upstreams its sends produced, and the client call that started it keeps
  what the client received. Arrivals no request sent, such as probes and head polls, client
  calls no session claimed, the metric writes the Prometheus exporter makes and the warnings
  and errors Lasso logs are kept per test.

  Values are encoded when the event is handled, so a fake upstream's name, a profile and an
  instance are resolved while the fixture that owns them is alive.
  """
  use GenServer

  alias Lasso.Test.Differential.Encode

  @entry {Lasso.RPC.RequestPipeline, :execute_owned, 5}
  @wire {Lasso.RPC.PreparedRequest, :new, 2}
  @route {Lasso.RPC.Channel, :request, 3}
  @test_start {ExUnit.Runner, :run_test, 3}
  @soon_probe {Lasso.Providers.ProbeCoordinator, :probe_soon, 2}
  @verdict {Lasso.BlockSync.Registry, :put_head_lags, 2}

  # Each upstream instance is named by the fixture whose URL it was derived from, so a port
  # another process holds, which changes the URL and the derived identifier, changes no name.
  @instance {Lasso.Providers.InstanceId, :derive, 3}

  # The writes an operator reads from the Prometheus exporter. A gauge is a periodic snapshot
  # and a histogram observation a clock reading, so a counter keeps its name, labels and
  # increment and a histogram its name and labels.
  @metrics [
    {Lasso.Observability.PrometheusMetrics, :counter, 3},
    {Lasso.Observability.PrometheusMetrics, :histogram, 3}
  ]
  @log {Logger, :__do_log__, 4}

  @doc "Starts the recorder and writes its recording to `file` after the suite."
  def attach(file) do
    {:ok, _pid} = GenServer.start(__MODULE__, nil, name: __MODULE__)

    ExUnit.after_suite(fn _ ->
      File.write!(file, :erlang.term_to_binary(collect(), [:compressed]))
    end)
  end

  @doc "Labels the sessions that start from now on, for scenarios run outside ExUnit's runner."
  def label(label), do: call({:label, label})

  @doc "Notes a fake upstream so its routes are named by it."
  def upstream(name, urls), do: cast({:upstream, name, urls})

  @doc "Notes values a fixture read from its clock, in each form a recording may meet them."
  def clock_reading(values), do: cast({:clock_reading, values})

  @doc "Notes a profile a fixture created."
  def profile(slug), do: cast({:profile, slug})

  @doc """
  Notes one physical arrival at a fake upstream and what it was scripted to do, once every
  trace message the send produced has reached the recorder, so the arrival finds its request.
  """
  def arrival(name, transport, request, action) do
    if attached?(), do: delivered()
    cast({:arrival, name, transport, request, action})
  end

  @doc "Notes a client request before it is sent."
  def client(id, ingress, method, params, target),
    do: cast({:client, id, ingress, method, params, target, stamp()})

  @doc "Notes what the client received for a request."
  def received(id, output), do: cast({:received, id, output})

  @doc """
  Returns once `count` head-round verdicts have been stored for the profile, so a fixture
  reads after a known number of rounds rather than polling until one lands.
  """
  def verdicts(profile, count, timeout),
    do: GenServer.call(__MODULE__, {:verdicts, profile, count}, timeout)

  @doc "How many head-round verdicts the profile has stored so far, once every earlier one is counted."
  def verdict_count(profile) do
    delivered()
    GenServer.call(__MODULE__, {:verdict_count, profile}, :infinity)
  end

  @doc "How many soon probes Lasso has asked for so far, once every earlier call is counted."
  def soon_probes do
    delivered()
    GenServer.call(__MODULE__, :soon_probes, :infinity)
  end

  @doc "Whether this run records a trace."
  def attached?, do: Process.whereis(__MODULE__) != nil

  @doc "Waits until every trace message sent so far is handled and returns the recording."
  def collect do
    delivered()
    GenServer.call(__MODULE__, :collect, :infinity)
  end

  defp delivered do
    ref = :erlang.trace_delivered(:all)

    receive do
      {:trace_delivered, :all, ^ref} -> :ok
    end
  end

  defp call(message) do
    if Process.whereis(__MODULE__), do: GenServer.call(__MODULE__, message, :infinity), else: :ok
  end

  defp cast(message) do
    if pid = Process.whereis(__MODULE__), do: send(pid, message)
    :ok
  end

  defp stamp, do: System.monotonic_time(:nanosecond)

  @impl true
  def init(_) do
    for {module, function, arity} <-
          [@entry, @wire, @route, @test_start, @soon_probe, @verdict, @instance, @log | @metrics] do
      Code.ensure_loaded!(module)

      unless {function, arity} in module.module_info(:functions),
        do: raise("trace point #{inspect(module)}.#{function}/#{arity} does not exist")
    end

    :erlang.trace_pattern(@entry, [{:_, [], [{:return_trace}, {:exception_trace}]}], [:local])
    :erlang.trace_pattern(@test_start, [{:_, [], [{:return_trace}]}], [:local])
    :erlang.trace_pattern(@verdict, [{:_, [], [{:return_trace}]}], [:global])
    :erlang.trace_pattern(@instance, [{:_, [], [{:return_trace}]}], [:local])
    for mfa <- [@wire, @route, @soon_probe], do: :erlang.trace_pattern(mfa, true, [:global])
    for mfa <- @metrics, do: :erlang.trace_pattern(mfa, true, [:local])

    :erlang.trace_pattern(
      @log,
      for(level <- [:warning, :error], do: {[level, :"$1", :_, :_], [{:is_binary, :"$1"}], []}),
      [:global]
    )

    :erlang.trace(:all, true, [:call, :procs, {:tracer, self()}])
    :erlang.trace(self(), false, [:call, :procs])

    {:ok,
     %{
       label: nil,
       labels: %{},
       stacks: %{},
       owners: %{},
       pending: %{},
       sessions: %{},
       next: 0,
       wires: %{},
       names: Encode.names(),
       clients: %{},
       background: %{},
       operator: %{},
       soon_probes: 0,
       derivations: %{},
       verdicts: %{},
       verdict_calls: %{},
       verdict_waiters: []
     }}
  end

  @impl true
  def handle_call({:label, label}, _from, state), do: {:reply, :ok, start_label(state, label)}

  def handle_call(:soon_probes, _from, state), do: {:reply, state.soon_probes, state}

  def handle_call({:verdict_count, profile}, _from, state),
    do: {:reply, Map.get(state.verdicts, profile, 0), state}

  def handle_call({:verdicts, profile, count}, from, state) do
    if Map.get(state.verdicts, profile, 0) >= count,
      do: {:reply, :ok, state},
      else: {:noreply, update_in(state.verdict_waiters, &[{profile, count, from} | &1])}
  end

  def handle_call(:collect, _from, state) do
    {sessions, claims} =
      state.sessions
      |> Map.values()
      |> Enum.map_reduce(%{}, fn session, claims ->
        {client, finished} = Encode.finish(session, state.clients)
        {finished, if(client, do: Map.update(claims, client, 1, &(&1 + 1)), else: claims)}
      end)

    recording = %{
      build: System.get_env("LASSO_DIFF_BUILD"),
      port: System.get_env("PORT"),
      labels: state.labels,
      sessions: Enum.group_by(sessions, & &1.label, &Map.delete(&1, :label)),
      unclaimed: unclaimed(state.clients, claims),
      background: sorted(state.background),
      operator: sorted(state.operator)
    }

    {:reply, recording, state}
  end

  @impl true
  def handle_info({:trace, _pid, :call, {ExUnit.Runner, :run_test, [_, test, _]}}, s),
    do: {:noreply, start_label(s, "#{inspect(test.module)} #{test.name}")}

  def handle_info({:trace, _pid, :return_from, @test_start, {_, test}}, s) do
    label = "#{inspect(test.module)} #{test.name}"
    {:noreply, %{s | labels: Map.put(s.labels, label, outcome(test.state))}}
  end

  def handle_info({:trace, pid, :call, {Lasso.RPC.RequestPipeline, :execute_owned, args}}, s) do
    case Map.get(s.stacks, pid, []) do
      [] -> {:noreply, open_session(s, pid, args)}
      [id | _] = stack -> {:noreply, %{s | stacks: Map.put(s.stacks, pid, [id | stack])}}
    end
  end

  def handle_info({:trace, pid, kind, @entry, _value}, s)
      when kind in [:return_from, :exception_from] do
    case Map.get(s.stacks, pid, []) do
      [_id] -> {:noreply, %{s | stacks: Map.delete(s.stacks, pid)}}
      [_id | stack] -> {:noreply, %{s | stacks: Map.put(s.stacks, pid, stack)}}
      [] -> {:noreply, s}
    end
  end

  # Trace messages from two processes reach the recorder in either order, so a child that has
  # already started its own session keeps it when its parent's spawn arrives, and what a child
  # did before that spawn arrived waits for it.
  def handle_info({:trace, parent, :spawn, child, _mfa}, s),
    do: {:noreply, owned(s, parent, &spawned(&1, &2, child))}

  def handle_info({:trace, pid, :exit, _reason}, s),
    do: {:noreply, %{s | owners: Map.delete(s.owners, pid), stacks: Map.delete(s.stacks, pid)}}

  def handle_info({:trace, pid, :call, {Lasso.RPC.PreparedRequest, :new, [_, wire]}}, s),
    do: {:noreply, owned(s, pid, &%{&1 | wires: Map.put(&1.wires, wire, &2)})}

  def handle_info({:trace, _pid, :call, {Lasso.RPC.Channel, :request, [channel | _]}}, s),
    do: {:noreply, %{s | names: Encode.channel(s.names, channel)}}

  def handle_info({:trace, _pid, :call, {Lasso.Providers.ProbeCoordinator, :probe_soon, _}}, s),
    do: {:noreply, %{s | soon_probes: s.soon_probes + 1}}

  def handle_info(
        {:trace, pid, :call, {Lasso.BlockSync.Registry, :put_head_lags, [scope, _lags]}},
        s
      ),
      do: {:noreply, put_in(s.verdict_calls[pid], scope.profile_id)}

  def handle_info({:trace, pid, :return_from, @verdict, _result}, s) do
    {profile, calls} = Map.pop(s.verdict_calls, pid)
    verdicts = Map.update(s.verdicts, profile, 1, &(&1 + 1))

    {ready, waiting} =
      Enum.split_with(s.verdict_waiters, fn {p, count, _from} ->
        Map.get(verdicts, p, 0) >= count
      end)

    for {_profile, _count, from} <- ready, do: GenServer.reply(from, :ok)
    {:noreply, %{s | verdicts: verdicts, verdict_calls: calls, verdict_waiters: waiting}}
  end

  def handle_info(
        {:trace, pid, :call, {Lasso.Providers.InstanceId, :derive, [_, config, _]}},
        s
      ),
      do: {:noreply, %{s | derivations: Map.put(s.derivations, pid, config)}}

  def handle_info({:trace, pid, :return_from, @instance, instance}, s) do
    {config, derivations} = Map.pop(s.derivations, pid)
    {:noreply, %{s | derivations: derivations, names: Encode.instance(s.names, instance, config)}}
  end

  # A counter is written only when its increment is positive.
  def handle_info(
        {:trace, _pid, :call, {Lasso.Observability.PrometheusMetrics, :counter, [_, _, 0]}},
        s
      ),
      do: {:noreply, s}

  def handle_info(
        {:trace, _pid, :call,
         {Lasso.Observability.PrometheusMetrics, :counter, [name, labels, increment]}},
        s
      ),
      do: {:noreply, operator(s, {:counter, name, labels, increment})}

  def handle_info(
        {:trace, _pid, :call,
         {Lasso.Observability.PrometheusMetrics, :histogram, [name, labels, _ms]}},
        s
      ),
      do: {:noreply, operator(s, {:histogram, name, labels})}

  def handle_info({:trace, _pid, :call, {Logger, :__do_log__, [level, message, _, _]}}, s),
    do: {:noreply, operator(s, {:log, level, message})}

  def handle_info({:upstream, name, urls}, s),
    do: {:noreply, %{s | names: Encode.upstream(s.names, name, urls)}}

  def handle_info({:clock_reading, values}, s),
    do: {:noreply, %{s | names: Encode.clock_reading(s.names, values)}}

  def handle_info({:profile, slug}, s),
    do: {:noreply, %{s | names: Encode.profile(s.names, slug)}}

  def handle_info({:arrival, name, transport, request, action}, s) do
    arrival = {name, transport, request["method"], request["params"], action}

    case Map.fetch(s.wires, request["id"]) do
      {:ok, id} ->
        {:noreply, update(s, id, &Encode.arrival(&1, arrival, s.names))}

      :error ->
        arrival = Encode.payload(arrival, s.names)

        {:noreply,
         %{s | background: Map.update(s.background, s.label, [arrival], &[arrival | &1])}}
    end
  end

  def handle_info({:client, id, ingress, method, params, target, stamp}, s) do
    s = %{s | names: Encode.client_id(s.names, id)}

    client = %{
      label: s.label,
      ingress: ingress,
      method: method,
      params: Encode.payload(params, s.names),
      target: Encode.payload(target, s.names),
      output: :none,
      stamp: stamp
    }

    client = Map.put(client, :index, s.clients |> Map.get(id, []) |> length())
    {:noreply, %{s | clients: Map.update(s.clients, id, [client], &(&1 ++ [client]))}}
  end

  # Tests reuse JSON-RPC ids, and a call whose caller left never gets a reply, so a reply pairs
  # only with an unanswered call of the running test.
  def handle_info({:received, id, output}, s) do
    calls = Map.get(s.clients, id, [])

    case Enum.split_while(calls, &(&1.output != :none or &1.label != s.label)) do
      {done, [call | rest]} ->
        names = subscribed(s.names, call.method, output)
        call = %{call | output: Encode.payload(output, names)}
        {:noreply, %{s | names: names, clients: Map.put(s.clients, id, done ++ [call | rest])}}

      {_done, []} ->
        {:noreply, s}
    end
  end

  def handle_info(_message, s), do: {:noreply, s}

  defp operator(s, event) do
    event = Encode.term(event, s.names)
    %{s | operator: Map.update(s.operator, s.label, [event], &[event | &1])}
  end

  defp sorted(by_label),
    do: Map.new(by_label, fn {label, events} -> {label, Enum.sort(events)} end)

  defp start_label(s, label),
    do: %{
      s
      | label: label,
        pending: %{},
        labels: Map.put_new(s.labels, label, :running),
        names: Encode.label(s.names)
    }

  defp outcome(nil), do: :passed
  defp outcome({:failed, _}), do: :failed
  defp outcome({:invalid, _}), do: :invalid
  defp outcome({:skipped, _}), do: :skipped
  defp outcome({:excluded, _}), do: :excluded

  defp open_session(s, pid, [_scope, _chain, method, params, opts]) do
    id = s.next
    session = Encode.session(s.label, method, params, opts, stamp(), s.names)

    %{
      own(s, pid, id)
      | stacks: Map.put(s.stacks, pid, [id]),
        sessions: Map.put(s.sessions, id, session),
        next: id + 1
    }
  end

  # A process's own trace messages arrive in order, so what it did before opening a session is
  # not part of it.
  defp own(s, pid, id),
    do: %{s | owners: Map.put(s.owners, pid, id), pending: Map.delete(s.pending, pid)}

  # Applies `record` to the session `pid` belongs to, or keeps it until a spawn says which.
  defp owned(s, pid, record) do
    case Map.fetch(s.owners, pid) do
      {:ok, id} -> record.(s, id)
      :error -> %{s | pending: Map.update(s.pending, pid, [record], &[record | &1])}
    end
  end

  defp spawned(s, _id, child) when is_map_key(s.owners, child), do: s

  defp spawned(s, id, child) do
    {waiting, pending} = Map.pop(s.pending, child, [])

    waiting
    |> Enum.reverse()
    |> Enum.reduce(%{s | owners: Map.put(s.owners, child, id), pending: pending}, & &1.(&2, id))
  end

  defp unclaimed(clients, claims) do
    for {id, calls} <- clients,
        call <- calls,
        Map.get(claims, {id, call.index}, 0) != 1,
        reduce: %{} do
      acc ->
        entry =
          {call.ingress, call.target, call.method, call.params, call.output,
           claims: Map.get(claims, {id, call.index}, 0)}

        Map.update(acc, call.label, [entry], &Enum.sort([entry | &1]))
    end
  end

  # A subscription id Lasso gives a client is named before anything carries it.
  defp subscribed(names, "eth_subscribe", %{"result" => id}), do: Encode.subscription(names, id)
  defp subscribed(names, _method, _output), do: names

  defp update(s, id, fun), do: %{s | sessions: Map.update!(s.sessions, id, fun)}
end
