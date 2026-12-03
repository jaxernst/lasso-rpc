defmodule Lasso.Test.Differential.Recorder do
  @moduledoc """
  Records what one build does with each client request, without touching its code.

  Erlang call tracing watches the request entry point, capacity leases, every observation
  writer, each step that commits an attempt to its request, each half-open admission a request
  gives back unused and the warning it logs when it skips a route whose chain identity is
  quarantined. A request session is the
  outermost `RequestPipeline.execute_owned/5` call in one process, whether a client or the
  system made it. The session owns that process from then until the process starts another session,
  and every process it spawns, so effects completed on a worker or by the caller after the
  pipeline returns stay with their request. Each session keeps one ledger, ordered by the
  runtime's strictly monotonic trace timestamps and kept as one stream per process: writer calls with their arguments, telemetry
  with measurements and metadata, lease grants, transfers and releases, and every physical
  arrival at a fake upstream with its parameters. Arrivals no request sent, such as probes and
  head polls, are kept per test. The test clients report what the caller actually received,
  and each client call is claimed by the session it started; calls no session claims are kept
  per test.

  Where the build has a request machine, each session also keeps a raw log apart from its
  ledger, for `Lasso.Test.Differential.Replay`, in trace order: each call of
  `LassoCore.Request.step/2` with the request it belongs to (its process and how many requests
  that process had open), the state and observation it was given and what it returned; each
  command the shell performs; each upstream send with its route; each capacity lease's release or transfer with its token; and
  each request's answer.

  Values are encoded when the event is handled, so a fake upstream's name, a profile and an
  instance are resolved while the fixture that owns them is alive.
  """
  use GenServer

  alias Lasso.Test.Differential.Encode

  @entry {Lasso.RPC.RequestPipeline, :execute_owned, 5}
  @wire {Lasso.RPC.PreparedRequest, :new, 2}
  @routes [{Lasso.RPC.Channel, :request, 3}]
  @test_start {ExUnit.Runner, :run_test, 3}
  @acquire {Lasso.Core.Transport.UpstreamAdmission, :acquire, 3}

  @writers [
    {Lasso.Core.Support.CircuitBreaker, :report_canonical, 3},
    {Lasso.Providers.ProbeCoordinator, :probe_soon, 2},
    {Lasso.RPC.AttemptProjection, :process, 3},
    {Lasso.RPC.ProviderKnowledge, :record_attempt, 5},
    {Lasso.RPC.ProviderKnowledge.ShadowAgreement, :observe, 5},
    {Lasso.RPC.ProviderKnowledge.ShadowAgreement, :record, 1},
    {Lasso.RPC.ProviderKnowledge.AppliedEffects, :record, 4},
    {Lasso.RPC.ProviderKnowledge.AppliedEffects, :record_exclusion, 2},
    {Lasso.Core.Support.CredentialHealth, :observe_success, 1},
    {Lasso.Core.Support.CredentialHealth, :observe_failure, 1},
    {Lasso.RPC.Selection.Exhaustion, :record, 3},
    {Lasso.RPC.Selection.Exhaustion, :log_failure, 3},
    {Lasso.RPC.RequestProjection, :record_and_enqueue, 7},
    {Lasso.Core.Transport.UpstreamAdmission, :transfer, 2},
    {Lasso.Core.Transport.UpstreamAdmission, :release, 2},
    {Lasso.RPC.Selection.SiblingLast, :mark, 4},
    {Lasso.RPC.ProviderKnowledge.Decision, :observe, 3},
    {Lasso.Core.Support.ClaimAudit, :census, 3},
    {Lasso.Core.Support.CircuitBreaker, :abandon_unclaimed, 2}
  ]

  # The warning a request logs when it skips a route whose chain identity is quarantined, which
  # it must log only after giving back the route's half-open admission.
  @identity_warning {Logger, :__do_log__, 4}
  @identity_message "HTTP provider chain identity rejected, skipping"

  # Private steps of the pipeline, traced locally.
  @steps [{Lasso.RPC.RequestPipeline, :commit_attempt_context, 4}]

  # Calls whose result the recording keeps, through `returned/2`.
  @returns [
    {Lasso.RPC.Selection.SiblingLast, :mark, 4},
    {Lasso.RPC.HeadPolicy, :accept, 3}
  ]

  @exhaustion_reads [
    :request_id,
    :opts,
    :chain_id,
    :method,
    :fallback_depth,
    :selection_start,
    :selection_latency_ms
  ]

  @telemetry {:telemetry, :execute, 3}
  @verdict {Lasso.BlockSync.Registry, :put_head_lags, 2}

  # Each upstream instance is named by the fixture whose URL it was derived from, so a port
  # another process holds, which changes the URL and the derived identifier, changes no name.
  @instance {Lasso.Providers.InstanceId, :derive, 3}

  # The request machine's entry point. A build without it records no steps; the replay checks
  # the steps of a build that has it.
  @machine {LassoCore.Request, :step, 2}

  # Where the shell performs each command the machine returned: effects before the last
  # command, and the last command itself.
  @performs [{Lasso.RPC.RequestPipeline, :effect, 2}, {Lasso.RPC.RequestPipeline, :perform, 2}]

  # Logs a request that ran out of time between entry and its first candidate, which only a
  # publication handoff wait reaches; it is compared whenever it runs.
  @optional [{Lasso.RPC.Selection.Exhaustion, :log_failure, 3}]

  @doc "Every traced function; a recording in which one never ran is not evidence."
  def trace_points,
    do:
      Enum.uniq(
        [
          @entry,
          @wire,
          @test_start,
          @acquire,
          @telemetry,
          @identity_warning | @routes ++ @writers
        ] ++
          @steps ++ @returns
      )

  @doc "Traced functions a recording must reach."
  def required_trace_points, do: trace_points() -- @optional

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
  def upstream(name, urls), do: cast({:upstream, name, urls, stamp()})

  @doc "Notes values a fixture read from its clock, in each form a recording may meet them."
  def clock_reading(values), do: cast({:clock_reading, values})

  @doc "Notes a profile a fixture created."
  def profile(slug), do: cast({:profile, slug})

  @doc """
  Notes one physical arrival at a fake upstream and what it was scripted to do, once every
  trace message the send produced has reached the recorder, so the arrival finds its request.
  """
  def arrival(name, transport, request, action) do
    stamp = stamp()

    if attached?() do
      ref = :erlang.trace_delivered(:all)

      receive do
        {:trace_delivered, :all, ^ref} -> :ok
      end
    end

    cast({:arrival, name, transport, request, action, stamp})
  end

  @doc "Notes a client request before it is sent."
  def client(id, ingress, method, params, target),
    do: cast({:client, self(), id, ingress, method, params, target, stamp()})

  @doc "Notes what the client received for a request."
  def received(id, output), do: cast({:received, id, output, stamp()})

  @doc "Records a value a test computed, compared in order within the test."
  def value(term), do: cast({:value, term})

  @doc "Counts a named fixture event in the running test, such as a slowed writer's delay passing."
  def note(name), do: cast({:note, name})

  @doc """
  Returns once `count` head-round verdicts have been stored for the profile, so a fixture
  reads after a known number of rounds rather than polling until one lands.
  """
  def verdicts(profile, count, timeout),
    do: GenServer.call(__MODULE__, {:verdicts, profile, count}, timeout)

  @doc "How many head-round verdicts the profile has stored so far, once every earlier one is counted."
  def verdict_count(profile) do
    ref = :erlang.trace_delivered(:all)

    receive do
      {:trace_delivered, :all, ^ref} -> :ok
    end

    GenServer.call(__MODULE__, {:verdict_count, profile}, :infinity)
  end

  @doc "How many soon probes Lasso has asked for so far, once every earlier call is counted."
  def soon_probes do
    ref = :erlang.trace_delivered(:all)

    receive do
      {:trace_delivered, :all, ^ref} -> :ok
    end

    GenServer.call(__MODULE__, :soon_probes, :infinity)
  end

  @doc "Whether this run records a trace."
  def attached?, do: Process.whereis(__MODULE__) != nil

  @doc "Waits until every trace message sent so far is handled and returns the recording."
  def collect do
    ref = :erlang.trace_delivered(:all)

    receive do
      {:trace_delivered, :all, ^ref} -> :ok
    end

    GenServer.call(__MODULE__, :collect, :infinity)
  end

  defp call(message) do
    if Process.whereis(__MODULE__), do: GenServer.call(__MODULE__, message, :infinity), else: :ok
  end

  defp cast(message) do
    if pid = Process.whereis(__MODULE__), do: send(pid, message)
    :ok
  end

  defp stamp, do: {System.monotonic_time(:nanosecond), System.unique_integer([:monotonic])}

  @impl true
  def init(_) do
    for {module, function, arity} <- [@verdict, @instance | trace_points()] do
      Code.ensure_loaded!(module)

      unless {function, arity} in module.module_info(:functions),
        do: raise("trace point #{inspect(module)}.#{function}/#{arity} does not exist")
    end

    :erlang.trace_pattern(@entry, [{:_, [], [{:return_trace}, {:exception_trace}]}], [:local])
    :erlang.trace_pattern(@test_start, [{:_, [], [{:return_trace}]}], [:local])
    :erlang.trace_pattern(@acquire, [{:_, [], [{:return_trace}]}], [:global])
    :erlang.trace_pattern(@verdict, [{:_, [], [{:return_trace}]}], [:global])
    :erlang.trace_pattern(@instance, [{:_, [], [{:return_trace}]}], [:local])

    for mfa <- [@wire | @routes ++ @writers], do: :erlang.trace_pattern(mfa, true, [:global])
    for mfa <- @steps, do: :erlang.trace_pattern(mfa, true, [:local])
    for mfa <- @returns, do: :erlang.trace_pattern(mfa, [{:_, [], [{:return_trace}]}], [:global])

    if machine?() do
      :erlang.trace_pattern(@machine, [{:_, [], [{:return_trace}]}], [:global])
      for mfa <- @performs, do: :erlang.trace_pattern(mfa, true, [:local])
    end

    :erlang.trace_pattern(@telemetry, [{[[:lasso | :_], :_, :_], [], []}], [:global])

    :erlang.trace_pattern(@identity_warning, [{[:_, @identity_message, :_, :_], [], []}], [
      :global
    ])

    :erlang.trace(:all, true, [
      :call,
      :procs,
      :strict_monotonic_timestamp,
      {:tracer, self()}
    ])

    :erlang.trace(self(), false, [:call, :procs])

    {:ok,
     %{
       label: nil,
       labels: %{},
       stacks: %{},
       owners: %{},
       sessions: %{},
       next: 0,
       wires: %{},
       leases: %{},
       names: Encode.names(),
       clients: %{},
       pending: %{},
       hits: Map.new(trace_points(), &{&1, 0}),
       values: %{},
       background: %{},
       notes: %{},
       derivations: %{},
       verdicts: %{},
       verdict_calls: %{},
       verdict_waiters: [],
       steps: %{},
       machine: %{}
     }}
  end

  @impl true
  def handle_call({:label, label}, _from, state), do: {:reply, :ok, start_label(state, label)}

  def handle_call(:soon_probes, _from, state),
    do:
      {:reply, Map.fetch!(state.hits, {Lasso.Providers.ProbeCoordinator, :probe_soon, 2}), state}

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
      values: Map.new(state.values, fn {label, values} -> {label, Enum.reverse(values)} end),
      background:
        Map.new(state.background, fn {label, arrivals} -> {label, Enum.sort(arrivals)} end),
      hits: state.hits,
      notes: state.notes,
      machine:
        Map.new(state.machine, fn {id, events} ->
          {id, {state.sessions[id].label, events |> Enum.sort() |> Enum.map(&elem(&1, 1))}}
        end)
    }

    {:reply, recording, state}
  end

  @impl true
  def handle_info({:trace_ts, _pid, :call, {ExUnit.Runner, :run_test, [_, test, _]} = mfa, _}, s),
    do: {:noreply, s |> hit(mfa) |> start_label("#{inspect(test.module)} #{test.name}")}

  def handle_info({:trace_ts, _pid, :return_from, {ExUnit.Runner, :run_test, 3}, {_, test}, _}, s) do
    label = "#{inspect(test.module)} #{test.name}"
    {:noreply, %{s | labels: Map.put(s.labels, label, outcome(test.state))}}
  end

  def handle_info(
        {:trace_ts, pid, :call, {Lasso.RPC.RequestPipeline, :execute_owned, args}, ts},
        s
      ) do
    s = hit(s, @entry)

    case Map.get(s.stacks, pid, []) do
      [] -> {:noreply, open_session(s, pid, args, ts)}
      [id | _] = stack -> {:noreply, %{s | stacks: Map.put(s.stacks, pid, [id | stack])}}
    end
  end

  def handle_info(
        {:trace_ts, pid, kind, {Lasso.RPC.RequestPipeline, :execute_owned, 5}, v, ts},
        s
      )
      when kind in [:return_from, :exception_from] do
    answer = {:answer, request(s, pid), answer_status(kind, v)}

    case Map.get(s.stacks, pid, []) do
      [id] ->
        s = s |> update(id, &Encode.answer(&1, kind, v, s.names)) |> log({:ok, id}, answer, ts)
        {:noreply, %{s | stacks: Map.delete(s.stacks, pid)}}

      [id | stack] ->
        {:noreply, %{log(s, {:ok, id}, answer, ts) | stacks: Map.put(s.stacks, pid, stack)}}

      [] ->
        {:noreply, s}
    end
  end

  # Trace messages from two processes reach the recorder in either order, so a child that has
  # already started its own session keeps it when its parent's spawn arrives, and what a child
  # did before that spawn arrived waits for it.
  def handle_info({:trace_ts, parent, :spawn, child, _mfa, _ts}, s),
    do: {:noreply, owned(s, parent, &spawned(&1, &2, parent, child))}

  def handle_info({:trace_ts, pid, :exit, _reason, _ts}, s),
    do: {:noreply, %{s | owners: Map.delete(s.owners, pid), stacks: Map.delete(s.stacks, pid)}}

  def handle_info(
        {:trace_ts, pid, :call, {Lasso.RPC.PreparedRequest, :new, [_, wire]} = mfa, _},
        s
      ) do
    s = hit(s, mfa)

    {:noreply, owned(s, pid, &%{&1 | wires: Map.put(&1.wires, wire, &2)})}
  end

  def handle_info(
        {:trace_ts, pid, :call, {Lasso.RPC.Channel, :request, [channel | _]} = mfa, ts},
        s
      ) do
    send = {:send, {channel.instance_id, channel.transport}}
    s = %{hit(s, mfa) | names: Encode.channel(s.names, channel)}
    {:noreply, owned(s, pid, &log(&1, {:ok, &2}, send, ts))}
  end

  def handle_info({:trace_ts, pid, :return_from, @acquire, {:ok, lease}, ts}, s) do
    {:noreply,
     owned(s, pid, fn s, id ->
       update(
         %{s | leases: Map.put(s.leases, lease.token, id)},
         id,
         &Encode.lease(&1, pid, lease, ts)
       )
     end)}
  end

  def handle_info({:trace_ts, pid, :return_from, @acquire, rejection, ts}, s) do
    names = s.names

    {:noreply,
     owned(
       s,
       pid,
       &update(&1, &2, fn session ->
         Encode.event(session, pid, {:acquire, rejection}, ts, names)
       end)
     )}
  end

  def handle_info(
        {:trace_ts, pid, :call, {Lasso.BlockSync.Registry, :put_head_lags, [scope, _lags]}, _},
        s
      ),
      do: {:noreply, put_in(s.verdict_calls[pid], scope.profile_id)}

  def handle_info({:trace_ts, pid, :return_from, @verdict, _result, _ts}, s) do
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
        {:trace_ts, pid, :call, {Lasso.Providers.InstanceId, :derive, [_, config, _]}, _},
        s
      ),
      do: {:noreply, %{s | derivations: Map.put(s.derivations, pid, config)}}

  def handle_info({:trace_ts, pid, :return_from, @instance, instance, _ts}, s) do
    {config, derivations} = Map.pop(s.derivations, pid)
    {:noreply, %{s | derivations: derivations, names: Encode.instance(s.names, instance, config)}}
  end

  def handle_info(
        {:trace_ts, pid, :call, {LassoCore.Request, :step, [state, observation]}, ts},
        s
      ),
      do: {:noreply, %{s | steps: Map.put(s.steps, pid, {state, observation, ts})}}

  def handle_info({:trace_ts, pid, :return_from, @machine, {next, commands}, _ts}, s) do
    {{state, observation, ts}, steps} = Map.pop!(s.steps, pid)
    step = {:step, request(s, pid), state, observation, next, commands}
    {:noreply, log(%{s | steps: steps}, Map.fetch(s.owners, pid), step, ts)}
  end

  def handle_info(
        {:trace_ts, pid, :call, {Lasso.RPC.RequestPipeline, f, [command, _shell]}, ts},
        s
      )
      when f in [:effect, :perform],
      do: {:noreply, log(s, Map.fetch(s.owners, pid), {:performed, request(s, pid), command}, ts)}

  def handle_info({:trace_ts, pid, :return_from, mfa, result, ts}, s) when mfa in @returns do
    names = s.names
    event = returned(mfa, result)

    {:noreply,
     owned(
       s,
       pid,
       &update(&1, &2, fn session -> Encode.event(session, pid, event, ts, names) end)
     )}
  end

  def handle_info({:trace_ts, pid, :call, {_module, _function, _args} = call, ts}, s) do
    {_module, _function, args} = mfa = view(call)
    s = s |> hit(call) |> note_channels(args)

    names = s.names

    called = fn s, id ->
      s |> update(id, &Encode.event(&1, pid, mfa, ts, names)) |> lease_end(id, call, ts)
    end

    case session_of(s, pid, mfa, args) do
      {:ok, id} -> {:noreply, called.(s, id)}
      :error -> {:noreply, owned(s, pid, called)}
    end
  end

  def handle_info({:upstream, name, urls, _stamp}, s),
    do: {:noreply, %{s | names: Encode.upstream(s.names, name, urls)}}

  def handle_info({:clock_reading, values}, s),
    do: {:noreply, %{s | names: Encode.clock_reading(s.names, values)}}

  def handle_info({:profile, slug}, s),
    do: {:noreply, %{s | names: Encode.profile(s.names, slug)}}

  def handle_info({:arrival, name, transport, request, action, stamp}, s) do
    case Map.fetch(s.wires, request["id"]) do
      {:ok, id} ->
        arrival = {:arrival, name, transport, request["method"], request["params"], action}
        {:noreply, update(s, id, &Encode.arrival(&1, arrival, stamp, s.names))}

      :error ->
        arrival =
          Encode.payload({name, transport, request["method"], request["params"], action}, s.names)

        {:noreply,
         %{s | background: Map.update(s.background, s.label, [arrival], &[arrival | &1])}}
    end
  end

  def handle_info({:client, pid, id, ingress, method, params, target, stamp}, s) do
    s = %{s | names: Encode.client_id(s.names, id)}

    client = %{
      label: s.label,
      pid: pid,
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
  def handle_info({:received, id, output, _stamp}, s) do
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

  def handle_info({:value, term}, s),
    do: {:noreply, %{s | values: Map.update(s.values, s.label, [term], &[term | &1])}}

  def handle_info({:note, name}, s),
    do:
      {:noreply,
       update_in(
         s.notes,
         &Map.update(&1, s.label, %{name => 1}, fn notes ->
           Map.update(notes, name, 1, fn n -> n + 1 end)
         end)
       )}

  def handle_info(_message, s), do: {:noreply, s}

  # A request is its process and how many requests that process had open when it ran.
  defp request(s, pid), do: {pid, length(Map.get(s.stacks, pid, []))}

  defp answer_status(:return_from, result) when is_tuple(result), do: elem(result, 0)
  defp answer_status(_kind, _value), do: :raised

  defp log(s, {:ok, id}, event, ts),
    do: %{s | machine: Map.update(s.machine, id, [{ts, event}], &[{ts, event} | &1])}

  defp log(s, :error, _event, _ts), do: s

  defp lease_end(s, id, {Lasso.Core.Transport.UpstreamAdmission, f, [lease | _]}, ts)
       when f in [:release, :transfer],
       do: log(s, {:ok, id}, {:lease_end, lease.token}, ts)

  defp lease_end(s, _id, _call, _ts), do: s

  defp machine?,
    do: Code.ensure_loaded?(LassoCore.Request) and function_exported?(LassoCore.Request, :step, 2)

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

  defp open_session(s, pid, [_scope, _chain, method, params, opts], ts) do
    id = s.next
    session = Encode.session(s.label, pid, method, params, opts, ts, s.names)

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

  defp spawned(s, id, parent, child) when is_map_key(s.owners, child),
    do: update(s, id, &Encode.worker(&1, parent, child))

  defp spawned(s, id, parent, child) do
    {waiting, pending} = Map.pop(s.pending, child, [])

    waiting
    |> Enum.reverse()
    |> Enum.reduce(
      %{s | owners: Map.put(s.owners, child, id), pending: pending}
      |> update(id, &Encode.worker(&1, parent, child)),
      & &1.(&2, id)
    )
  end

  # A lease belongs to the session that acquired it, whichever process releases it.
  defp session_of(s, _pid, {Lasso.Core.Transport.UpstreamAdmission, _, _}, [lease | _])
       when is_map_key(s.leases, lease.token),
       do: Map.fetch(s.leases, lease.token)

  defp session_of(s, pid, _mfa, _args), do: Map.fetch(s.owners, pid)

  # A writer handed the whole request context reads only these of its fields, so the recording
  # keeps those and the rest of the context may change shape without a difference.
  defp view({Lasso.RPC.ProviderKnowledge = m, :record_attempt = f, [channel, ctx | rest]}),
    do: {m, f, [channel, knowledge_reads(ctx) | rest]}

  defp view({Lasso.RPC.ProviderKnowledge.ShadowAgreement = m, f, [ctx | rest]}),
    do: {m, f, [Map.take(ctx, [:shadow_predictions]) | rest]}

  defp view({Lasso.RPC.Selection.Exhaustion = m, f, [ctx | rest]}),
    do: {m, f, [Map.take(ctx, @exhaustion_reads) | rest]}

  defp view({Lasso.RPC.Selection.SiblingLast = m, :mark = f, [ctx | rest]}),
    do: {m, f, [refused_groups(ctx) | rest]}

  defp view({Lasso.Core.Support.ClaimAudit = m, :census = f, [outcome, ctx, channel]}),
    do: {m, f, [outcome, Map.take(ctx, [:method]), channel]}

  # A build whose request machine commits the attempt hands the shell its outcome and qualified
  # projection; the recording names the route's instance as a build without the machine does.
  defp view(
         {Lasso.RPC.RequestPipeline = m, :commit_attempt_context = f,
          [_ctx, channel, %{fact: _} = outcome, _projection]}
       ),
       do: {m, f, [channel, channel.instance_id, outcome]}

  defp view({Lasso.RPC.RequestPipeline = m, :commit_attempt_context = f, [_ctx | rest]}),
    do: {m, f, rest}

  defp view({Lasso.Core.Support.CircuitBreaker = m, :abandon_unclaimed = f, [receipt, _pid]}),
    do: {m, f, [receipt.breaker_id, receipt.kind]}

  defp view({Logger, :__do_log__, [level, message, _location, _metadata]}),
    do: {Logger, :log, [level, message]}

  defp view(call), do: call

  defp returned({Lasso.RPC.Selection.SiblingLast = m, :mark = f, 4}, ctx),
    do: {:returned, m, f, refused_groups(ctx)}

  defp returned({Lasso.RPC.HeadPolicy = m, :accept = f, 3}, result),
    do: {:returned, m, f, {elem(result, 0), head_mode(elem(result, tuple_size(result) - 1))}}

  # Vendor groups a failed attempt marked as refused, which the context keeps in its own field
  # or in its decision state.
  defp refused_groups(%{request: %{refused_vendor_groups: groups}}), do: groups
  defp refused_groups(%{refused_vendor_groups: groups}), do: groups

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

  defp nonce(%{request: %{budget: budget}}), do: budget.execution_nonce
  defp nonce(ctx), do: ctx.execution_envelope.execution_nonce

  defp knowledge_reads(ctx) do
    ctx
    |> Map.take([:method, :params, :request_facts, :block_facts, :opts])
    |> Map.put(:execution_nonce, nonce(ctx))
  end

  defp note_channels(s, args),
    do: %{s | names: Encode.channels(s.names, args)}

  defp hit(s, {module, function, args}) when is_list(args),
    do: hit(s, {module, function, length(args)})

  defp hit(s, mfa), do: %{s | hits: Map.update(s.hits, mfa, 1, &(&1 + 1))}

  # A subscription id Lasso gives a client is named before anything carries it.
  defp subscribed(names, "eth_subscribe", %{"result" => id}), do: Encode.subscription(names, id)
  defp subscribed(names, _method, _output), do: names

  defp head_mode(%{head_policy: %{mode: "global"}}), do: :global
  defp head_mode(%{head_policy: %{}}), do: :local
  defp head_mode(_ctx), do: :none

  defp update(s, id, fun), do: %{s | sessions: Map.update!(s.sessions, id, fun)}
end
