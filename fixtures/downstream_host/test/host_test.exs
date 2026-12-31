defmodule DownstreamHostTest do
  use ExUnit.Case

  alias Lasso.Config.ConfigStore
  alias Lasso.Fleet.Source
  alias Lasso.RPC.Transport.WebSocket.Client

  test "the host serves HTTP, batch and WebSocket through its own endpoint" do
    refute Process.whereis(LassoWeb.Endpoint)
    refute Process.whereis(LassoWeb.Dashboard.TrafficCounters)
    refute Process.whereis(LassoWeb.Dashboard.MetricsStore)

    {:ok, {_, port}} = DownstreamHost.Endpoint.server_info(:http)
    request = fn id -> %{jsonrpc: "2.0", method: "eth_blockNumber", params: [], id: id} end
    reply = fn id -> %{"jsonrpc" => "2.0", "result" => "0x2a", "id" => id} end

    assert post(port, "/rpc/fixture", request.(1)) == reply.(1)
    assert post(port, "/rpc/fastest/fixture", request.(2)) == reply.(2)

    assert post(port, "/rpc/profile/public/priority/fixture", [request.(3), request.(4)]) ==
             [reply.(3), reply.(4)]

    for path <- [
          "/ws/rpc/fixture",
          "/ws/rpc/fastest/fixture",
          "/ws/rpc/profile/public/priority/fixture"
        ] do
      {:ok, socket} =
        Client.start_link("ws://127.0.0.1:#{port}#{path}", __MODULE__.Capture, self(),
          owner: self()
        )

      assert_receive {:connected, ^socket}, 5_000
      Client.cast(socket, {:send, request.(5)})
      assert_receive {:response, ^socket, response}, 5_000
      assert response == reply.(5)
      GenServer.stop(socket)
    end
  end

  test "the host's HTTP endpoint hands off one Outcome" do
    owner = self()
    previous = Application.fetch_env(:lasso, :outcome_callback)
    Application.put_env(:lasso, :outcome_callback, &send(owner, {:outcome, &1}))

    on_exit(fn ->
      case previous do
        {:ok, callback} -> Application.put_env(:lasso, :outcome_callback, callback)
        :error -> Application.delete_env(:lasso, :outcome_callback)
      end
    end)

    {:ok, {_, port}} = DownstreamHost.Endpoint.server_info(:http)
    request = %{jsonrpc: "2.0", method: "eth_blockNumber", params: [], id: "host-outcome"}

    assert post(port, "/rpc/fixture", request) ==
             %{"jsonrpc" => "2.0", "result" => "0x2a", "id" => "host-outcome"}

    assert_receive {:outcome,
                    %{
                      scope: :request,
                      ingress_transport: :http,
                      method: "eth_blockNumber",
                      upstream_kind: :success,
                      billable?: true
                    }}

    refute_receive {:outcome, _}
  end

  test "exhausted fleet control restarts leave the host endpoint serving" do
    {:ok, {_, port}} = DownstreamHost.Endpoint.server_info(:http)
    engine = Process.whereis(Lasso.Supervisor)
    endpoint = Process.whereis(DownstreamHost.Endpoint)
    tables = Process.whereis(Lasso.Fleet.Tables)
    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:lasso, :fleet, :configuration_unavailable],
        &__MODULE__.forward_unavailability/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    for {worker, subtree} <- [
          {Lasso.Config.ConfigStore, Lasso.Fleet.Source.Supervisor},
          {Lasso.Providers.Catalog.Owner, Lasso.Fleet.Publisher.Supervisor}
        ] do
      previous_subtree = Process.whereis(subtree)

      for attempt <- 1..4 do
        pid = Process.whereis(worker)
        monitor = Process.monitor(pid)
        Process.exit(pid, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 1_000

        if attempt < 4 do
          assert is_pid(replacement(worker, pid, 100))
        else
          assert_receive {:configuration_unavailable, ^subtree, retry_ms}, 1_000
          assert retry_ms > 0
          assert Process.whereis(subtree) == nil
        end

        assert_serving(port)
      end

      assert is_pid(replacement(subtree, previous_subtree, 300))
      assert is_pid(replacement(worker, nil, 100))
      assert Process.whereis(Lasso.Supervisor) == engine
      assert Process.whereis(DownstreamHost.Endpoint) == endpoint
      assert Process.whereis(Lasso.Fleet.Tables) == tables
      assert_serving(port)
    end
  end

  test "an engine supervisor code update preserves the boot clock and tables" do
    {:ok, {_, port}} = DownstreamHost.Endpoint.server_info(:http)
    engine = Process.whereis(Lasso.Supervisor)
    start_time = Application.fetch_env!(:lasso, :start_time)
    tables = owned_tables(engine)
    assert Enum.any?(tables, &match?({:lasso_fleet_views, _id}, &1))

    # Ensure resetting the millisecond clock would be observable.
    Process.sleep(2)
    :ok = :sys.suspend(engine)

    try do
      assert :ok = :sys.change_code(engine, :supervisor, :previous, [])
    after
      :sys.resume(engine)
    end

    assert Process.whereis(Lasso.Supervisor) == engine
    assert owned_tables(engine) == tables
    assert Application.fetch_env!(:lasso, :start_time) == start_time
    assert_serving(port)
  end

  @tag capture_log: true
  test "a host sees unavailable results while its engine is stopped" do
    engine = Process.whereis(Lasso.Supervisor)
    {:dictionary, dictionary} = Process.info(engine, :dictionary)
    [parent | _] = Keyword.fetch!(dictionary, :"$ancestors")
    finch = __MODULE__.GapClient
    start_supervised!(Supervisor.child_spec({Finch, name: finch}, id: finch))
    {:ok, {_, port}} = DownstreamHost.Endpoint.server_info(:http)
    :ok = :sys.suspend(parent)

    try do
      :ok = Supervisor.stop(engine, :shutdown)
      assert Process.whereis(Lasso.Supervisor) == nil
      assert %{status: "not_ready"} = Lasso.Providers.Readiness.check_node()
      assert {:error, :not_found} = Lasso.Config.ConfigStore.resolve(:system, "public")
      assert [] = Lasso.Providers.Catalog.list_all_instance_ids()
      assert {:error, :budget_unavailable} = Lasso.Core.Request.ByteBudget.reserve(1)

      request = %{jsonrpc: "2.0", method: "eth_blockNumber", params: [], id: 7}

      assert {:ok, %Finch.Response{status: 503, body: body}} =
               rpc_request(port, "/rpc/fixture", request, finch)

      assert %{
               "jsonrpc" => "2.0",
               "id" => nil,
               "error" => %{
                 "code" => -32_008,
                 "message" => "Local request byte capacity unavailable"
               }
             } = Jason.decode!(body)
    after
      stop_supervised!(finch)
      :sys.resume(parent)
      replacement(Lasso.Supervisor, engine, 800)
      assert_serving(await_http_port(System.monotonic_time(:millisecond) + 3_000))
    end
  end

  defp await_http_port(deadline) do
    case http_listener() do
      {:ok, {_, port}} when is_integer(port) ->
        port

      pending ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("replacement endpoint did not register its HTTP listener: #{inspect(pending)}")
        end

        receive do
        after
          10 -> await_http_port(deadline)
        end
    end
  end

  defp http_listener do
    DownstreamHost.Endpoint.server_info(:http)
  rescue
    ArgumentError -> {:error, :endpoint_starting}
  end

  # Unnamed tables can share a name, so each table counts by its id.
  defp owned_tables(engine) do
    for table <- :ets.all(), :ets.info(table, :owner) == engine, into: MapSet.new() do
      {:ets.info(table, :name), :ets.info(table, :id)}
    end
  end

  def forward_unavailability(_event, %{retry_ms: retry_ms}, %{subtree: subtree}, test) do
    send(test, {:configuration_unavailable, subtree, retry_ms})
  end

  defp replacement(_name, _previous, 0), do: flunk("control process did not restart")

  defp replacement(name, previous, attempts) do
    case Process.whereis(name) do
      pid when is_pid(pid) and pid != previous ->
        pid

      _ ->
        Process.sleep(10)
        replacement(name, previous, attempts - 1)
    end
  end

  defp assert_serving(port) do
    request = %{jsonrpc: "2.0", method: "eth_blockNumber", params: [], id: 6}

    assert post(port, "/rpc/fixture", request) == %{
             "jsonrpc" => "2.0",
             "result" => "0x2a",
             "id" => 6
           }
  end

  test "host selection and actor scope reach an HTTP Outcome without entering the wire" do
    owner = self()
    scope = "fixture-opaque-actor"

    grant_http(scope)
    Application.put_env(:lasso, :outcome_callback, &send(owner, {:admitted_outcome, &1}))

    on_exit(fn ->
      Application.delete_env(:lasso, :outcome_callback)
    end)

    {:ok, {_, port}} = DownstreamHost.Endpoint.server_info(:http)
    req = %{jsonrpc: "2.0", method: "eth_chainId", params: [], id: "admitted"}

    assert %{"id" => "admitted", "result" => _} =
             post(port, "/rpc/profile/absent/fastest/fixture", req)

    assert_receive {:admitted_outcome,
                    %{
                      actor_scope: ^scope,
                      strategy: :priority,
                      ending: :local_success,
                      service_profile: "public",
                      effective_profile: "public",
                      billable?: false,
                      attempts: 0
                    }}

    assert %{"id" => "invalid", "error" => %{"code" => -32_600}} =
             post(port, "/rpc/profile/absent/fastest/fixture", %{jsonrpc: "2.0", id: "invalid"})

    assert_receive {:admitted_outcome,
                    %{
                      actor_scope: ^scope,
                      effective_profile: "public",
                      service_profile: "public",
                      billable?: false,
                      attempts: 0
                    }}
  end

  test "a host profile whose exact ID is a slug alias serves only through host admission" do
    documents = ConfigStore.published_fleet().documents
    system = Enum.find(documents, &(&1.profile_id == "public"))
    hosted = %{system | profile_id: "default", slug: "host-only", scope: "fixture-host", name: ""}

    previous_aliases = Application.fetch_env(:lasso, :profile_aliases)
    Application.put_env(:lasso, :profile_aliases, %{"default" => "public"})

    on_exit(fn ->
      case previous_aliases do
        {:ok, aliases} -> Application.put_env(:lasso, :profile_aliases, aliases)
        :error -> Application.delete_env(:lasso, :profile_aliases)
      end

      Application.delete_env(:downstream_host, :admit_http)
      assert :ok = ConfigStore.reload()
    end)

    assert :ok = Source.push({make_ref(), 1, [hosted | documents]})
    {:ok, {_, port}} = DownstreamHost.Endpoint.server_info(:http)
    request = %{jsonrpc: "2.0", method: "eth_blockNumber", params: [], id: "exact"}

    assert {:ok, %Finch.Response{status: 200} = standalone} =
             rpc_request(port, "/rpc/profile/default/priority/fixture", request)

    assert {"x-lasso-profile", "public"} in standalone.headers
    assert %{"id" => "exact", "result" => "0x2a"} = Jason.decode!(standalone.body)

    Application.put_env(:downstream_host, :admit_http, fn conn ->
      Plug.Conn.put_private(conn, :lasso_effective_profile, "default")
    end)

    assert {:ok, %Finch.Response{status: 200} = admitted} =
             rpc_request(port, "/rpc/profile/host-only/priority/fixture", request)

    assert {"x-lasso-profile", "default"} in admitted.headers
    assert %{"id" => "exact", "result" => "0x2a"} = Jason.decode!(admitted.body)
  end

  test "WebSocket upgrade and message grants put the route first" do
    owner = self()
    Application.put_env(:lasso, :admission, __MODULE__.Admission)
    Application.put_env(:lasso, :outcome_callback, &send(owner, {:admitted_outcome, &1}))

    on_exit(fn ->
      Application.delete_env(:lasso, :admission)
      Application.delete_env(:lasso, :outcome_callback)
    end)

    {:ok, {_, port}} = DownstreamHost.Endpoint.server_info(:http)
    url = "ws://127.0.0.1:#{port}/ws/rpc/profile/absent/fastest/fixture"
    {:ok, socket} = Client.start_link(url, __MODULE__.Capture, self(), owner: self())

    try do
      assert_receive {:connected, ^socket}, 5_000
      Client.cast(socket, {:send, %{jsonrpc: "2.0", method: "eth_chainId", params: [], id: 1}})
      assert_receive {:response, ^socket, %{"id" => 1, "result" => _}}, 5_000

      assert_receive {:admitted_outcome,
                      %{
                        actor_scope: :fixture_message,
                        strategy: :priority,
                        ending: :local_success,
                        service_profile: "public",
                        effective_profile: "public",
                        billable?: false,
                        attempts: 0
                      }}

      Client.cast(socket, {:send, %{jsonrpc: "2.0", id: "invalid"}})

      assert_receive {:response, ^socket, %{"id" => "invalid", "error" => %{"code" => -32_600}}},
                     5_000

      assert_receive {:admitted_outcome,
                      %{
                        actor_scope: :fixture_connection,
                        effective_profile: "public",
                        service_profile: "public",
                        billable?: false,
                        attempts: 0
                      }}
    after
      GenServer.stop(socket)
    end
  end

  test "HTTP and WebSocket batches attribute local, invalid, forwarded and notification items" do
    owner = self()
    scope = "fixture-opaque-actor"
    grant_http(scope)
    Application.put_env(:lasso, :admission, __MODULE__.Admission)
    Application.put_env(:lasso, :outcome_callback, &send(owner, {:admitted_outcome, &1}))

    on_exit(fn ->
      Application.delete_env(:lasso, :admission)
      Application.delete_env(:lasso, :outcome_callback)
    end)

    {:ok, {_, port}} = DownstreamHost.Endpoint.server_info(:http)
    path = "/rpc/profile/absent/fastest/fixture"

    batch = [
      %{jsonrpc: "2.0", method: "eth_chainId", params: [], id: 1},
      %{jsonrpc: "2.0", id: 3},
      %{jsonrpc: "2.0", method: "eth_blockNumber", params: [], id: 2},
      %{jsonrpc: "2.0", method: "eth_chainId", params: []}
    ]

    assert_batch_reply(post(port, path, batch))
    assert_batch_outcomes(:http, scope)

    url = "ws://127.0.0.1:#{port}/ws#{path}"
    {:ok, socket} = Client.start_link(url, __MODULE__.Capture, self(), owner: self())

    try do
      assert_receive {:connected, ^socket}, 5_000
      Client.cast(socket, {:send, batch})
      assert_receive {:response, ^socket, reply}, 5_000

      assert_batch_reply(reply)
      assert_batch_outcomes(:ws, :fixture_message)
      refute_receive {:response, ^socket, _}
    after
      GenServer.stop(socket)
    end
  end

  defp grant_http(scope) do
    Application.put_env(:downstream_host, :admit_http, fn conn ->
      conn
      |> Plug.Conn.put_private(:lasso_effective_profile, "public")
      |> Plug.Conn.put_private(:lasso_effective_strategy, :priority)
      |> Plug.Conn.put_private(:lasso_actor_scope, scope)
    end)

    on_exit(fn -> Application.delete_env(:downstream_host, :admit_http) end)
  end

  defp assert_batch_reply(reply) do
    assert [
             %{"id" => 1, "result" => "0x3039"},
             %{"id" => 3, "error" => %{"code" => -32_600}},
             %{"id" => 2, "result" => "0x2a"}
           ] = reply
  end

  defp assert_batch_outcomes(transport, scope) do
    admitted = %{
      actor_scope: scope,
      ingress_transport: transport,
      effective_profile: "public",
      service_profile: "public"
    }

    expected = [
      Map.merge(admitted, %{method: "eth_chainId", billable?: false, attempts: 0}),
      Map.merge(admitted, %{method: nil, billable?: false, attempts: 0}),
      Map.merge(admitted, %{method: "eth_blockNumber", billable?: true, attempts: 1}),
      Map.merge(admitted, %{method: "eth_chainId", billable?: false, attempts: 0})
    ]

    outcomes =
      for {fields, index} <- Enum.with_index(expected) do
        assert_receive {:admitted_outcome, %{batch_position: ^index} = outcome}
        Map.take(outcome, Map.keys(fields))
      end

    assert outcomes == expected
    refute_receive {:admitted_outcome, _}
  end

  defmodule Admission do
    @behaviour LassoWeb.RPC.Admission
    @route %{profile: "public", strategy: :priority}

    def admit({:connect, _}), do: {:ok, @route, :fixture_connection}

    def admit({:message, ["eth_chainId"], 1, :fixture_connection}),
      do: {:ok, @route, :fixture_message}

    def admit(
          {:message, ["eth_chainId", "eth_blockNumber", "eth_chainId"], 4, :fixture_connection}
        ),
        do: {:ok, @route, :fixture_message}
  end

  defp post(port, path, body) do
    assert {:ok, %Finch.Response{status: 200, body: response}} = rpc_request(port, path, body)
    Jason.decode!(response)
  end

  defp rpc_request(port, path, body, finch \\ Lasso.Finch) do
    Finch.build(
      :post,
      "http://127.0.0.1:#{port}#{path}",
      [{"content-type", "application/json"}],
      Jason.encode!(body)
    )
    |> Finch.request(finch)
  end

  defmodule Capture do
    def handle_connect(_, owner) do
      send(owner, {:connected, self()})
      {:ok, owner}
    end

    def handle_frame({:text, message}, owner) do
      send(owner, {:response, self(), Jason.decode!(message)})
      {:ok, owner}
    end

    def handle_disconnect(_, owner), do: {:ok, owner}
    def handle_cast({:send, request}, owner), do: {:reply, {:text, Jason.encode!(request)}, owner}
    def handle_info(_, owner), do: {:ok, owner}
  end
end
