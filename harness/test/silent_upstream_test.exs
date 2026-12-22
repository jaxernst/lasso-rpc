defmodule Lasso.Test.Harness.SilentUpstreamTest do
  use ExUnit.Case, async: false
  alias Lasso.RPC.Transport.HTTP.Client, as: HttpClient
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-failover-5"]

  @method "eth_getBalance"
  @params ["0x1111111111111111111111111111111111111111", "latest"]
  @budget_ms 600
  @samples 6
  @adapter_samples 40
  @raw_methods ["eth_sendRawTransaction", "eth_sendRawTransactionSync"]
  @signed "0x02f86c827a6980843b9aca00843b9aca0082520894" <>
            String.duplicate("11", 20) <>
            "8080c001a0" <> String.duplicate("11", 32) <> "a0" <> String.duplicate("22", 32)

  defmodule PlainClient do
    @moduledoc false
    # A configured adapter that knows nothing of attempts, so its writes are never acknowledged.
    @finch Lasso.RPC.Transport.HTTP.Client.Finch

    def deferred_dispatch?, do: false
    defdelegate prepare_provider(config), to: @finch

    def request(config, method, params, opts),
      do: @finch.request(config, method, params, Keyword.delete(opts, :attempt_dispatch))

    def request_prepared(config, prepared, opts),
      do: @finch.request_prepared(config, prepared, Keyword.delete(opts, :attempt_dispatch))
  end

  defmodule HeldEntry do
    @moduledoc false
    # The default adapter entered for the held upstream only after its attempt's cutoff, so
    # its own send gate finds the attempt closed and the send never leaves.
    @finch Lasso.RPC.Transport.HTTP.Client.Finch

    def hold(url), do: :persistent_term.put(__MODULE__, url)
    def clear, do: :persistent_term.erase(__MODULE__)

    def deferred_dispatch?, do: true
    defdelegate prepare_provider(config), to: @finch

    def request(config, method, params, opts) do
      wait(config, opts)
      @finch.request(config, method, params, opts)
    end

    def request_prepared(config, prepared, opts) do
      wait(config, opts)
      @finch.request_prepared(config, prepared, opts)
    end

    defp wait(config, opts) do
      with url when is_binary(url) <- :persistent_term.get(__MODULE__, nil),
           true <- String.starts_with?(config[:url] || "", url),
           %{deadline_us: deadline_us} <- Keyword.get(opts, :attempt_dispatch) do
        wait_ms = div(deadline_us - System.monotonic_time(:microsecond), 1_000) + 20
        Process.sleep(max(wait_ms, 0))
      end
    end
  end

  setup do
    timeouts = Application.get_env(:lasso, :method_timeouts, %{})
    client = Application.get_env(:lasso, :http_client)
    budgets = Map.new([@method | @raw_methods], &{&1, @budget_ms})
    Application.put_env(:lasso, :method_timeouts, Map.merge(timeouts, budgets))

    on_exit(fn ->
      Application.put_env(:lasso, :method_timeouts, timeouts)
      Application.put_env(:lasso, :http_client, client)
    end)
  end

  # The attempt owner judges a completion stamped at or after its cutoff a deadline, so
  # an adapter expiry no earlier than the cutoff is a deadline whichever of the two the
  # owner handles first.
  test "the default HTTP adapter's own expiry on a silent upstream is never earlier than its deadline" do
    fleet = Fleet.start!(self(), "silent-adapter-#{Lasso.Test.Harness.Unique.integer()}")

    try do
      hang(fleet)

      early =
        for sample <- 1..@adapter_samples,
            deadline_us = System.monotonic_time(:microsecond) + 30_000 + rem(sample * 137, 1_000),
            result =
              HttpClient.request(%{url: fleet.url}, @method, @params,
                timeout: 30,
                deadline_us: deadline_us
              ),
            returned_us = System.monotonic_time(:microsecond),
            returned_us < deadline_us,
            do: {sample, returned_us - deadline_us, result}

      assert early == []
    after
      release_holds([fleet])
      Fleet.stop(fleet)
    end
  end

  test "an HTTP upstream silent through its attempt's window is overtaken by a spare route's hedge and ends at the cutoff alone" do
    for adapter <- [HttpClient.Finch, PlainClient], routes <- [:spare, :lone] do
      journey({:http, adapter}, routes)
    end
  end

  test "a WebSocket upstream silent through its attempt's window is overtaken by a spare route's hedge and ends at the cutoff alone" do
    for write <- [:acknowledged, :unacknowledged], routes <- [:spare, :lone] do
      journey({:ws, write}, routes)
    end
  end

  # The adapter's own expiry answers an exact send with `-32004 Upstream timeout` and records
  # a transport failure; the owner's cutoff answers with its own timeout and records a
  # censored deadline. A silence through the window always ends at the cutoff.
  test "an exact raw send silent through its attempt's window answers with the owner's deadline" do
    for sample <- 1..@samples do
      {error, attempt, request, sends} = raw_sample("eth_sendRawTransaction", sample)

      assert {sample, error} ==
               {sample,
                %{
                  "code" => -32_007,
                  "message" => "Request timeout",
                  "data" => %{
                    "code" => "provider_error",
                    "error_type" => "transaction_rejection",
                    "next_action" => "It is safe to resend the same signed transaction.",
                    "retryable" => true
                  }
                }}

      assert {sample, attempt, request.dispatch_count, sends} ==
               {sample, {:timeout, :timeout}, 1, 1}
    end
  end

  # The adapter's own expiry adds the upstream's message to a sync send's indeterminate answer;
  # the owner's cutoff answers without it.
  test "a sync raw send silent through its attempt's window answers indeterminate at the owner's deadline" do
    for sample <- 1..@samples do
      {error, attempt, request, sends} = raw_sample("eth_sendRawTransactionSync", sample)

      assert {sample, error} ==
               {sample,
                %{"code" => -32_000, "message" => "Upstream dispatch outcome is indeterminate"}}

      assert {sample, attempt, request.dispatch_count, request.exhaustion_cause, sends} ==
               {sample, {:timeout, :timeout}, 1, :providers_exhausted, 1}
    end
  end

  # Two refusals and a silent route spend a replay-safe request's three sends, so the silent
  # attempt's error is the answer: the lone route's timeout, not retriable, with its breaker
  # penalty kept and a censored deadline recorded for the silent route. A batch item and a
  # client WebSocket answer the same error object.
  test "a silent third send at the dispatch limit answers with the owner's timeout" do
    for sample <- 1..@samples do
      for surface <- [:client, :batch, :websocket] do
        {body, attempt, request, sends} = cap_sample(surface, :silent, sample)

        assert {sample, surface, body["error"]} ==
                 {sample, surface, %{"code" => -32_007, "message" => "Request timeout"}}

        assert {sample, surface, attempt, request.dispatch_count, request.failovers, sends} ==
                 {sample, surface, {:timeout, :timeout}, 3, 2, [1, 1, 1]}
      end

      {answer, attempt, _request, sends} = cap_sample(:pipeline, :silent, sample)

      assert {sample, answer, attempt, sends} ==
               {sample,
                {{-32_007, "Request timeout", nil, :timeout, false, true, :last_route},
                 :dispatch_budget_exhausted, 3}, {:timeout, :timeout}, [1, 1, 1]}
    end
  end

  # A third send held until past its cutoff before it leaves is proven never dispatched, which
  # returns its send to the budget. The request then ends with every route tried, not at the
  # dispatch limit, and answers with that ending's retriable timeout.
  test "a third send that never left at the dispatch limit keeps its own timeout" do
    for sample <- 1..@samples do
      {body, _attempt, request, sends} = cap_sample(:client, :held, sample)

      assert {sample, body["error"], request.dispatch_count, sends} ==
               {sample, %{"code" => -32_007, "message" => "Request timeout"}, 2, [1, 1, 0]}

      {answer, _attempt, _request, sends} = cap_sample(:pipeline, :held, sample)

      assert {sample, answer, sends} ==
               {sample,
                {{-32_007, "Request timeout", nil, :timeout, true, true, :last_route},
                 :providers_exhausted, 2}, [1, 1, 0]}
    end
  end

  defp cap_sample(surface, third, sample) do
    unique = Lasso.Test.Harness.Unique.integer()
    fleets = for n <- 1..3, do: Fleet.start!(self(), "cap-#{n}-#{sample}-#{unique}")
    [first, second, last] = fleets

    within({:http, HttpClient.Finch}, fleets, fn tenant ->
      for fleet <- [first, second],
          do: Fleet.script(fleet, @method, [], {:status, 503, [], "Service unavailable"})

      hang(last)
      last_instance = instance(tenant, last)
      cursors = Enum.map(fleets, &length(Fleet.drain(&1)))
      attempts = Settle.listen([:lasso, :rpc, :attempt, :terminal])
      requests = Settle.listen([:lasso, :rpc, :request, :terminal])

      if third == :held do
        HeldEntry.hold(last.url)
        Application.put_env(:lasso, :http_client, HeldEntry)
      end

      result =
        try do
          cap_call(surface, tenant)
        after
          HeldEntry.clear()
          Application.put_env(:lasso, :http_client, HttpClient.Finch)
        end

      {_, _, attempt} = Settle.event(attempts, &(&1.upstream_instance_id == last_instance))
      {_, _, request} = Settle.event(requests, &(&1.profile == tenant.profile))
      Settle.unlisten(attempts)
      Settle.unlisten(requests)

      {answer(result, last), {attempt.outcome, attempt.error_category}, request,
       sends(fleets, cursors)}
    end)
  end

  defp cap_call(:client, tenant),
    do: Rpc.call(tenant, @method, @params, receive_timeout: 5_000).body

  defp cap_call(:batch, tenant) do
    item = %{jsonrpc: "2.0", id: 1, method: @method, params: @params}

    response =
      Finch.build(
        :post,
        tenant.rpc_url,
        [{"content-type", "application/json"}],
        Jason.encode!([item])
      )
      |> Finch.request!(Lasso.Finch, receive_timeout: 5_000)

    [%{"id" => 1} = body] = Jason.decode!(response.body)
    body
  end

  defp cap_call(:websocket, tenant) do
    wire =
      tenant.rpc_url
      |> String.replace("http://", "ws://")
      |> String.replace("/rpc/", "/ws/rpc/")
      |> Rpc.wire!()

    try do
      Rpc.send!(wire, @method, @params, 1)
      reference = wire.reference
      assert_receive {:rpc_frame, ^reference, {:text, bytes}}, 5_000
      %{"id" => 1} = Jason.decode!(bytes)
    after
      Rpc.close!(wire)
    end
  end

  defp cap_call(:pipeline, tenant) do
    Lasso.RPC.RequestPipeline.execute_via_channels(
      31_337,
      @method,
      @params,
      %Lasso.RPC.RequestOptions{
        profile: tenant.profile,
        strategy: :priority,
        transport: :http,
        timeout_ms: @budget_ms
      }
    )
  end

  defp answer({:error, error, ctx}, last) do
    route = if error.provider_id == last.name, do: :last_route, else: error.provider_id
    {reason, dispatch_count} = ending(ctx)

    {{error.code, error.message, error.data, error.category, error.retriable?,
      error.breaker_penalty?, route}, reason, dispatch_count}
  end

  defp answer(body, _last), do: body

  defp ending(%{request: %{terminal_reason: reason, budget: budget}}),
    do: {reason, budget.dispatch_count}

  defp raw_sample(method, sample) do
    unique = Lasso.Test.Harness.Unique.integer()
    fleet = Fleet.start!(self(), "silent-raw-#{sample}-#{unique}")

    within({:http, HttpClient.Finch}, [fleet], fn tenant ->
      Fleet.script(fleet, method, [], {:respond, fn _ -> {:hold, make_ref()} end})
      Fleet.script(fleet, "eth_getTransactionByHash", [], {:answer, nil})
      silent_instance = instance(tenant, fleet)
      cursor = length(Fleet.drain(fleet))
      attempts = Settle.listen([:lasso, :rpc, :attempt, :terminal])
      requests = Settle.listen([:lasso, :rpc, :request, :terminal])
      error = Rpc.call(tenant, method, [@signed], receive_timeout: 5_000).body["error"]

      {_, _, attempt} = Settle.event(attempts, &(&1.upstream_instance_id == silent_instance))
      {_, _, request} = Settle.event(requests, &(&1.profile == tenant.profile))
      Settle.unlisten(attempts)
      Settle.unlisten(requests)

      sends =
        fleet
        |> Fleet.drain()
        |> Enum.drop(cursor)
        |> Enum.count(&(&1.request["method"] == method))

      error =
        if error["data"], do: update_in(error["data"], &Map.delete(&1, "request_id")), else: error

      {error, {attempt.outcome, attempt.error_category}, request, sends}
    end)
  end

  # Each sample starts fresh upstreams, so no earlier timeout reorders the routes.
  defp journey(path, routes) do
    for sample <- 1..@samples do
      unique = Lasso.Test.Harness.Unique.integer()
      count = if routes == :spare, do: 2, else: 1
      fleets = for n <- 1..count, do: Fleet.start!(self(), "silent-#{n}-#{unique}")
      within(path, fleets, &sample(&1, path, routes, fleets, {path, routes, sample}))
    end
  end

  defp sample(tenant, path, routes, [silent | spare] = fleets, label) do
    hang(silent)
    Enum.each(spare, &Fleet.script(&1, @method, [], {:answer, "0x1"}))
    silent_instance = instance(tenant, silent)
    attempts = Settle.listen([:lasso, :rpc, :attempt, :terminal])
    requests = Settle.listen([:lasso, :rpc, :request, :terminal])
    cursors = Enum.map(fleets, &length(Fleet.drain(&1)))
    body = call(path, tenant, fleets)

    {_, _, attempt} = Settle.event(attempts, &(&1.upstream_instance_id == silent_instance))
    {_, _, request} = Settle.event(requests, &(&1.profile == tenant.profile))
    Settle.unlisten(attempts)
    Settle.unlisten(requests)

    assert {attempt.outcome, attempt.error_category} == {:timeout, :timeout}, inspect(label)
    assert_answer(routes, body, request, label)
    assert_sends(path, routes, fleets, cursors, label)
  end

  # The spare answers the hedge sent at the silent attempt's hedge point, so the request records
  # two sends and no failover.
  defp assert_answer(:spare, body, request, label) do
    assert body["result"] == "0x1", inspect({label, body})
    assert {request.failovers, request.dispatch_count} == {0, 2}, inspect(label)
  end

  defp assert_answer(:lone, body, request, label) do
    assert %{"code" => -32_007, "message" => "Request timeout"} = body["error"],
           inspect({label, body})

    assert {request.failovers, request.dispatch_count} == {0, 1}, inspect(label)
  end

  # A WebSocket send held at its connection past the cutoff may never be written.
  defp assert_sends({:ws, :unacknowledged}, routes, [silent | spare], cursors, label) do
    [silent_sends | spare_sends] = sends([silent | spare], cursors)
    assert silent_sends in [0, 1], inspect(label)
    assert spare_sends == if(routes == :spare, do: [1], else: []), inspect(label)
  end

  defp assert_sends(_path, _routes, fleets, cursors, label) do
    sends = sends(fleets, cursors)
    assert Enum.all?(sends, &(&1 == 1)), inspect({label, sends})
  end

  defp within(path, fleets, fun) do
    try do
      tenant = Tenant.open!(fleets, upstreams(path, fleets))

      try do
        fun.(tenant)
      after
        release_holds(fleets)
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp upstreams({:ws, _write}, fleets),
    do: [providers: Map.new(fleets, &{&1.name, %{"ws_url" => &1.ws_url}})]

  defp upstreams(_http, _fleets), do: []

  defp call({:http, adapter}, tenant, _fleets) do
    Application.put_env(:lasso, :http_client, adapter)

    try do
      Rpc.call(tenant, @method, @params, receive_timeout: 5_000).body
    after
      Application.put_env(:lasso, :http_client, HttpClient.Finch)
    end
  end

  defp call({:ws, :acknowledged}, tenant, fleets) do
    Enum.each(fleets, &connected!(tenant, &1))
    ws_call(tenant)
  end

  # The silent upstream's connection is held from before the send until its attempt has ended,
  # at the cutoff or when a hedge overtakes it, so the send is never acknowledged within the
  # window and the owner has stopped the attempt's worker before the connection answers it.
  defp call({:ws, :unacknowledged}, tenant, [silent | _] = fleets) do
    [connection | _] = Enum.map(fleets, &connected!(tenant, &1))
    silent_instance = instance(tenant, silent)
    attempts = Settle.listen([:lasso, :rpc, :attempt, :terminal])
    :ok = :sys.suspend(connection)

    call =
      try do
        call = Task.async(fn -> ws_call(tenant) end)
        Settle.event(attempts, &(&1.upstream_instance_id == silent_instance))

        assert authorization_queued?(connection),
               "the send never reached #{silent.name}'s WebSocket"

        call
      after
        :sys.resume(connection)
        Settle.unlisten(attempts)
      end

    Task.await(call, 6_000)
  end

  # The suspended connection still holds the send's authorization call.
  defp authorization_queued?(connection) do
    {:messages, messages} = Process.info(connection, :messages)
    Enum.any?(messages, &match?({:"$gen_call", _, {:authorize_transport, _, _, _, _, _}}, &1))
  end

  defp ws_call(tenant) do
    Rpc.call(%{rpc_url: tenant.rpc_url <> "?transport=ws"}, @method, @params,
      receive_timeout: 5_000
    ).body
  end

  defp hang(fleet),
    do: Fleet.script(fleet, @method, [], {:respond, fn _ -> {:hold, make_ref()} end})

  defp sends(fleets, cursors) do
    for {fleet, cursor} <- Enum.zip(fleets, cursors) do
      fleet
      |> Fleet.drain()
      |> Enum.drop(cursor)
      |> Enum.count(&(&1.request["method"] == @method))
    end
  end

  defp release_holds(fleets) do
    for fleet <- fleets,
        %{action: {:hold, token}} <- Fleet.drain(fleet),
        do: Fleet.release(fleet, token, {:answer, "0x0"})
  end

  defp instance(tenant, fleet),
    do: Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, fleet.name)

  defp connected!(tenant, fleet, tries \\ 100) do
    instance = instance(tenant, fleet)

    case GenServer.whereis(Lasso.RPC.Transport.WebSocket.Connection.via_instance_name(instance)) do
      pid when is_pid(pid) and tries > 0 ->
        if Lasso.RPC.Transport.WebSocket.Connection.status(instance).connected,
          do: pid,
          else: retry_connected(tenant, fleet, tries)

      _ when tries > 0 ->
        retry_connected(tenant, fleet, tries)

      _ ->
        flunk("no connected WebSocket for #{fleet.name}")
    end
  end

  defp retry_connected(tenant, fleet, tries) do
    Process.sleep(50)
    connected!(tenant, fleet, tries - 1)
  end
end
