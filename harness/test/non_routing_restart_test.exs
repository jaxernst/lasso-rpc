defmodule Lasso.Harness.NonRoutingRestartTest do
  use ExUnit.Case, async: false

  alias Lasso.Test.Harness.{Fleet, Settle, Tenant}

  @moduletag :harness
  @method "eth_gasPrice"
  @served {:ok, 200, "0x10"}
  @client __MODULE__.Client
  @exporter Lasso.Observability.Prometheus

  setup do
    start_supervised!({Finch, name: @client})
    :ok
  end

  @tag feature: ["core-failover-12"]
  test "crashing a non-routing child past its restart budget keeps RPC serving" do
    provider = Fleet.start!(self(), "observer-crashes")
    tenant = Tenant.open!([provider])
    root = Process.whereis(Lasso.Supervisor)
    endpoint = Process.whereis(LassoWeb.Endpoint)
    endpoint_monitor = Process.monitor(endpoint)
    reader = start_reader(tenant)
    observers = observer_pids()
    assert Enum.all?(Map.values(observers), &is_pid/1), "an observer was not running"
    alert = raise_credential_alert()
    backoff = Settle.listen([:lasso, :observability, :observer_unavailable])
    %{id: fleet_ref} = Settle.listen([:lasso, :fleet, :configuration_unavailable])
    first_kill = System.monotonic_time(:millisecond)

    try do
      for crash <- 1..4 do
        pid = Process.whereis(@exporter)
        monitor = Process.monitor(pid)
        Process.exit(pid, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 1_000
        if crash == 4, do: assert(System.monotonic_time(:millisecond) - first_kill < 5_000)

        outcome =
          Settle.await(
            "exporter restarted or engine exited",
            fn ->
              cond do
                not Process.alive?(root) -> {:ok, :engine_exited}
                Process.whereis(@exporter) not in [nil, pid] -> {:ok, :restarted}
                true -> :restarting
              end
            end,
            10_000
          )

        assert outcome == :restarted,
               "crash #{crash} of the exporter exited Lasso.Supervisor, " <>
                 "which restarts the engine and the HTTP endpoint after it"
      end

      Settle.await("exporter scrape restored", fn ->
        case get(tenant, "/metrics") do
          {:ok, 200, body} when is_binary(body) ->
            if body =~ "lasso_rpc_requests_total", do: {:ok, :scraping}, else: body

          other ->
            other
        end
      end)

      assert observer_pids() == observers,
             "an exporter crash loop restarted alerts, discovery or telemetry with it"

      assert alert in Lasso.Diagnostics.credential_health(),
             "an exporter crash loop cleared an active credential alert"

      Settle.event(backoff, &(&1.subtree == Lasso.Observability.Prometheus.Observer))
      refute_received {:surface, ^fleet_ref, _, _, _}

      reads = stop_reader(reader)
      assert length(reads) >= 20
      assert reads |> Enum.reject(&(&1 == @served)) |> Enum.uniq() == []
      assert read(tenant) == @served
      refute_received {:DOWN, ^endpoint_monitor, :process, ^endpoint, _}
      assert Process.whereis(Lasso.Supervisor) == root
    after
      Process.unlink(reader)
      Process.exit(reader, :kill)
      Process.demonitor(endpoint_monitor, [:flush])
      if Process.whereis(Lasso.Supervisor) == root, do: resolve_credential_alert()
      close(tenant, root)
      Fleet.stop(provider)
    end
  end

  @tag feature: ["core-failover-12"]
  test "an observer that cannot start again backs off alone and recovers later" do
    provider = Fleet.start!(self(), "observer-init-failure")
    tenant = Tenant.open!([provider])
    root = Process.whereis(Lasso.Supervisor)
    observers = observer_pids()
    assert Enum.all?(Map.values(observers), &is_pid/1), "an observer was not running"
    backoff = Settle.listen([:lasso, :observability, :observer_unavailable])
    %{id: fleet_ref} = Settle.listen([:lasso, :fleet, :configuration_unavailable])
    holder = spawn(fn -> receive do: (:release -> :ok) end)

    try do
      exporter = Process.whereis(@exporter)
      occupy_exporter_name(exporter, holder)

      for _ <- 1..2 do
        Settle.event(backoff, &(&1.subtree == Lasso.Observability.Prometheus.Observer))
      end

      assert Process.whereis(@exporter) == holder
      assert read(tenant) == @served
      assert observer_pids() == observers
      assert Process.whereis(Lasso.Supervisor) == root

      send(holder, :release)

      Settle.await(
        "exporter started after its name was released",
        fn ->
          case Process.whereis(@exporter) do
            pid when is_pid(pid) and pid not in [exporter, holder] -> {:ok, pid}
            other -> other
          end
        end,
        20_000
      )

      assert read(tenant) == @served
      assert {:ok, 200, _} = get(tenant, "/metrics")
      assert observer_pids() == observers
      refute_received {:surface, ^fleet_ref, _, _, _}
      assert Process.whereis(Lasso.Supervisor) == root
    after
      send(holder, :release)
      close(tenant, root)
      Fleet.stop(provider)
    end
  end

  @tag feature: ["core-failover-12"]
  test "a routing child still restarts under the engine supervisor while RPC serves" do
    provider = Fleet.start!(self(), "routing-restart")
    tenant = Tenant.open!([provider])
    root = Process.whereis(Lasso.Supervisor)
    serializer = Process.whereis(Lasso.Fleet.Tables)
    monitor = Process.monitor(serializer)

    try do
      Process.exit(serializer, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^serializer, :killed}, 1_000

      restarted =
        Settle.await("commit serializer restarted", fn ->
          case Process.whereis(Lasso.Fleet.Tables) do
            pid when is_pid(pid) and pid != serializer -> {:ok, pid}
            _ -> :restarting
          end
        end)

      children = for {id, pid, _, _} <- Supervisor.which_children(Lasso.Supervisor), do: {id, pid}
      assert {Lasso.Fleet.Tables, restarted} in children
      assert Process.whereis(Lasso.Supervisor) == root
      assert read(tenant) == @served
    after
      close(tenant, root)
      Fleet.stop(provider)
    end
  end

  # An engine restart retires the tenant with everything else; only its file remains.
  defp close(tenant, root) do
    if Process.whereis(Lasso.Supervisor) == root,
      do: Tenant.close!(tenant),
      else: File.rm(tenant.file)
  end

  defp start_reader(tenant), do: spawn_link(fn -> read_loop(tenant, []) end)

  defp read_loop(tenant, reads) do
    receive do
      {:stop, from} -> send(from, {:reads, Enum.reverse(reads)})
    after
      10 -> read_loop(tenant, [read(tenant) | reads])
    end
  end

  defp stop_reader(reader) do
    send(reader, {:stop, self()})
    assert_receive {:reads, reads}, 5_000
    reads
  end

  defp read(tenant) do
    body = Jason.encode!(%{jsonrpc: "2.0", id: 1, method: @method, params: []})

    :post
    |> Finch.build(tenant.rpc_url, [{"content-type", "application/json"}], body)
    |> request()
  end

  defp get(tenant, path),
    do: :get |> Finch.build(tenant.rpc_url |> URI.merge(path) |> URI.to_string()) |> request()

  defp request(request) do
    case Finch.request(request, @client, receive_timeout: 2_000) do
      {:ok, %{status: status, body: body}} -> {:ok, status, decode(body)}
      {:error, error} -> {:error, error}
    end
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, %{"result" => result}} -> result
      {:ok, decoded} -> decoded
      {:error, _} -> body
    end
  end

  # Suspends the exporter's subtree while its process dies, then takes the registered name,
  # so every later start of the exporter fails until the holder exits.
  defp occupy_exporter_name(exporter, holder) do
    subtree = Process.whereis(Lasso.Observability.Prometheus.Observer)
    monitor = Process.monitor(exporter)
    true = :erlang.suspend_process(subtree)

    try do
      Process.exit(exporter, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^exporter, :killed}, 1_000
      true = Process.register(holder, @exporter)
    after
      true = :erlang.resume_process(subtree)
    end
  end

  @alert_entry %{
    instance_id: "observer-crashes-remote",
    provider_id: "observer-crashes-remote",
    chain_id: 1,
    profiles: ["observer-crashes"],
    first_seen_ms: 1,
    last_seen_ms: 1,
    active?: true
  }

  # An alert reported by another node lives only in the credential observer's state.
  defp raise_credential_alert do
    broadcast_alert(:active)

    Settle.await("remote credential alert active", fn ->
      case Enum.find(
             Lasso.Diagnostics.credential_health(),
             &(&1.provider_id == @alert_entry.provider_id)
           ) do
        nil -> :pending
        alert -> {:ok, alert}
      end
    end)
  end

  defp resolve_credential_alert, do: broadcast_alert(:resolved)

  defp broadcast_alert(status) do
    Phoenix.PubSub.broadcast(
      Lasso.PubSub,
      "lasso:provider:credential_health",
      {:credential_health, :observer_test_node, status, @alert_entry}
    )
  end

  defp observer_pids do
    Map.new(
      [
        Lasso.ClusterSupervisor,
        Lasso.Cluster.Topology,
        Lasso.Telemetry,
        Lasso.Core.Support.CredentialHealth
      ],
      &{&1, Process.whereis(&1)}
    )
  end
end
