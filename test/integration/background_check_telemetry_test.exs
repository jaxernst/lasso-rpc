defmodule Lasso.BackgroundCheckTelemetryTest do
  @moduledoc """
  Compares the head poll and identity probe events with the requests each upstream received.

  Every upstream counts what reaches it, so an event for a check that was never sent, or a
  sent check with no event, leaves the two counts apart for good.
  """

  use ExUnit.Case, async: false

  alias Lasso.Core.Transport.HTTP.DispatchTracker
  alias Lasso.Providers
  alias Lasso.Providers.{Catalog, InstanceState}
  alias Lasso.Testing.ChainHelper

  @other_profile "background-check-telemetry"
  @provider_text "account 12345 key s3cr3t"
  @url_key "url-k3y"
  @poll [:lasso, :block_sync, :poll, :completed]
  @probe [:lasso, :provider, :health_probe, :stop]

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, bytes, conn} = read_body(conn)
      %{"id" => id, "method" => method} = Jason.decode!(bytes)
      Agent.update(opts[:received], &Map.update(&1, {opts[:name], method}, 1, fn n -> n + 1 end))
      reply(conn, id, opts[:name], method, opts)
    end

    defp reply(conn, id, "failing", _method, opts),
      do: json(conn, %{id: id, error: %{code: -32_000, message: opts[:text]}})

    defp reply(conn, id, "malformed", "eth_chainId", _opts),
      do: json(conn, %{id: id, error: %{code: -32_000, message: %{}}})

    defp reply(conn, _id, "limited", _method, opts), do: send_resp(conn, 429, opts[:text])

    defp reply(conn, id, "silent", "eth_chainId", opts) do
      Process.sleep(6_000)
      json(conn, %{id: id, result: "0x" <> Integer.to_string(opts[:chain], 16)})
    end

    defp reply(conn, id, _name, "eth_chainId", opts),
      do: json(conn, %{id: id, result: "0x" <> Integer.to_string(opts[:chain], 16)})

    defp reply(conn, id, _name, "eth_blockNumber", _opts),
      do: json(conn, %{id: id, result: "0x2a"})

    defp json(conn, body),
      do: send_resp(conn, 200, Jason.encode!(Map.put(body, :jsonrpc, "2.0")))
  end

  setup do
    chain = 900_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    received = start_supervised!({Agent, fn -> %{} end}, id: :received)
    events = start_supervised!({Agent, fn -> [] end}, id: :events)
    handler = "background-checks-#{chain}"

    :ok =
      :telemetry.attach_many(
        handler,
        [@poll, @probe],
        fn event, measurements, meta, _config ->
          if meta.chain_id == chain,
            do: Agent.update(events, &[{event, measurements, meta} | &1])
        end,
        nil
      )

    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)

    for profile <- ["public", @other_profile] do
      :ok =
        ChainHelper.put_chain(profile, chain, %{
          providers: [],
          head_policy: "off",
          monitoring: %{
            http_heads_interval_ms: 1_000,
            chain_identity_interval_ms: 1_000,
            subscribe_new_heads: false
          }
        })
    end

    on_exit(fn ->
      :telemetry.detach(handler)
      Application.put_env(:lasso, :http_client, previous)

      for profile <- ["public", @other_profile] do
        Lasso.ProfileChainSupervisor.stop_profile_chain(profile, chain)
        ChainHelper.remove_chain(profile, chain)
      end
    end)

    %{chain: chain, received: received, events: events}
  end

  @tag timeout: 90_000
  test "each request an upstream received has one event, and an unsent check has none", ctx do
    shared = add_upstream(ctx, "shared", ["public", @other_profile])
    failing = add_upstream(ctx, "failing", ["public"])
    limited = add_upstream(ctx, "limited", ["public"])
    silent = add_upstream(ctx, "silent", ["public", @other_profile])

    # One token a day: the first check is sent and every later one is refused on this node.
    budgeted =
      add_upstream(ctx, "budgeted", ["public"], %{
        request_budget: %{requests_per_second: 1 / 86_400, burst: 1}
      })

    # Nothing listens here, so its checks are tried and never sent.
    closed = add_provider(ctx.chain, "closed", closed_port(), ["public"])

    names = %{
      shared => "shared",
      failing => "failing",
      limited => "limited",
      silent => "silent",
      budgeted => "budgeted",
      closed => "closed"
    }

    # The second silent probe starts with both profiles and outlives one's reference.
    assert eventually(fn -> received(ctx)[{"silent", "eth_chainId"}] == 2 end)
    :ok = Providers.remove_provider(@other_profile, ctx.chain, provider_id(ctx.chain, "silent"))

    assert eventually(fn ->
             received = received(ctx)

             Map.get(received, {"shared", "eth_blockNumber"}, 0) >= 5 and
               Map.get(received, {"shared", "eth_chainId"}, 0) >= 5 and
               Map.has_key?(received, {"failing", "eth_blockNumber"}) and
               Map.has_key?(received, {"failing", "eth_chainId"}) and
               length(events(ctx, @probe, silent)) >= 2
           end),
           "the upstreams were not checked: #{inspect(received(ctx))}"

    # A check in flight has arrived without its event yet, so the counts meet between checks.
    # A wrong event is never taken back, so they can't meet again after one.
    assert eventually(fn -> counted(ctx, names) == received(ctx) end), """
    events and received requests differ
    events:   #{inspect(counted(ctx, names))}
    received: #{inspect(received(ctx))}
    """

    assert Enum.sum(for {{"budgeted", _method}, count} <- received(ctx), do: count) == 1
    assert events(ctx, @poll, closed) == [] and events(ctx, @probe, closed) == []

    for {_measurements, meta} <- events(ctx, @poll, shared) ++ events(ctx, @probe, shared) do
      assert %{transport: :http, outcome: :success, error_category: nil} = meta
      assert meta.profiles == Enum.sort(["public", @other_profile])
    end

    for {_measurements, meta} <- events(ctx, @probe, failing) do
      assert %{outcome: :failure, error_category: :invalid_result, profiles: ["public"]} = meta
    end

    for {_measurements, meta} <- events(ctx, @probe, limited) do
      assert %{outcome: :rate_limited, error_category: :rate_limit} = meta
    end

    for {%{duration: duration}, meta} <- events(ctx, @probe, silent) do
      assert %{outcome: :failure, error_category: :timeout} = meta
      assert System.convert_time_unit(duration, :native, :millisecond) >= 4_900
    end

    {_measurements, second_silent} = ctx |> events(@probe, silent) |> Enum.at(-2)
    assert second_silent.profiles == Enum.sort(["public", @other_profile])

    text = ctx.events |> Agent.get(& &1) |> inspect(limit: :infinity, printable_limit: :infinity)
    refute text =~ @provider_text
    refute text =~ @url_key
    refute text =~ "http://"
  end

  test "a probe answered with a malformed error has its result and one event", ctx do
    malformed = add_upstream(ctx, "malformed", ["public"])
    names = %{malformed => "malformed"}

    assert eventually(fn ->
             received = received(ctx)

             Map.get(received, {"malformed", "eth_chainId"}, 0) >= 1 and
               counted(ctx, names) == received
           end),
           "events: #{inspect(counted(ctx, names))}, received: #{inspect(received(ctx))}"

    assert %{last_error: {:json_rpc_error, _reason}} = InstanceState.read_probe_health(malformed)

    for {_measurements, meta} <- events(ctx, @probe, malformed),
        do: assert(%{outcome: :failure, error_category: :invalid_result} = meta)
  end

  test "an answered probe has its event while the dispatch tracker is down", ctx do
    :ok = Supervisor.terminate_child(Lasso.Supervisor, DispatchTracker)
    on_exit(fn -> {:ok, _pid} = Supervisor.restart_child(Lasso.Supervisor, DispatchTracker) end)

    for handler <- :telemetry.list_handlers([:finch, :send]),
        handler.function == (&DispatchTracker.handle_event/4),
        do: :telemetry.detach(handler.id)

    names = %{add_upstream(ctx, "shared", ["public"]) => "shared"}

    assert eventually(fn ->
             received = received(ctx)

             Map.get(received, {"shared", "eth_chainId"}, 0) >= 3 and
               counted(ctx, names) == received
           end),
           "events: #{inspect(counted(ctx, names))}, received: #{inspect(received(ctx))}"
  end

  defp add_upstream(ctx, name, profiles, attrs \\ %{}) do
    ref = {__MODULE__, ctx.chain, name}
    opts = [name: name, chain: ctx.chain, received: ctx.received, text: @provider_text]
    {:ok, _} = Plug.Cowboy.http(Upstream, opts, ref: ref, port: 0)
    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)
    add_provider(ctx.chain, name, :ranch.get_port(ref), profiles, attrs)
  end

  defp add_provider(chain, name, port, profiles, attrs \\ %{}) do
    id = provider_id(chain, name)

    provider =
      Map.merge(
        %{
          id: id,
          name: name,
          priority: 1,
          url: "http://127.0.0.1:#{port}/#{@url_key}",
          background_observations: true,
          subscribe_new_heads: false
        },
        attrs
      )

    for profile <- profiles,
        do: assert({:ok, ^id} = Providers.add_provider(profile, chain, provider, []))

    Catalog.lookup_instance_id(hd(profiles), chain, id)
  end

  defp provider_id(chain, name), do: "background-check-#{chain}-#{name}"

  defp closed_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  defp received(ctx), do: Agent.get(ctx.received, & &1)

  defp counted(ctx, names) do
    ctx.events
    |> Agent.get(& &1)
    |> Enum.frequencies_by(fn {_event, _measurements, meta} ->
      {Map.fetch!(names, meta.instance_id), meta.method}
    end)
  end

  defp events(ctx, event, instance_id) do
    for {^event, measurements, %{instance_id: ^instance_id} = meta} <-
          Agent.get(ctx.events, & &1),
        do: {measurements, meta}
  end

  defp eventually(check) do
    Enum.any?(1..600, fn _attempt ->
      met = check.()
      if not met, do: Process.sleep(50)
      met
    end)
  end
end
