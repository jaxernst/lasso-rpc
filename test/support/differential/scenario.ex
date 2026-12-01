defmodule Lasso.Test.Differential.Scenario do
  @moduledoc """
  Seeded scenarios for the trace differential.

  One seed fixes everything: two to five fake upstreams, what each answers and when, the
  request's method kind, transport and deadline, the claim audit mode, and whether an
  observation writer is slowed. Slow answers either land well inside their attempt or well
  past the whole request, so a scenario's outcome does not hinge on scheduler timing. A
  disconnected WebSocket reconnects on its own schedule, which decides the upstreams a later
  confirmation lookup can reach, so WebSocket scenarios script no disconnects.
  """

  alias Lasso.RPC.{RequestOptions, RequestPipeline}
  alias Lasso.RPC.Response.Capacity
  alias Lasso.Test.Harness.{Fleet, Tenant}

  @signed "0x02f86c0180843b9aca0082520894111111111111111111111111111111111111111180c001a0" <>
            String.duplicate("1", 64) <> "a0" <> String.duplicate("2", 64)
  @hash "0x" <> String.duplicate("ab", 32)
  @address "0x1111111111111111111111111111111111111111"

  @kinds [:read, :logs, :unknown, :raw, :raw_sync, :bundle, :once]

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
    transport = pick([:http, :http, :ws])

    %{
      seed: seed,
      kind: kind,
      transport: transport,
      timeout_ms: timeout,
      claim_audit: pick([:off, :off, :on]),
      slow_writer: pick([nil, nil, nil, {pick(@slow_events), pick([50, timeout + 200])}]),
      upstreams:
        for index <- 1..count do
          %{
            name: "up#{index}",
            actions: for(_ <- 1..Enum.random(1..3), do: action(kind, timeout, transport)),
            lookup: pick([{:answer, %{hash: @hash}}, {:answer, nil}, {:error, -32_000, "boom"}])
          }
        end
    }
  end

  defp pick(list), do: Enum.random(list)

  defp action(kind, timeout, transport) do
    disconnect = if transport == :http, do: [{:disconnect, 1011}], else: []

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
        Tenant.open!(fleets, providers: Map.new(fleets, &{&1.name, %{"ws_url" => &1.ws_url}}))

      try do
        if scenario.transport == :ws, do: Enum.each(fleets, &connected!(tenant, &1))

        with_environment(scenario, tenant, fn ->
          opts = %RequestOptions{
            profile: tenant.profile,
            strategy: :priority,
            transport: scenario.transport,
            timeout_ms: scenario.timeout_ms
          }

          case RequestPipeline.execute_via_channels(31_337, method, params, opts) do
            {:ok, response, _ctx} -> Capacity.release(response, :differential_complete)
            {:error, _error, _ctx} -> :ok
          end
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

  defp with_environment(scenario, tenant, fun) do
    previous = Application.get_env(:lasso, :claim_audit_mode, :off)
    Application.put_env(:lasso, :claim_audit_mode, scenario.claim_audit)
    handler = attach_slow_writer(scenario.slow_writer, tenant.profile)

    try do
      fun.()
    after
      if handler, do: :telemetry.detach(handler)
      Application.put_env(:lasso, :claim_audit_mode, previous)
    end
  end

  defp attach_slow_writer(nil, _profile), do: nil

  defp attach_slow_writer({event, delay}, profile) do
    id = make_ref()
    :ok = :telemetry.attach(id, event, &__MODULE__.slow_writer/4, {profile, delay})
    id
  end

  @doc false
  def slow_writer(_event, _measurements, metadata, {profile, delay}) do
    if Map.get(metadata, :profile) in [profile, nil], do: Process.sleep(delay)
  end

  defp connected!(tenant, fleet, tries \\ 100) do
    instance = Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, fleet.name)

    connected? =
      match?([{_, _}], Registry.lookup(Lasso.Registry, {:ws_conn_instance, instance})) and
        Lasso.RPC.Transport.WebSocket.Connection.status(instance).connected

    cond do
      connected? ->
        :ok

      tries > 0 ->
        Process.sleep(20)
        connected!(tenant, fleet, tries - 1)

      true ->
        raise "no connected WebSocket for #{fleet.name}"
    end
  end
end
