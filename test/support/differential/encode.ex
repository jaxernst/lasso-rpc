defmodule Lasso.Test.Differential.Encode do
  @moduledoc """
  Encodes recorded values into terms two builds must agree on exactly.

  Every field is kept, with three kinds of value renamed rather than compared raw, because no
  two runs share them:

    * readings of a clock (`@clock_fields`, under an atom or a string key) are dropped, and
      retry advice Lasso computes from its own clock, such as how long until a request budget
      refills, is named `:clock_reading` above its floor of 1 ms, which an answer reaches only
      once that time has passed;
    * runtime counters (`@counter_fields`) and opaque runtime tokens (an Erlang term encoded
      in base64, as in attempt and wire identifiers) are named by the order the session first
      saw each value, so equal stays equal and different stays different;
    * identifiers a fixture creates are named by the fixture: a fake upstream by its name
      without the unique suffix the test gave it, its URLs and instances by that name, a
      profile by the order the test opened it in, and a reading of the fixture's own clock
      as `:fixture_clock`. An upstream's port is named with its URL wherever a value carries
      it as an origin, since a port another process holds moves the upstream to the next.

  Processes are named by their relation to the request: the requesting process, and each
  worker by its parent and the order the parent spawned it. A capacity lease is named by the
  order the session acquired it; the shard holding it is not part of it. Processes outside
  the request, such as a shared server, are all `:unrelated_process`. A port, or any other
  value with no encoding, fails the recording.

  A session's ledger keeps one stream per process, each in the order the runtime timestamped
  it, and the stream of physical arrivals at the fake upstreams. Each lease release also
  records how many of the session's arrivals came before it.
  """

  # A request's timeout is among them: a lookup made for a send gets the time the send has left.
  @clock_fields ~w(started_at_us deadline_us dispatched_at_ms dispatched_at_us
                   reserved_at_us latency_ms duration duration_ms duration_us
                   monotonic_time system_time received_at_ms completed_at_ms
                   observed_at_ms plug_start_time io_duration_us elapsed_us
                   end_to_end_latency_ms start_time upstream_end censoring_boundary_us
                   emitted_at_us selection_latency_ms selection_start upstream_start
                   selection_end lasso_overhead_ms upstream_latency_ms request_start_ms
                   captured_at_ms valid_through_ms budget_retry_at_ms request_budget_ms
                   remaining_ms block_age_ms timeout_ms original_timeout_ms expires_at_ms
                   rate_limit_expiry_ms rate_limit_observed_at_us age_ms lag_age_ms
                   failure_window_ms censoring_boundary_ms computed_at_ms
                   latest_observed_at_ms reference_observed_at_ms)a
  @clock_names @clock_fields ++ Enum.map(@clock_fields, &Atom.to_string/1)

  @decision_fields ~w(attempted_instance_transports phase_attempt_count retries
                      repeated_error_categories attempted_channels possible_broadcasts
                      budget_refusals budget_retry_at_ms non_budget_attempts
                      refused_vendor_groups terminal_reason request_dispatch_certainty
                      bypass_param_limits)a

  @counter_fields Map.merge(
                    %{
                      epoch: :epoch,
                      circuit_epoch: :epoch,
                      request_id: :request_id,
                      id: :id,
                      generation: :generation,
                      route_generation: :generation,
                      operation: :operation
                    },
                    %{"request_id" => :request_id, "route_generation" => :generation}
                  )

  # A runtime token is an Erlang term in URL-safe base64, or 32 lowercase hex digits standing
  # alone, as a request identifier is.
  @token ~r/g[0-9A-Za-z_-]{24,}|(?<![0-9A-Za-z])[0-9a-f]{32}(?![0-9A-Za-z])/

  # Errors whose retry advice Lasso computes from its own clock.
  @clock_advice [
    :upstream_request_budget_exhausted,
    "upstream_request_budget_exhausted",
    :transaction_providers_unavailable,
    "transaction_providers_unavailable"
  ]

  @release {Lasso.Core.Transport.UpstreamAdmission, :release}

  def names, do: %{ids: %{}, canonical: %{}, profiles: 0, clocks: []}

  @doc """
  Names values a fixture read from its clock, such as the timestamp of a block it serves, both
  as whole values and inside the raw bytes that carry them.
  """
  def clock_reading(names, values) do
    %{
      names
      | ids: Enum.reduce(values, names.ids, &Map.put(&2, &1, :fixture_clock)),
        clocks: Enum.uniq(Enum.filter(values, &is_binary/1) ++ names.clocks)
    }
  end

  @doc "Starts a test's own naming scope: profile ordinals, suffix collisions and fixture clock readings are per test."
  def label(names), do: %{names | canonical: %{}, profiles: 0, clocks: []}

  def upstream(names, raw, urls) do
    {canonical, names} = canonical(names, String.replace(raw, ~r/-\d{3,}$/, ""), raw)

    ids =
      urls
      |> Enum.reduce(names.ids, fn url, ids ->
        uri = URI.parse(url)

        ids
        |> Map.put(url, {:url, canonical})
        |> Map.put({String.to_existing_atom(uri.scheme), uri.host, uri.port}, {:url, canonical})
      end)
      |> Map.put(raw, {:upstream, canonical})

    %{names | ids: ids}
  end

  def profile(names, slug) do
    ordinal = names.profiles + 1
    %{names | profiles: ordinal, ids: Map.put(names.ids, slug, {:profile, ordinal})}
  end

  def channel(names, %{instance_id: instance, provider_id: provider})
      when is_binary(instance) and is_binary(provider) do
    case Map.fetch(names.ids, provider) do
      {:ok, {:upstream, canonical}} ->
        %{names | ids: Map.put(names.ids, instance, {:instance, canonical})}

      _ ->
        names
    end
  end

  def channel(names, _term), do: names

  @doc "Names an upstream instance by the fixture whose URL its configuration names."
  def instance(names, instance, %{url: url} = config) when is_binary(instance) do
    case Map.fetch(names.ids, url || Map.get(config, :ws_url)) do
      {:ok, {:url, canonical}} ->
        %{names | ids: Map.put_new(names.ids, instance, {:instance, canonical})}

      _other ->
        names
    end
  end

  def instance(names, _instance, _config), do: names

  @doc "Names every route instance a value carries beside its provider, at any depth."
  def channels(names, %{__struct__: _} = value), do: channels(names, Map.from_struct(value))

  def channels(names, value) when is_map(value),
    do: value |> Map.values() |> Enum.reduce(channel(names, value), &channels(&2, &1))

  def channels(names, [head | tail]), do: names |> channels(head) |> channels(tail)

  def channels(names, value) when is_tuple(value),
    do: value |> Tuple.to_list() |> Enum.reduce(names, &channels(&2, &1))

  def channels(names, _value), do: names

  defp canonical(names, base, raw) do
    case Map.fetch(names.canonical, base) do
      {:ok, ^raw} -> {base, names}
      {:ok, _other} -> canonical(names, base <> "'", raw)
      :error -> {base, %{names | canonical: Map.put(names.canonical, base, raw)}}
    end
  end

  def session(label, pid, method, params, opts, stamp, names) do
    session = %{
      label: label,
      client?: opts.request_origin == :client,
      jsonrpc_id: opts.jsonrpc_id,
      method: method,
      stamp: stamp,
      pids: %{pid => :requester},
      children: %{},
      refs: %{},
      ordinals: %{},
      leases: 0,
      ledger: [],
      answer: :unfinished,
      facts: %{}
    }

    {request, session} =
      encode({params, %{transport: opts.transport, strategy: opts.strategy}}, session, names)

    Map.put(session, :request, request)
  end

  def worker(session, parent, child) do
    parent = Map.fetch!(session.pids, parent)
    ordinal = Map.get(session.children, parent, 0) + 1

    %{
      session
      | children: Map.put(session.children, parent, ordinal),
        pids: Map.put(session.pids, child, {parent, ordinal})
    }
  end

  def lease(session, pid, lease, stamp) do
    ordinal = session.leases + 1
    refs = Map.put(session.refs, lease.token, {:lease, ordinal})
    entry = {stamp, actor(session, pid), {:lease, ordinal}}
    %{session | leases: ordinal, refs: refs, ledger: [entry | session.ledger]}
  end

  def event(session, pid, event, stamp, names) do
    {encoded, session} = encode(event, session, names)
    %{session | ledger: [{stamp, actor(session, pid), encoded} | session.ledger]}
  end

  def arrival(session, arrival, stamp, names) do
    {encoded, session} = encode(arrival, session, names)
    %{session | ledger: [{stamp, :upstreams, encoded} | session.ledger]}
  end

  defp actor(session, pid), do: Map.get(session.pids, pid, :unrelated_process)

  def answer(session, :return_from, {status, response, ctx}, names) do
    {encoded, session} = encode({status, response}, session, names)
    %{session | answer: encoded, facts: facts(ctx)}
  end

  def answer(session, :exception_from, {class, reason}, names) do
    {encoded, session} = encode({:raised, class, reason}, session, names)
    %{session | answer: encoded}
  end

  defp facts(ctx) when is_map(ctx) do
    %{
      head_policy: Map.get(ctx, :head_policy) != nil,
      claim: claim(Map.get(ctx, :claim_audit)),
      classified_by: ctx |> budget() |> classified_by()
    }
  end

  defp facts(_ctx), do: %{}

  # The budget sits in the context's own field in base and in its decision state in the branch.
  defp budget(%{request: %{budget: budget}}), do: budget
  defp budget(ctx), do: Map.get(ctx, :execution_envelope, %{})

  defp claim(%{status: status, outcome: outcome}), do: {status, outcome}
  defp claim(_state), do: nil

  defp classified_by(%{classified_by: classified_by}), do: classified_by
  defp classified_by(_envelope), do: nil

  @doc "The finished record of a session, joined with the client call that made it."
  def finish(session, clients) do
    client = client(session, clients)
    ledger = Enum.sort(session.ledger)
    arrivals = for {stamp, :upstreams, _} <- ledger, do: stamp

    streams =
      ledger
      |> Enum.map(fn {stamp, actor, event} -> {actor, ordered(event, stamp, arrivals)} end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    %{
      label: session.label,
      identity: identity(session, client),
      received: if(client, do: client.output, else: :not_a_client_call),
      answer: session.answer,
      ledger: streams,
      facts: session.facts
    }
  end

  defp ordered({module, :release, _args} = event, stamp, arrivals)
       when {module, :release} == @release,
       do: {event, arrivals_before: Enum.count(arrivals, &(&1 < stamp))}

  defp ordered(event, _stamp, _arrivals), do: event

  defp client(%{jsonrpc_id: nil}, _clients), do: nil

  defp client(session, clients) do
    clients
    |> Map.get(session.jsonrpc_id, [])
    |> Enum.filter(&(&1.label == session.label and &1.method == session.method))
    |> Enum.min_by(&abs(elem(&1.stamp, 0) - elem(session.stamp, 0)), fn -> nil end)
  end

  defp identity(session, nil), do: {:direct, session.method, session.request}

  defp identity(session, client),
    do: {client.ingress, client.target, session.method, session.request}

  @doc "Encodes a value outside any session."
  def term(value, names) do
    {encoded, _session} = encode(value, %{pids: %{}, refs: %{}, ordinals: %{}}, names)
    encoded
  end

  defp encode(value, session, names) when is_binary(value) do
    case Map.fetch(names.ids, value) do
      {:ok, name} -> {name, session}
      :error -> value |> fixture_clocks(names.clocks) |> tokens(session)
    end
  end

  defp encode(value, session, names) when is_integer(value) and is_map_key(names.ids, value),
    do: {Map.fetch!(names.ids, value), session}

  defp encode(value, session, _names)
       when is_atom(value) or is_number(value) or is_bitstring(value),
       do: {value, session}

  defp encode({_, _, _} = value, session, names) when is_map_key(names.ids, value),
    do: {Map.fetch!(names.ids, value), session}

  # A head scope lists its instances and observers sorted by identifier. Identifiers hash the
  # fixtures' URLs, so a sorted list is encoded as the set of its names; one out of order is
  # kept as it is.
  defp encode(
         {tag, profile, chain, instances, observers, block_ms, fresh_ms, window_ms},
         session,
         names
       )
       when tag in [:head_scope, :head_snapshot_scope] and is_tuple(instances) and
              is_tuple(observers) do
    {[profile, chain, block_ms, fresh_ms, window_ms], session} =
      encode([profile, chain, block_ms, fresh_ms, window_ms], session, names)

    {instances, session} = id_set(Tuple.to_list(instances), session, names)
    {observers, session} = id_set(Tuple.to_list(observers), session, names)
    {{tag, profile, chain, instances, observers, block_ms, fresh_ms, window_ms}, session}
  end

  defp encode(%Lasso.Core.Transport.UpstreamAdmission.Lease{token: token}, session, names),
    do: encode(token, session, names)

  # A fixture's origin, as in a prepared request: its port is named by the upstream, as its URL
  # is, since a port another process holds moves the upstream to the next one.
  defp encode(%{scheme: scheme, host: host, port: port} = value, session, names)
       when is_map_key(names.ids, {scheme, host, port}) do
    {encoded, session} = encode(Map.delete(value, :port), session, names)
    {put_field(encoded, :port, Map.fetch!(names.ids, {scheme, host, port})), session}
  end

  defp encode(value, session, _names) when is_pid(value),
    do: {Map.get(session.pids, value, :unrelated_process), session}

  defp encode(value, session, _names) when is_reference(value) do
    case Map.fetch(session.refs, value) do
      {:ok, name} ->
        {name, session}

      :error ->
        name = {:ref, map_size(session.refs) + 1}
        {name, %{session | refs: Map.put(session.refs, value, name)}}
    end
  end

  defp encode(value, session, _names) when is_function(value) do
    info = Function.info(value)

    case info[:type] do
      :external -> {{:fun, info[:module], info[:name], info[:arity]}, session}
      :local -> {{:fun, info[:module], info[:arity]}, session}
    end
  end

  defp encode(value, session, names) when is_list(value),
    do: encode_list(value, session, names, [])

  defp encode(value, session, names) when is_tuple(value) do
    {items, session} = encode(Tuple.to_list(value), session, names)
    {List.to_tuple(items), session}
  end

  defp encode(%Lasso.RPC.RequestContext{} = ctx, session, names) do
    {fields, session} = encode(context_record(ctx), session, names)
    {{:struct, Lasso.RPC.RequestContext, fields}, session}
  end

  defp encode(%{__struct__: module} = value, session, names) when is_atom(module) do
    {fields, session} = encode(Map.from_struct(value), session, names)
    {{:struct, module, fields}, session}
  end

  defp encode({reason, retry_after_ms}, session, _names)
       when reason in @clock_advice and is_integer(retry_after_ms) and retry_after_ms > 1,
       do: {{reason, :clock_reading}, session}

  defp encode(value, session, names) when is_map(value) do
    value
    |> retry_advice()
    |> Enum.reject(fn {key, _} -> key in @clock_names end)
    |> Enum.sort()
    |> Enum.reduce({%{}, session}, fn {key, item}, {map, session} ->
      {encoded_key, session} = encode(key, session, names)
      {item, session} = field(key, item, session, names)
      {Map.put(map, encoded_key, item), session}
    end)
  end

  defp encode(value, _session, _names),
    do: raise(ArgumentError, "the differential cannot encode #{inspect(value)}")

  # An error's message states its advice in whole seconds.
  defp retry_advice(%{message: message, data: %{reason: reason, retry_after_ms: ms}} = map)
       when reason in @clock_advice and is_integer(ms) and ms > 1,
       do: %{map | message: advised_in(message)}

  defp retry_advice(
         %{"message" => message, "data" => %{"reason" => reason, "retry_after_ms" => ms}} = map
       )
       when reason in @clock_advice and is_integer(ms) and ms > 1,
       do: %{map | "message" => advised_in(message)}

  defp retry_advice(%{reason: reason, retry_after_ms: ms} = map)
       when reason in @clock_advice and is_integer(ms) and ms > 1,
       do: %{map | retry_after_ms: :clock_reading}

  defp retry_advice(%{"reason" => reason, "retry_after_ms" => ms} = map)
       when reason in @clock_advice and is_integer(ms) and ms > 1,
       do: %{map | "retry_after_ms" => :clock_reading}

  defp retry_advice(map), do: map

  defp id_set(ids, session, names) do
    {encoded, session} = encode(ids, session, names)

    if ids == Enum.sort(ids),
      do: {{:sorted_ids, Enum.sort(encoded)}, session},
      else: {List.to_tuple(encoded), session}
  end

  # A request context keeps what its attempts established either in fields of its own beside an
  # envelope holding its budget, or in one decision record holding both. It is encoded as the
  # record, whose budget carries neither the request's identifier nor its start, which the
  # context states once. A context's lease ledger is left out: a build may keep none, and every
  # lease it holds is recorded as its own grant, transfer and release.
  defp context_record(ctx),
    do: ctx |> Map.from_struct() |> Map.delete(:leases) |> decision_record()

  defp decision_record(%{request: %{budget: budget} = request} = fields),
    do: %{fields | request: %{request | budget: budget_record(budget)}}

  defp decision_record(%{execution_envelope: envelope} = fields) do
    fields
    |> Map.drop([:execution_envelope | @decision_fields])
    |> Map.put(:request, decision_fields(fields, envelope))
  end

  defp decision_record(fields), do: fields

  # A context with no budget yet has no decision record; its own fields then hold their initial
  # values unless something wrote to them, which the recording keeps.
  defp decision_fields(fields, nil) do
    state = Map.take(fields, @decision_fields)
    if state == initial_decision_fields(), do: nil, else: state
  end

  defp decision_fields(fields, envelope),
    do: fields |> Map.take(@decision_fields) |> Map.put(:budget, budget_record(envelope))

  defp initial_decision_fields,
    do: Lasso.RPC.RequestContext |> struct() |> Map.take(@decision_fields)

  defp budget_record(%{dispatched_channels: channels} = budget) do
    budget
    |> Map.drop([:__struct__, :request_id, :started_at_us])
    |> Map.put(:dispatched_channels, channels |> Enum.to_list() |> Enum.sort())
  end

  defp budget_record(budget), do: budget

  defp put_field({:struct, module, fields}, key, value),
    do: {:struct, module, Map.put(fields, key, value)}

  defp put_field(fields, key, value), do: Map.put(fields, key, value)

  defp advised_in(message),
    do: Regex.replace(~r/Retry after \d+s\./, message, "Retry after <clock reading>.")

  defp field(key, value, session, names)
       when is_map_key(@counter_fields, key) and (is_integer(value) or is_binary(value)),
       do: ordinal(Map.fetch!(@counter_fields, key), value, session, names)

  # A transport answers `{:ok | :error, value, io_latency_ms}`; the latency is a clock reading.
  defp field(:result, {status, value, latency_ms}, session, names)
       when status in [:ok, :error] and is_integer(latency_ms) do
    {value, session} = encode(value, session, names)
    {{status, value, :io_latency_ms}, session}
  end

  defp field(_key, value, session, names), do: encode(value, session, names)

  defp ordinal(domain, value, session, names) do
    with :error <- Map.fetch(names.ids, value),
         :error <- Map.fetch(session.ordinals, {domain, value}) do
      name = {domain, Enum.count(session.ordinals, fn {{d, _}, _} -> d == domain end) + 1}
      {name, %{session | ordinals: Map.put(session.ordinals, {domain, value}, name)}}
    else
      {:ok, name} -> {name, session}
    end
  end

  defp fixture_clocks(value, []), do: value
  defp fixture_clocks(value, clocks), do: String.replace(value, clocks, "<fixture clock>")

  defp tokens(value, session) do
    if String.valid?(value) and Regex.match?(@token, value) do
      {parts, session} =
        @token
        |> Regex.split(value, include_captures: true)
        |> Enum.map_reduce(session, fn part, session ->
          if Regex.match?(@token, part) do
            {{:token, n}, session} = ordinal(:token, part, session, %{ids: %{}})
            {"<token #{n}>", session}
          else
            {part, session}
          end
        end)

      {Enum.join(parts), session}
    else
      {value, session}
    end
  end

  defp encode_list([], session, _names, acc), do: {Enum.reverse(acc), session}

  defp encode_list([{key, _} | rest], session, names, acc) when key in @clock_names,
    do: encode_list(rest, session, names, acc)

  defp encode_list([{key, value} | rest], session, names, acc)
       when is_map_key(@counter_fields, key) do
    {value, session} = field(key, value, session, names)
    encode_list(rest, session, names, [{key, value} | acc])
  end

  defp encode_list([item | rest], session, names, acc) do
    {item, session} = encode(item, session, names)
    encode_list(rest, session, names, [item | acc])
  end

  defp encode_list(tail, session, names, acc) do
    {tail, session} = encode(tail, session, names)
    {Enum.reverse(acc) ++ tail, session}
  end
end
