defmodule Lasso.Test.Differential.Encode do
  @moduledoc """
  Encodes recorded values into terms two builds must agree on exactly.

  Every field is kept. A value is read in one of two scopes:

    * Payloads, which carry what a caller or an upstream sent or received: request parameters,
      results, response bytes (decoded when they are JSON), error data, arrivals at the fake
      upstreams and what a client received. A payload is compared as it is, except at the
      positions Lasso writes: the id of a JSON-RPC message and the request identifier in an
      error's data are named by the order the session first saw them, the metadata Lasso adds
      for a client is read as its own, and the retry advice Lasso computes from its own clock
      for the errors in `@clock_advice` is named `:clock_reading` above its floor of 1 ms, with
      the whole seconds its message states.
    * Lasso's own records: the metadata it adds for a client, metric labels and log messages.
      Here readings of a clock (`@clock_fields`) are dropped, and runtime counters
      (`@counter_fields`) and opaque runtime tokens (an Erlang term encoded in base64, or 32
      lowercase hex digits standing alone, as a request identifier is) are named by the order
      they were first seen, so equal stays equal and different stays different.

  In both scopes, identifiers a fixture creates are named by the fixture: a fake upstream by
  its name without the unique suffix the test gave it, its URLs and instances by that name, a
  profile by the order the test opened it in, and a reading of the fixture's own clock as
  `:fixture_clock`. An upstream's port is named with its URL wherever a value carries it as an
  origin, since a port another process holds moves the upstream to the next. A value with no
  encoding fails the recording.
  """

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
                   latest_observed_at_ms reference_observed_at_ms spread)a
  @clock_names @clock_fields ++ Enum.map(@clock_fields, &Atom.to_string/1)

  @counter_fields Map.merge(
                    %{
                      epoch: :epoch,
                      circuit_epoch: :epoch,
                      request_id: :request_id,
                      id: :id,
                      client_id: :wire_id,
                      generation: :generation,
                      route_generation: :generation,
                      operation: :operation,
                      token: :admission_token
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

  # Fields of Lasso's structures that hold a payload.
  @payload_fields [:raw_bytes, :result, :params, :body, :data, :error_data, :original_params] ++
                    ~w(result params body data)

  def names, do: %{ids: %{}, canonical: %{}, profiles: 0, clocks: [], scope: :internal}

  @doc "Encodes a payload outside any session, as a client's request or what it received."
  def payload(value, names), do: term(value, %{names | scope: :payload})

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

  @doc "Starts a test's own naming scope: profile ordinals, suffix collisions, fixture clock readings, client ids and subscriptions are per test."
  def label(names) do
    ids =
      Map.reject(names.ids, fn {_value, name} ->
        name in [:fixture_clock, :client_id] or match?({:subscription, _}, name)
      end)

    %{names | ids: ids, canonical: %{}, profiles: 0, clocks: []}
  end

  @doc """
  Names the JSON-RPC id a test's client chose. The harness numbers repeats of one request, and
  concurrent repeats may take their numbers in either order, so every client id is one name.
  """
  def client_id(names, id) when is_binary(id),
    do: %{names | ids: Map.put(names.ids, id, :client_id)}

  def client_id(names, _id), do: names

  @doc "Names a subscription Lasso gave a client by the order the test received it."
  def subscription(names, id) when is_binary(id) do
    count = Enum.count(names.ids, fn {_value, name} -> match?({:subscription, _}, name) end)
    %{names | ids: Map.put_new(names.ids, id, {:subscription, count + 1})}
  end

  def subscription(names, _id), do: names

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

  def session(label, method, params, opts, stamp, names) do
    session = %{
      label: label,
      origin: opts.request_origin,
      tag: tag(opts.request_id),
      jsonrpc_id: opts.jsonrpc_id,
      method: method,
      stamp: stamp,
      refs: %{},
      ordinals: %{},
      sends: []
    }

    {params, session} = encode(params, session, %{names | scope: :payload})

    {options, session} =
      encode(%{transport: opts.transport, strategy: opts.strategy}, session, names)

    Map.put(session, :request, {params, options})
  end

  # A system request names its kind before a colon in its identifier, as a head poll does.
  defp tag(request_id) when is_binary(request_id) do
    case String.split(request_id, ":", parts: 2) do
      [tag, _unique] -> tag
      _plain -> nil
    end
  end

  defp tag(_request_id), do: nil

  def arrival(session, arrival, names) do
    {encoded, session} = encode(arrival, session, %{names | scope: :payload})
    %{session | sends: [encoded | session.sends]}
  end

  @doc """
  The finished record of a session, joined with the client call that made it, and that call's
  key, `{jsonrpc_id, index}`, when there is one. Each upstream's arrivals keep the order that
  upstream saw them in.
  """
  def finish(session, clients) do
    client = client(session, clients)

    {client && {session.jsonrpc_id, client.index},
     %{
       label: session.label,
       identity: identity(session, client),
       received: if(client, do: client.output, else: :not_a_client_call),
       sends: session.sends |> Enum.reverse() |> Enum.group_by(&elem(&1, 0))
     }}
  end

  defp client(%{jsonrpc_id: nil}, _clients), do: nil
  defp client(%{origin: origin}, _clients) when origin != :client, do: nil

  defp client(session, clients) do
    clients
    |> Map.get(session.jsonrpc_id, [])
    |> Enum.filter(&(&1.label == session.label and &1.method == session.method))
    |> Enum.min_by(&abs(&1.stamp - session.stamp), fn -> nil end)
  end

  defp identity(%{origin: :client} = session, nil),
    do: {:direct, session.method, session.request}

  defp identity(session, nil), do: {session.origin, session.tag, session.method, session.request}

  defp identity(session, client),
    do: {client.ingress, client.target, session.method, session.request}

  @doc "Encodes a value outside any session."
  def term(value, names) do
    {encoded, _session} = encode(value, %{refs: %{}, ordinals: %{}}, names)
    encoded
  end

  defp encode(value, session, names) when is_binary(value) do
    case {Map.fetch(names.ids, value), names.scope} do
      {{:ok, name}, _scope} -> {name, session}
      {:error, :internal} -> value |> fixture_clocks(names.clocks) |> tokens(session)
      {:error, :payload} -> {fixture_clocks(value, names.clocks), session}
    end
  end

  defp encode(value, session, names) when is_integer(value) and is_map_key(names.ids, value),
    do: {Map.fetch!(names.ids, value), session}

  defp encode(value, session, _names)
       when is_atom(value) or is_number(value) or is_bitstring(value),
       do: {value, session}

  defp encode({_, _, _} = value, session, names) when is_map_key(names.ids, value),
    do: {Map.fetch!(names.ids, value), session}

  # A fixture's origin, as in a prepared request: its port is named by the upstream, as its URL
  # is, since a port another process holds moves the upstream to the next one.
  defp encode(%{scheme: scheme, host: host, port: port} = value, session, names)
       when is_map_key(names.ids, {scheme, host, port}) do
    {encoded, session} = encode(Map.delete(value, :port), session, names)
    {put_field(encoded, :port, Map.fetch!(names.ids, {scheme, host, port})), session}
  end

  defp encode(value, session, _names) when is_pid(value), do: {:process, session}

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

  # A struct is Lasso's own record wherever it sits; its payload fields switch back.
  defp encode(%{__struct__: module} = value, session, names) when is_atom(module) do
    {fields, session} = encode(Map.from_struct(value), session, %{names | scope: :internal})
    {{:struct, module, fields}, session}
  end

  defp encode(value, session, %{scope: :payload} = names) when is_map(value) do
    envelope? = is_map_key(value, "jsonrpc")

    value
    |> error_data()
    |> Enum.sort()
    |> Enum.reduce({%{}, session}, fn {key, item}, {map, session} ->
      {encoded_key, session} = encode(key, session, names)
      {item, session} = payload_field(key, item, envelope?, session, names)
      {Map.put(map, encoded_key, item), session}
    end)
  end

  defp encode(value, session, names) when is_map(value) do
    envelope? = is_map_key(value, "jsonrpc")

    value
    |> error_data()
    |> Enum.reject(fn {key, _} -> key in @clock_names end)
    |> Enum.sort()
    |> Enum.reduce({%{}, session}, fn {key, item}, {map, session} ->
      {encoded_key, session} = encode(key, session, names)

      {item, session} =
        if envelope? and key == "id",
          do: wire_id(item, session, names),
          else: field(key, item, session, names)

      {Map.put(map, encoded_key, item), session}
    end)
  end

  defp encode(value, _session, _names),
    do: raise(ArgumentError, "the differential cannot encode #{inspect(value)}")

  # An error Lasso made states its clock-computed advice in its data and, in whole seconds, in
  # its message; its data names the request it answered.
  defp error_data(%{message: message, data: %{} = data} = map),
    do: %{map | message: advised_in(message, data), data: advice(data)}

  defp error_data(%{"message" => message, "data" => %{} = data} = map),
    do: %{map | "message" => advised_in(message, data), "data" => advice(data)}

  defp error_data(map), do: map

  defp advice(%{reason: reason, retry_after_ms: ms} = data)
       when reason in @clock_advice and is_integer(ms) and ms > 1,
       do: %{data | retry_after_ms: :clock_reading}

  defp advice(%{"reason" => reason, "retry_after_ms" => ms} = data)
       when reason in @clock_advice and is_integer(ms) and ms > 1,
       do: %{data | "retry_after_ms" => :clock_reading}

  defp advice(data), do: data

  defp advised_in(message, %{reason: reason, retry_after_ms: ms})
       when reason in @clock_advice and is_integer(ms) and ms > 1 and is_binary(message),
       do: advised_in(message)

  defp advised_in(message, %{"reason" => reason, "retry_after_ms" => ms})
       when reason in @clock_advice and is_integer(ms) and ms > 1 and is_binary(message),
       do: advised_in(message)

  defp advised_in(message, _data), do: message

  defp put_field({:struct, module, fields}, key, value),
    do: {:struct, module, Map.put(fields, key, value)}

  defp put_field(fields, key, value), do: Map.put(fields, key, value)

  defp advised_in(message),
    do: Regex.replace(~r/Retry after \d+s\./, message, "Retry after <clock reading>.")

  defp field(key, value, session, names)
       when is_map_key(@counter_fields, key) and (is_integer(value) or is_binary(value)),
       do: ordinal(Map.fetch!(@counter_fields, key), value, session, names)

  defp field(key, bytes, session, names)
       when key in [:raw_bytes, :raw_response] and is_binary(bytes),
       do: payload_bytes(bytes, session, names)

  defp field(key, value, session, names) when key in @payload_fields,
    do: encode(value, session, %{names | scope: :payload})

  defp field(_key, value, session, names), do: encode(value, session, names)

  # Lasso names the request it answered in an error's data, and the id of each JSON-RPC message
  # it sends upstream; a client's own id is named by the client.
  defp payload_field(key, value, _envelope?, session, names)
       when key in [:request_id, "request_id"] and is_binary(value),
       do: ordinal(:request_id, value, session, names)

  # The metadata Lasso adds to a response for a client is its own record, with its clocks.
  defp payload_field("lasso_meta", value, _envelope?, session, names),
    do: encode(value, session, %{names | scope: :internal})

  defp payload_field("id", value, true, session, names), do: wire_id(value, session, names)

  defp payload_field(key, bytes, _envelope?, session, names)
       when key in [:raw_bytes, :raw_response] and is_binary(bytes),
       do: payload_bytes(bytes, session, names)

  defp payload_field(_key, value, _envelope?, session, names), do: encode(value, session, names)

  defp wire_id(id, session, names) when is_binary(id) or is_integer(id),
    do: ordinal(:wire_id, id, session, names)

  defp wire_id(id, session, names), do: encode(id, session, names)

  # Response bytes are compared as the JSON they carry, when they carry JSON.
  defp payload_bytes(bytes, session, names) do
    case Jason.decode(bytes) do
      {:ok, decoded} ->
        {decoded, session} = encode(decoded, session, %{names | scope: :payload})
        {{:json, decoded}, session}

      {:error, _} ->
        encode(bytes, session, %{names | scope: :payload})
    end
  end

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

  defp encode_list([{key, _} | rest], %{} = session, %{scope: :internal} = names, acc)
       when key in @clock_names,
       do: encode_list(rest, session, names, acc)

  defp encode_list([{key, value} | rest], session, %{scope: :internal} = names, acc)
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
