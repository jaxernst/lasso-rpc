defmodule Lasso.Test.Differential.Scenario do
  @moduledoc """
  Seeded scenarios for the trace differential, sent through the public HTTP and WebSocket
  endpoints.

  One seed fixes everything: two to five fake upstreams, what each answers and when, the
  request's method kind and deadline, how the client sends it, the chain's head policy, the
  claim audit mode, and whether an observation writer is slowed. Slow answers either land
  well inside their attempt or well past the whole request, so a scenario's outcome does not
  hinge on scheduler timing.

  Every upstream's WebSocket is connected, and its channels opened, before the request is sent,
  so the request's candidates and the configuration its channels carry never depend on how far
  the connection got.

  A WebSocket client may abandon its request: the first upstream holds the request past its
  deadline and the client closes its socket once that upstream has it. An upstream may close
  its WebSocket on a read; reads send no later lookup, so the reconnect schedule decides
  nothing a scenario records.
  """

  alias Lasso.Test.Differential.Recorder
  alias Lasso.Test.Harness.{Fleet, Rpc, Tenant}

  @signed "0x02f86c827a6980843b9aca00843b9aca0082520894" <>
            String.duplicate("11", 20) <>
            "8080c001a0" <> String.duplicate("11", 32) <> "a0" <> String.duplicate("22", 32)
  @hash "0x" <> String.duplicate("ab", 32)
  @address "0x1111111111111111111111111111111111111111"

  @kinds [:read, :call, :logs, :unknown, :raw, :raw_sync, :bundle, :once]
  @reads [:read, :call, :logs, :unknown]

  @slow_events [
    [:lasso, :rpc, :claim_audit, :census],
    [:lasso, :rpc, :claim_audit, :decision],
    [:lasso, :rpc, :upstream_capacity]
  ]

  def generate(seed) do
    :rand.seed(:exsss, {seed, 7, 11})
    kind = pick(@kinds)
    count = Enum.random(2..5)
    timeout = pick([600, 1_000, 1_500])
    client = pick([:http, :http, :ws, :ws_abandoned])

    %{
      seed: seed,
      kind: kind,
      client: client,
      timeout_ms: timeout,
      head_policy: pick(["off", "off", "local"]),
      claim_audit: pick([:off, :off, :on]),
      slow_writer: pick([nil, nil, {pick(@slow_events), pick([50, timeout + 200])}]),
      upstreams:
        for index <- 1..count do
          %{
            name: "up#{index}",
            actions: for(_ <- 1..Enum.random(1..3), do: action(kind, timeout, client != :http)),
            lookup: pick([{:answer, %{hash: @hash}}, {:answer, nil}, {:error, -32_000, "boom"}])
          }
        end
    }
    |> held_for_abandonment()
  end

  defp held_for_abandonment(%{client: :ws_abandoned, upstreams: [first | rest]} = scenario) do
    held = {:slow, scenario.timeout_ms + 400, {:answer, answer(scenario.kind)}}
    %{scenario | upstreams: [%{first | actions: [held | first.actions]} | rest]}
  end

  defp held_for_abandonment(scenario), do: scenario

  defp pick(list), do: Enum.random(list)

  defp action(kind, timeout, websocket?) do
    disconnect = if not websocket? or kind in @reads, do: [{:disconnect, 1011}], else: []

    pick(
      [
        {:answer, answer(kind)},
        {:answer, answer(kind)},
        {:answer, nil},
        {:answer, []},
        {:error, -32_602, "invalid params"},
        {:error, -32_601, "the method does not exist"},
        {:error, -32_000, "internal error"},
        {:error, -32_005, "limit exceeded"},
        {:error, 3, "execution reverted"},
        {:error, -32_000, "already known"},
        {:error, -32_000, "nonce too low"},
        {:error, -32_000, "missing trie node"},
        {:error, -32_005, "query returned more than 10000 results"},
        {:status, 429, [], "Too Many Requests"},
        {:status, 503, [], "<html>unavailable</html>"},
        {:status, 401, [], "unauthorized"},
        {:status, 200, [], "not json"},
        {:slow, 40, {:answer, answer(kind)}},
        {:slow, timeout + 400, {:answer, answer(kind)}}
      ] ++ disconnect
    )
  end

  defp answer(:logs), do: [%{"blockNumber" => "0x5"}]
  defp answer(kind) when kind in [:raw, :raw_sync, :bundle, :once], do: @hash
  defp answer(_kind), do: "0x10"

  def request(%{kind: :read}), do: {"eth_getBalance", [@address, "latest"]}
  def request(%{kind: :call}), do: {"eth_call", [%{"to" => @address, "data" => "0x"}, "latest"]}
  def request(%{kind: :logs}), do: {"eth_getLogs", [%{"fromBlock" => "0x1", "toBlock" => "0x9"}]}
  def request(%{kind: :unknown}), do: {"lasso_fixtureMethod", [@address]}
  def request(%{kind: :raw}), do: {"eth_sendRawTransaction", [@signed]}
  def request(%{kind: :raw_sync}), do: {"eth_sendRawTransactionSync", [@signed]}
  def request(%{kind: :bundle}), do: {"eth_sendBundle", [%{"txs" => [@signed]}]}
  def request(%{kind: :once}), do: {"lasso_fixtureSubmit", [@signed]}

  @doc "Runs one scenario against the live application and waits until its upstreams are quiet."
  def run(scenario) do
    {method, params} = request(scenario)
    fleets = Enum.map(scenario.upstreams, &Fleet.start!(self(), &1.name))
    releasers = :ets.new(:releasers, [:public, :bag])

    try do
      for {fleet, upstream} <- Enum.zip(fleets, scenario.upstreams) do
        Fleet.script(
          fleet,
          method,
          Enum.map(upstream.actions, &scripted(&1, fleet, releasers)),
          {:answer, answer(scenario.kind)}
        )

        Fleet.script(fleet, "eth_getTransactionByHash", [], upstream.lookup)
      end

      tenant =
        Tenant.open!(fleets,
          providers: Map.new(fleets, &{&1.name, %{"ws_url" => &1.ws_url}}),
          chain: %{"head_policy" => scenario.head_policy}
        )

      try do
        Enum.each(fleets, &connected!(tenant, &1))

        with_environment(scenario, method, tenant, fn ->
          send_request(scenario.client, tenant, hd(fleets), method, params)
        end)

        await_releasers(releasers)
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
      :ets.delete(releasers)
    end
  end

  defp send_request(:http, tenant, _first, method, params),
    do: Rpc.call(Tenant.credentials(tenant), method, params)

  defp send_request(:ws, tenant, _first, method, params) do
    wire = wire!(tenant)

    try do
      Rpc.send!(wire, method, params)
      await_reply(wire)
    after
      Rpc.close!(wire)
    end
  end

  defp send_request(:ws_abandoned, tenant, first, method, params) do
    wire = wire!(tenant)
    flush_arrivals()
    Rpc.send!(wire, method, params)
    pid = first.pid

    receive do
      {:fleet, ^pid, %{request: %{"method" => ^method}}} -> :ok
    after
      5_000 -> raise "the first upstream never received #{method}"
    end

    Rpc.close!(wire)
    Recorder.received(1, :abandoned)
  end

  defp wire!(tenant) do
    tenant.rpc_url
    |> String.replace("http://", "ws://")
    |> String.replace("/rpc/", "/ws/rpc/")
    |> Rpc.wire!()
  end

  defp await_reply(%{reference: reference}) do
    receive do
      {:rpc_frame, ^reference, {:text, _text}} -> :ok
      {:rpc_disconnect, ^reference, _reason} -> :ok
    after
      10_000 -> raise "no WebSocket reply"
    end
  end

  defp flush_arrivals do
    receive do
      {:fleet, _pid, _report} -> flush_arrivals()
    after
      0 -> :ok
    end
  end

  defp scripted({:slow, delay, action}, fleet, releasers) do
    {:respond,
     fn _request ->
       token = make_ref()

       releaser =
         spawn(fn ->
           Process.sleep(delay)
           Fleet.release(fleet, token, action)
         end)

       :ets.insert(releasers, {:releaser, releaser})
       {:hold, token}
     end}
  end

  defp scripted(action, _fleet, _releasers), do: action

  defp await_releasers(releasers) do
    for {:releaser, pid} <- :ets.lookup(releasers, :releaser) do
      ref = Process.monitor(pid)

      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      end
    end

    :ok
  end

  defp with_environment(scenario, method, tenant, fun) do
    claim_audit = Application.get_env(:lasso, :claim_audit_mode, :off)
    timeouts = Application.get_env(:lasso, :method_timeouts, %{})
    Application.put_env(:lasso, :claim_audit_mode, scenario.claim_audit)
    Application.put_env(:lasso, :method_timeouts, Map.put(timeouts, method, scenario.timeout_ms))
    handler = attach_slow_writer(scenario.slow_writer, tenant.profile)

    try do
      fun.()
    after
      if handler, do: :telemetry.detach(handler)
      Application.put_env(:lasso, :method_timeouts, timeouts)
      Application.put_env(:lasso, :claim_audit_mode, claim_audit)
    end
  end

  defp attach_slow_writer(nil, _profile), do: nil

  defp attach_slow_writer({event, delay}, profile) do
    id = make_ref()
    :ok = :telemetry.attach(id, event, &__MODULE__.slow_writer/4, {profile, delay})
    id
  end

  @doc false
  def slow_writer(event, _measurements, metadata, {profile, delay}) do
    if Map.get(metadata, :profile) in [profile, nil] do
      Recorder.note({:slowed, event})
      Process.sleep(delay)
    end
  end

  # Opens the upstream's channels once its WebSocket is up, so no background opener races the
  # request to decide which configuration a channel carries.
  defp connected!(tenant, fleet, tries \\ 100) do
    instance = Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, fleet.name)

    connected? =
      match?([{_, _}], Registry.lookup(Lasso.Registry, {:ws_conn_instance, instance})) and
        Lasso.RPC.Transport.WebSocket.Connection.status(instance).connected

    cond do
      connected? ->
        for transport <- [:http, :ws] do
          {:ok, _channel} =
            Lasso.RPC.TransportRegistry.get_channel(tenant.profile, 31_337, fleet.name, transport)
        end

        :ok

      tries > 0 ->
        Process.sleep(20)
        connected!(tenant, fleet, tries - 1)

      true ->
        raise "no connected WebSocket for #{fleet.name}"
    end
  end
end
