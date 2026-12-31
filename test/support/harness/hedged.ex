defmodule Lasso.Test.Harness.Hedged do
  @moduledoc """
  Runs one fault schedule twice, with hedging off and on, each time against new upstreams, so
  neither run inherits a breaker, a rest or a learned refusal from the other.

  An upstream behaves by the time since the run's read began. The two runs ask it at different
  moments, and a real upstream answers for the moment it is asked, not for the call's number.
  """
  import ExUnit.Assertions
  alias Lasso.BlockSync.Observation
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant, Unique}

  @chain 31_337
  @address "0x" <> String.duplicate("11", 20)
  @mismatch [:lasso, :rpc, :runner_send_mismatch]

  # A numbered block below the 1,000 every upstream reports, so its answer never moves.
  def balance, do: {"eth_getBalance", [@address, "0x5"]}
  def balance(selector), do: {"eth_getBalance", [@address, selector]}

  def logs(span),
    do:
      {"eth_getLogs",
       [
         %{
           "fromBlock" => "0x1",
           "toBlock" => "0x" <> Integer.to_string(span, 16),
           "address" => @address
         }
       ]}

  @doc "Opens `count` upstreams behind one profile, runs `fun` with the world, and closes it."
  def world(count, opts \\ [], fun) do
    mismatches = Settle.listen(@mismatch)
    world = open!(count, opts)

    try do
      result = fun.(world)
      refute_received {:surface, _, @mismatch, _, _}
      result
    after
      close!(world)
      Settle.unlisten(mismatches)
    end
  end

  @doc """
  Opens a world that `close!/1` closes. `after:` sets the chain's `hedge_after_ms`, `providers:`
  lists each upstream's own fields, and `prepare:` scripts the upstreams before the profile
  starts to observe them. Every upstream has reported its head once when this returns, except one
  with `"background_observations" => false`, whose head stays unknown and which has served one
  other request, since a read is hedged only over a connection already in use.
  """
  def open!(count, opts \\ []) do
    unique = Unique.integer()
    record? = Keyword.get(opts, :record_calls?, true)

    fleets =
      for n <- 1..count,
          do: Fleet.start!(self(), "hedged-#{n}-#{unique}", record_calls?: record?)

    if prepare = opts[:prepare], do: prepare.(fleets)

    fields = Keyword.get(opts, :providers, []) ++ List.duplicate(%{}, count)

    providers =
      for {fleet, fields} <- Enum.zip(fleets, fields),
          into: %{},
          do: {fleet.name, Map.put_new(fields, "background_observations", true)}

    chain = Map.merge(chain(opts[:after]), Keyword.get(opts, :chain, %{}))

    try do
      tenant = Tenant.open!(fleets, chain: chain, providers: providers)
      world = %{tenant: tenant, fleets: fleets, clock: :atomics.new(1, signed: true)}

      for fleet <- fleets do
        if providers[fleet.name]["background_observations"],
          do: reported(world, fleet),
          else: pinned(world, fleet, "fixture_opened", [], {:answer, "0x1"})
      end

      world
    rescue
      error ->
        Enum.each(fleets, &Fleet.stop/1)
        reraise error, __STACKTRACE__
    end
  end

  defp reported(world, fleet) do
    id = instance(world, fleet)

    Settle.await("#{fleet.name} reports its head", fn ->
      now = System.system_time(:millisecond)

      case Observation.read_transport(@chain, id, :http, now, 600_000) do
        {:ok, %{height: height}} -> {:ok, height}
        other -> other
      end
    end)
  end

  def close!(world) do
    release_holds(world.fleets)
    Tenant.close!(world.tenant)
  after
    Enum.each(world.fleets, &Fleet.stop/1)
  end

  # One head poll, before the reads, so none lands among them.
  defp chain(nil), do: %{"monitoring" => %{"http_heads_interval_ms" => 600_000}}
  defp chain(after_ms), do: Map.put(chain(nil), "hedge_after_ms", after_ms)

  @doc "Runs `fun` in a world without the setting and in one with it: `{unhedged, hedged}`."
  def both(count, opts \\ [], fun) do
    {world(count, Keyword.delete(opts, :after), fun),
     world(count, Keyword.put_new(opts, :after, 300), fun)}
  end

  @doc """
  Scripts an upstream by the time since the read began. `phases` is a list of
  `{until_ms, behaviour}`, ending with `:infinity`; a behaviour is a Fleet action, `:hang`, or
  `{:slow, ms, action}`.
  """
  def behave(world, fleet, method, phases) when is_list(phases) do
    clock = world.clock

    Fleet.script(
      fleet,
      method,
      [],
      {:respond,
       fn _request ->
         elapsed = System.monotonic_time(:millisecond) - :atomics.get(clock, 1)
         {_until, behaviour} = Enum.find(phases, fn {until, _} -> elapsed < until end)
         action(behaviour)
       end}
    )
  end

  def behave(world, fleet, method, behaviour),
    do: behave(world, fleet, method, [{:infinity, behaviour}])

  defp action(:hang), do: {:hold, make_ref()}
  defp action({:slow, ms, action}), do: {:after, ms, action}
  defp action(action), do: action

  @doc "One client read: its result or error, how long it took, and who was asked, in order."
  def read(world, {method, params} \\ balance(), opts \\ []) do
    cursors = Enum.map(world.fleets, &length(Fleet.drain(&1)))
    started = System.monotonic_time(:millisecond)
    :atomics.put(world.clock, 1, started)
    url = world.tenant.rpc_url <> Keyword.get(opts, :query, "")
    response = Rpc.call(%{rpc_url: url}, method, params, receive_timeout: 15_000)
    ms = System.monotonic_time(:millisecond) - started

    calls =
      for {fleet, cursor} <- Enum.zip(world.fleets, cursors) do
        fleet
        |> Fleet.drain()
        |> Enum.drop(cursor)
        |> Enum.count(&(&1.request["method"] == method and &1.request["params"] == params))
      end

    %{reply: reply(response.body), ms: ms, calls: calls, meta: response.body["lasso_meta"]}
  end

  defp reply(%{"error" => error}), do: {:error, error}
  defp reply(%{"result" => result}), do: {:ok, result}

  @doc "Whether a reply is an error that says nothing about the request, so a client can retry."
  def retryable?({:error, %{"code" => code}}), do: code in -32_099..-32_000 or code == -32_603
  def retryable?(_reply), do: false

  def instance(world, fleet),
    do: Lasso.Providers.Catalog.lookup_instance_id(world.tenant.profile, @chain, fleet.name)

  @doc "Sends one read to `fleet` alone, with `action` as its reply."
  def pinned(world, fleet, method, params, action) do
    Fleet.script(fleet, method, [action])
    url = world.tenant.rpc_url <> "?provider=" <> fleet.name
    Rpc.call(%{rpc_url: url}, method, params)
  end

  defp release_holds(fleets) do
    for fleet <- fleets,
        %{action: {:hold, token}} <- Fleet.drain(fleet),
        do: Fleet.release(fleet, token, {:answer, "0x0"})
  end
end
