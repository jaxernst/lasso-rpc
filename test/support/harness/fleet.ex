defmodule Lasso.Test.Harness.Fleet do
  @moduledoc """
  Real loopback HTTP/WS upstreams with per-method action queues and an owned ledger.

  `drain/1` acknowledges all requests recorded before its reply; it does not wait
  for held responses or predict future sends. Retire the tenant before `stop/1`.
  Owner death stops the listener as failure cleanup.
  """
  use GenServer

  @doc "Starts one owned HTTP/WS upstream on loopback."
  def start!(owner, name, opts \\ []) do
    {:ok, pid} = GenServer.start(__MODULE__, {owner, name, opts})
    GenServer.call(pid, :endpoint)
  end

  def stop(f), do: GenServer.stop(f.pid)

  def suspend_listener(f), do: GenServer.call(f.pid, :suspend_listener)
  def resume_listener(f), do: GenServer.call(f.pid, :resume_listener)

  @doc """
  Closes the open connections, which `suspend_listener/1` leaves to be reused. Each is ended the
  way an idle server ends one, and this returns once the client has closed its side too, so no
  request can be sent on it. Call it while no request is in flight.
  """
  def close_connections(f) do
    for pid <- GenServer.call(f.pid, :connections) do
      monitor = Process.monitor(pid)
      :ok = :sys.terminate(pid, :shutdown)

      receive do
        {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
      end
    end

    :ok
  end

  def script(f, method, calls, fallback \\ :default),
    do: GenServer.call(f.pid, {:script, method, calls, fallback})

  def release(f, token, action), do: GenServer.call(f.pid, {:release, token, action})

  @doc """
  Delays every later answer by `delay_ms`. Upstreams a head round asks together then answer in
  a fixed order, and their latencies stay apart, so neither which answer is newest nor which
  upstream is fastest follows the scheduler.
  """
  def pace(f, delay_ms), do: GenServer.call(f.pid, {:pace, delay_ms})

  def notify(%{connection: pid, action: {:answer, subscription}}, result),
    do: send(pid, {:fixture_notification, subscription, result})

  def drain(f), do: GenServer.call(f.pid, :drain)

  def request(fleet, transport, request),
    do: GenServer.call(fleet, {:request, transport, request})

  def connection_event(fleet, method), do: GenServer.call(fleet, {:connection_event, method})

  @doc "The current time as a block's timestamp quantity, named by a recording rather than compared."
  def block_timestamp do
    seconds = System.system_time(:second)
    hex = Integer.to_string(seconds, 16)

    Lasso.Test.Differential.Recorder.clock_reading([
      seconds,
      seconds * 1_000,
      "0x" <> hex,
      "0x" <> String.downcase(hex)
    ])

    "0x" <> hex
  end

  @impl true
  def init({owner, name, opts}) do
    ref = {__MODULE__, make_ref()}

    {:ok, _, path} = listen(ref)
    authority = "127.0.0.1:#{:ranch.get_port(ref)}#{path}"

    endpoint = %{
      pid: self(),
      name: name,
      url: "http://#{authority}",
      ws_url: "ws://#{authority}/ws"
    }

    Lasso.Test.Differential.Recorder.upstream(name, [endpoint.url, endpoint.ws_url])

    {:ok,
     %{
       owner: owner,
       monitor: Process.monitor(owner),
       ref: ref,
       endpoint: endpoint,
       name: name,
       scripts: %{},
       calls: [],
       record_calls?: Keyword.get(opts, :record_calls?, true),
       holds: %{},
       delay_ms: 0
     }}
  end

  defp listen(ref) do
    {ports, path} = address()
    dispatch = :cowboy_router.compile([{:_, [{:_, __MODULE__.Wire, self()}]}])

    ports
    |> Enum.reduce_while({:error, :eaddrinuse}, fn port, _ ->
      options = %{socket_opts: [ip: {127, 0, 0, 1}, port: port]}

      case :cowboy.start_clear(ref, options, %{env: %{dispatch: dispatch}}) do
        {:error, :eaddrinuse} = busy -> {:cont, busy}
        started -> {:halt, started}
      end
    end)
    |> case do
      {:ok, listener} -> {:ok, listener, path}
      error -> error
    end
  end

  # Under the trace differential every run must see the same URLs, so upstreams take ports in
  # turn from the block the run was given instead of port 0. Each test starts at its own
  # offset, so a test that starts more or fewer upstreams leaves the ports of the tests after
  # it alone. A port another process holds is skipped for the next one; the path keeps the
  # upstream's draw, and the recording names the port by the upstream, so a skip changes
  # nothing two runs compare. Ports repeat across tests, so the path names the test and
  # upstream: the node keys breaker and learned state by URL, and a later test must not
  # inherit an earlier one's.
  defp address do
    case System.get_env("LASSO_DIFF_PORTS") do
      nil ->
        {[0], ""}

      base ->
        base = String.to_integer(base)
        {test, count} = Lasso.Test.Harness.Unique.sequence(:port)
        first = test * 16 + count
        {Enum.map(0..498, &(base + rem(first + &1, 499))), "/u#{test}-#{count}"}
    end
  end

  @impl true
  def handle_info({:DOWN, monitor, :process, _, _}, %{monitor: monitor} = state),
    do: {:stop, :normal, state}

  @impl true
  def terminate(_, state), do: :cowboy.stop_listener(state.ref)

  @impl true
  def handle_call(:endpoint, _, s), do: {:reply, s.endpoint, s}

  def handle_call(:suspend_listener, _, s) do
    port = :ranch.get_port(s.ref)
    opts = :ranch.get_transport_options(s.ref)
    :ok = :ranch.suspend_listener(s.ref)

    :ok =
      :ranch.set_transport_options(
        s.ref,
        Map.update!(opts, :socket_opts, &Keyword.put(&1, :port, port))
      )

    {:reply, :ok, s}
  end

  def handle_call(:resume_listener, _, s),
    do: {:reply, :ranch.resume_listener(s.ref), s}

  def handle_call(:connections, _, s), do: {:reply, :ranch.procs(s.ref, :connections), s}

  def handle_call({:script, method, calls, fallback}, _, s),
    do: {:reply, :ok, put_in(s.scripts[method], {calls, fallback})}

  def handle_call(:drain, _, s), do: {:reply, Enum.reverse(s.calls), s}
  def handle_call({:pace, delay_ms}, _, s), do: {:reply, :ok, %{s | delay_ms: delay_ms}}

  def handle_call({:release, token, action}, _, s) do
    case Map.pop(s.holds, token) do
      {nil, _} ->
        {:reply, {:error, :unknown_hold}, s}

      {pid, holds} ->
        send(pid, {:release, token, action})
        {:reply, :ok, %{s | holds: holds}}
    end
  end

  def handle_call({:connection_event, method}, from, s) do
    if Map.has_key?(s.scripts, method) do
      handle_call({:request, :ws, %{"method" => method}}, from, s)
    else
      {:reply, {:answer, true}, s}
    end
  end

  def handle_call({:request, transport, request}, {pid, _}, s) do
    method = request["method"]
    {calls, fallback} = Map.get(s.scripts, method, {[], :default})

    {action, remaining} =
      case calls do
        [next | rest] -> {next, rest}
        [] -> {fallback, []}
      end

    action = if action == :default, do: default(method), else: action

    action =
      case action do
        {:respond, responder} when is_function(responder, 1) -> responder.(request)
        {:respond, responder} when is_function(responder, 2) -> responder.(request, transport)
        other -> other
      end

    Lasso.Test.Differential.Recorder.arrival(s.name, transport, request, action)
    report = %{fleet: s.name, transport: transport, request: request, action: action}
    report = if transport == :ws, do: Map.put(report, :connection, pid), else: report
    if s.record_calls? or match?({:hold, _}, action), do: send(s.owner, {:fleet, self(), report})

    s = %{
      s
      | scripts: Map.put(s.scripts, method, {remaining, fallback}),
        calls: if(s.record_calls?, do: [report | s.calls], else: s.calls)
    }

    s =
      case action do
        {:hold, token} -> put_in(s.holds[token], pid)
        _ -> s
      end

    if s.delay_ms > 0,
      do: {:reply, {:after, s.delay_ms, action}, s},
      else: {:reply, action, s}
  end

  defp default("eth_chainId"), do: {:answer, "0x7a69"}

  defp default("eth_getBlockByNumber"),
    do:
      {:answer,
       %{
         number: "0x3e8",
         timestamp: block_timestamp(),
         hash: "0x" <> String.duplicate("a", 64)
       }}

  defp default("eth_subscribe"), do: {:answer, "harness-sub"}
  defp default("eth_unsubscribe"), do: {:answer, true}
  defp default("eth_blockNumber"), do: {:answer, "0x3e8"}
  defp default(_), do: {:answer, "0x10"}

  defmodule Wire do
    def init(req, fleet) do
      if String.ends_with?(:cowboy_req.path(req), "/ws") or
           :cowboy_req.header("upgrade", req) == "websocket" do
        Lasso.Test.Harness.Fleet.connection_event(fleet, "fixture_upgrade")
        |> released()

        {:cowboy_websocket, req, fleet}
      else
        {:ok, body, req} = read_body(req, [])
        request = Jason.decode!(body)
        action = Lasso.Test.Harness.Fleet.request(fleet, :http, request) |> released()

        case action do
          {:disconnect, _code} ->
            # Stop the owned connection before Cowboy can supply an implicit 204.
            Process.exit(req.pid, :kill)
            {:ok, req, fleet}

          _ ->
            {status, headers, body} = response(action, request)
            {:ok, :cowboy_req.reply(status, headers, body, req), fleet}
        end
      end
    end

    defp read_body(req, chunks) do
      case :cowboy_req.read_body(req) do
        {:ok, body, req} -> {:ok, IO.iodata_to_binary(Enum.reverse([body | chunks])), req}
        {:more, body, req} -> read_body(req, [body | chunks])
      end
    end

    def websocket_init(fleet) do
      Lasso.Test.Harness.Fleet.connection_event(fleet, "fixture_connected")
      {:ok, fleet}
    end

    def websocket_handle({:text, bytes}, fleet) do
      request = Jason.decode!(bytes)
      action = Lasso.Test.Harness.Fleet.request(fleet, :ws, request) |> released()

      case action do
        {:disconnect, code} ->
          {:reply, {:close, code, "scripted"}, fleet}

        # The socket stays open and keeps delivering notifications, but this request is never
        # answered.
        :unanswered ->
          {:ok, fleet}

        _ ->
          {_, _, body} = response(action, request)
          {:reply, {:text, body}, fleet}
      end
    end

    def websocket_handle(_, fleet), do: {:ok, fleet}

    def websocket_info({:fixture_notification, subscription, result}, fleet),
      do:
        {:reply,
         {:text,
          Jason.encode!(%{
            jsonrpc: "2.0",
            method: "eth_subscription",
            params: %{subscription: subscription, result: result}
          })}, fleet}

    def websocket_info(:fixture_disconnect, fleet),
      do: {:reply, {:close, 1011, "scripted disconnect"}, fleet}

    def websocket_info({:fixture_disconnect, code, reason}, fleet),
      do: {:reply, {:close, code, reason}, fleet}

    def websocket_info(_, fleet), do: {:ok, fleet}

    defp released({:after, delay_ms, action}) do
      Process.sleep(delay_ms)
      released(action)
    end

    defp released({:hold, token}) do
      receive do
        {:release, ^token, action} -> action
      end
    end

    defp released(action), do: action

    defp response({:answer, value, extra}, r),
      do: json(200, %{}, r, Map.put(extra, :result, value))

    defp response({:answer, value}, r), do: json(200, %{}, r, %{result: value})

    defp response({:error, code, message, data}, r),
      do: json(200, %{}, r, %{error: %{code: code, message: message, data: data}})

    defp response({:error, code, message}, r),
      do: json(200, %{}, r, %{error: %{code: code, message: message}})

    defp response({:status, status, headers, body}, r),
      do: json(status, Map.new(headers), r, body)

    defp json(status, headers, r, payload) do
      body =
        if is_binary(payload),
          do: payload,
          else: Jason.encode!(Map.merge(%{jsonrpc: "2.0", id: r["id"]}, payload))

      {status, Map.put(headers, "content-type", "application/json"), body}
    end
  end
end
