defmodule Lasso.Harness.PinnedOriginTest do
  @moduledoc """
  A configured origin resolver chooses the address every upstream HTTP send dials. The
  upstreams here have `.invalid` hostnames, which no DNS answers, so anything they receive
  went through the resolver.
  """
  use ExUnit.Case, async: false

  alias Lasso.Config.{ChainConfig, ConfigValidator}
  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.RPC.PreparedRequest
  alias Lasso.RPC.Transport.HTTP.Client
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant, Unique}

  @moduletag :harness
  @moduletag feature: ["core-dial-address-1"]
  @moduletag timeout: 60_000

  # Every dialed pool starts under this supervisor.
  @pool_starter Lasso.Core.Transport.HTTP.Dial.Pools

  defmodule Upstream do
    import Plug.Conn

    def init(observer), do: observer

    def call(conn, observer) do
      {:ok, body, conn} = read_body(conn)

      if conn.request_path == "/hold" do
        send(observer, {:holding, self()})
        assert_release()
      end

      {method, response} =
        case Jason.decode!(body) do
          batch when is_list(batch) -> {:batch, Enum.map(batch, &answer/1)}
          request -> {request["method"], answer(request)}
        end

      send(observer, {:upstream, method, conn |> get_req_header("host") |> hd()})
      send_resp(conn, 200, Jason.encode!(response))
    end

    defp answer(request), do: %{jsonrpc: "2.0", id: request["id"], result: "0x7a69"}

    defp assert_release do
      receive do
        :release -> :ok
      end
    end
  end

  setup do
    observer = self()
    previous = Application.fetch_env(:lasso, :custom_origin_resolver)

    Application.put_env(:lasso, :custom_origin_resolver, fn
      "refused" <> _ ->
        {:error, :origin_not_permitted}

      "raising" <> _ ->
        raise "address cache unavailable"

      "six." <> _ ->
        {:ok, [{0, 0, 0, 0, 0, 0, 0, 1}]}

      host ->
        send(observer, {:resolved, host})
        {:ok, [{127, 0, 0, 1}]}
    end)

    client = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Client.Finch)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, client)

      case previous do
        {:ok, resolver} -> Application.put_env(:lasso, :custom_origin_resolver, resolver)
        :error -> Application.delete_env(:lasso, :custom_origin_resolver)
      end
    end)
  end

  test "routed requests and identity probes dial the resolved address" do
    fleet = start_fleet("routed")
    pinned = hostname(fleet, "routed.invalid")

    tenant =
      Tenant.open!([pinned],
        chain: %{"monitoring" => %{"probe_interval_ms" => 1_000}},
        providers: %{fleet.name => %{"background_observations" => true}}
      )

    try do
      pid = fleet.pid
      assert_receive {:fleet, ^pid, %{request: %{"method" => "eth_chainId"}}}, 10_000

      assert %{status: 200, body: %{"result" => "0x10"}} =
               Rpc.call(Tenant.credentials(tenant), "eth_getBalance", ["0x1", "latest"])

      assert_received {:resolved, "routed.invalid"}
    after
      Tenant.close!(tenant)
      Fleet.stop(fleet)
    end
  end

  test "evidence, lasso_meta and metric labels never carry the dialed address" do
    fleet = start_fleet("labels")
    terminals = Settle.listen([:lasso, :rpc, :request, :terminal])
    tenant = Tenant.open!([hostname(fleet, "labels.invalid")])

    try do
      url = Tenant.credentials(tenant).rpc_url

      assert %{body: %{"result" => "0x10", "lasso_meta" => meta}} =
               Rpc.call(%{rpc_url: url <> "?include_meta=body"}, "eth_getBalance", [
                 "0x1",
                 "latest"
               ])

      assert meta["selected_provider"]["id"] == fleet.name

      terminal =
        Settle.event(
          terminals,
          &(&1.profile == tenant.profile and &1.method == "eth_getBalance"),
          5_000
        )

      %URI{port: port} = URI.parse(url)

      {:ok, %{body: metrics}} =
        Finch.build(:get, "http://127.0.0.1:#{port}/metrics") |> Finch.request(Lasso.Finch)

      assert metrics =~ ~s(provider="#{fleet.name}")

      for surface <- [Jason.encode!(meta), metrics, inspect(terminal, limit: :infinity)] do
        refute surface =~ "127.0.0.1"
        refute surface =~ "{127, 0, 0, 1}"
      end
    after
      Settle.unlisten(terminals)
      Tenant.close!(tenant)
      Fleet.stop(fleet)
    end
  end

  test "config validation and discovery dial the resolved address" do
    url = "http://checked.invalid:#{start_upstream()}"
    provider = %ChainConfig.Provider{id: "checked", name: "checked", url: url}

    assert :ok = ConfigValidator.validate_providers([provider], false)
    assert_receive {:upstream, "eth_blockNumber", "checked.invalid:" <> _}

    Lasso.Discovery.probe_limits(url, tests: [:batch_requests], timeout: 1_000)
    assert_receive {:upstream, "eth_chainId", "checked.invalid:" <> _}
    assert_receive {:upstream, :batch, "checked.invalid:" <> _}
  end

  test "a refused or failed resolution sends nothing and routes to the next upstream" do
    [refused, raising, allowed] =
      fleets = Enum.map(["refused", "raising", "allowed"], &start_fleet/1)

    tenant =
      Tenant.open!([
        hostname(refused, "refused.invalid"),
        hostname(raising, "raising.invalid"),
        hostname(allowed, "allowed.invalid")
      ])

    terminals = Settle.listen([:lasso, :rpc, :request, :terminal])

    try do
      # Every request admits all three and sends once, so neither refusal opened a circuit.
      for n <- 1..10 do
        assert %{status: 200, body: %{"result" => "0x10"}} =
                 Rpc.call(Tenant.credentials(tenant), "eth_getBalance", ["0x#{n}", "latest"])

        {_, _, metadata} =
          Settle.event(
            terminals,
            &(&1.profile == tenant.profile and &1.method == "eth_getBalance" and
                &1.request_origin == :client),
            5_000
          )

        assert {metadata.candidate_admission_count, metadata.dispatch_count} == {3, 1}
      end

      assert Fleet.drain(refused) == []
      assert Fleet.drain(raising) == []
    after
      Settle.unlisten(terminals)
      Tenant.close!(tenant)
      Enum.each(fleets, &Fleet.stop/1)
    end

    url = "http://refused.invalid:#{start_upstream()}"
    message = %{"jsonrpc" => "2.0", "method" => "eth_blockNumber", "params" => [], "id" => 1}
    {:ok, prepared} = PreparedRequest.new(message, "lasso-refused")
    refusal = {:error, {:local_capacity_rejection, :dial_refused}}

    assert Client.request(%{url: url}, "eth_blockNumber", []) == refusal
    assert Client.request_prepared(%{url: url}, prepared) == refusal
    assert bounded(url) == {:error, :dial_refused}
    refute_received {:upstream, _, _}
  end

  test "hostnames sharing an address keep separate admission and pools" do
    port = start_upstream()
    admission = :"pinned_admission_#{Unique.integer()}"
    start_supervised!({UpstreamAdmission, name: admission, shards: 1, upstream_limit: 1})

    [first, second] = for name <- ["first", "second"], do: "http://#{name}.invalid:#{port}"
    opts = [admission: admission]

    bounded(first, opts, fn _ ->
      assert {:ok, %{status: 200}} = bounded(second, opts)
      assert bounded(first, opts) == {:error, :upstream_capacity}
    end)

    assert_received {:upstream, "eth_blockNumber", "first.invalid:" <> _}
    assert_received {:upstream, "eth_blockNumber", "second.invalid:" <> _}
  end

  test "concurrent first sends to an origin all reach it" do
    port = start_upstream()

    for round <- 1..20 do
      url = "http://burst#{round}.invalid:#{port}"
      results = 1..32 |> Enum.map(fn _ -> Task.async(fn -> bounded(url) end) end)

      for result <- Task.await_many(results), do: assert({:ok, %{status: 200}} = result)
    end
  end

  test "a stalled pool start blocks no warmed origin and starts nothing for expired sends" do
    finch = start_finch()
    port = start_upstream()
    [warm, cold] = for name <- ["warm", "cold"], do: "http://#{name}.invalid:#{port}"
    assert {:ok, %{status: 200}} = bounded(warm, finch_name: finch)

    :ok = :sys.suspend(@pool_starter)
    on_exit(fn -> resume(@pool_starter) end)

    send = Task.async(fn -> bounded(cold, finch_name: finch, receive_timeout: 200) end)
    assert {:ok, {:error, %Finch.TransportError{reason: :timeout}}} = Task.yield(send, 2_000)
    assert {:ok, %{status: 200}} = bounded(warm, finch_name: finch, receive_timeout: 200)

    :ok = :sys.resume(@pool_starter)
    # The queued start is handled before this returns, and its sender is gone.
    _ = :sys.get_state(@pool_starter)
    assert pool_count(finch) == 1
    assert {:ok, %{status: 200}} = bounded(cold, finch_name: finch)
    assert pool_count(finch) == 2
  end

  test "repeated address changes leave no idle pool, whether sends succeed, fail or are refused" do
    keep_idle_pools_for(200)
    finch = start_finch()
    port = start_upstream()
    start_upstream({0, 0, 0, 0, 0, 0, 0, 1}, [:inet6], port)
    url = "http://rotating.invalid:#{port}"
    loopbacks = [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}]

    for round <- 1..6 do
      # Refused by the deadline gate, so no pool is started for this address.
      resolve_to([{192, 0, 2, round}])

      assert {:error, {:local_capacity_rejection, :deadline}} =
               bounded(url, finch_name: finch, timeout: 0)

      # Unreachable, so the send is cancelled or fails and leaves an empty pool.
      resolve_to([{192, 0, 2, 100 + round}])
      assert {:error, _} = bounded(url, finch_name: finch, receive_timeout: 100)

      resolve_to([Enum.at(loopbacks, rem(round, 2))])
      assert {:ok, %{status: 200}} = bounded(url, finch_name: finch)
    end

    # Stopped pools are gone from Finch, not merely idle.
    settle_pool_count(finch, 0)
  end

  test "an address change keeps the old pool until its requests finish" do
    keep_idle_pools_for(200)
    finch = start_finch()
    port = start_upstream()
    start_upstream({0, 0, 0, 0, 0, 0, 0, 1}, [:inet6], port)
    url = "http://moving.invalid:#{port}"
    {v4, v6} = {{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}}

    resolve_to([v4])
    held = Task.async(fn -> bounded(url <> "/hold", finch_name: finch) end)
    assert_receive {:holding, upstream}

    resolve_to([v6])
    assert {:ok, %{status: 200}} = bounded(url, finch_name: finch)
    assert pool_count(finch) == 2

    # Only the old pool, which holds a request, outlasts the idle time.
    settle_pool_count(finch, 1)
    Process.sleep(500)
    assert pool_count(finch) == 1

    send(upstream, :release)
    assert {:ok, %{status: 200}} = Task.await(held)
    settle_pool_count(finch, 0)
  end

  test "a rotated answer that still lists a pooled address starts no pool" do
    finch = start_finch()
    port = start_upstream()
    url = "http://listed.invalid:#{port}"
    {v4, v6} = {{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}}

    resolve_to([v4])
    assert {:ok, %{status: 200}} = bounded(url, finch_name: finch)

    # Nothing listens on the IPv6 loopback, so only the pooled address can answer.
    resolve_to([v6, v4])
    assert {:ok, %{status: 200}} = bounded(url, finch_name: finch)
    assert pool_count(finch) == 1
  end

  test "a pool that keeps being sent to outlives the idle time" do
    keep_idle_pools_for(400)
    finch = start_finch()
    port = start_upstream()
    url = "http://busy.invalid:#{port}"
    pool = finch_pool("busy.invalid", "127.0.0.1", port)

    assert {:ok, %{status: 200}} = bounded(url, finch_name: finch)
    assert {:ok, worker} = Finch.find_pool(finch, pool)

    for _ <- 1..10 do
      Process.sleep(100)
      assert {:ok, %{status: 200}} = bounded(url, finch_name: finch)
    end

    assert Finch.find_pool(finch, pool) == {:ok, worker}
  end

  test "a pool goes with its owner, the owners' supervisor or its Finch instance" do
    finch = start_finch()
    port = start_upstream()
    url = "http://owned.invalid:#{port}"
    pool = finch_pool("owned.invalid", "127.0.0.1", port)

    for restart <- [
          fn -> Process.exit(pool_owner(finch, pool), :kill) end,
          fn -> Process.exit(Process.whereis(@pool_starter), :kill) end,
          fn -> Supervisor.stop(finch, :shutdown) end
        ] do
      assert {:ok, %{status: 200}} = bounded(url, finch_name: finch)
      {:ok, worker} = Finch.find_pool(finch, pool)
      monitor = Process.monitor(worker)

      restart.()
      assert_receive {:DOWN, ^monitor, :process, _, _}, 5_000

      Settle.await("restarted owners and Finch with no pool", fn ->
        with starter when is_pid(starter) <- Process.whereis(@pool_starter),
             supervisor when is_pid(supervisor) <- Process.whereis(finch),
             # Answered once the instance has started its registries.
             [_ | _] <- Supervisor.which_children(supervisor),
             0 <- pool_count(finch),
             nil <- pool_owner(finch, pool) do
          {:ok, starter}
        end
      end)
    end

    assert {:ok, %{status: 200}} = bounded(url, finch_name: finch)
    assert pool_count(finch) == 1
  end

  test "an IPv6 answer is dialed" do
    port = start_upstream({0, 0, 0, 0, 0, 0, 0, 1}, [:inet6])

    assert {:ok, %{status: 200}} = bounded("http://six.invalid:#{port}")
    assert_received {:upstream, "eth_blockNumber", "six.invalid:" <> _}
  end

  @tag :tmp_dir
  test "TLS names and verifies the hostname, without its trailing dot", %{tmp_dir: tmp_dir} do
    port = start_tls_upstream("pinned.invalid", tmp_dir)

    assert {:ok, %{status: 200}} = bounded("https://PINNED.invalid.:#{port}")
    assert_received {:resolved, "pinned.invalid"}
    assert_received {:sni, ~c"pinned.invalid"}
    assert_received {:upstream, "eth_blockNumber", "pinned.invalid:" <> _}

    assert {:error, %Finch.TransportError{}} = bounded("https://other.invalid:#{port}")
    refute_received {:upstream, _, _}
  end

  defp bounded(url, opts \\ [], consumer \\ & &1) do
    body = Jason.encode!(%{jsonrpc: "2.0", method: "eth_blockNumber", params: [], id: 1})
    request = Finch.build(:post, url, [{"content-type", "application/json"}], body)
    Client.Finch.bounded_request(request, opts, consumer)
  end

  defp resolve_to(addresses),
    do: Application.put_env(:lasso, :custom_origin_resolver, fn _ -> {:ok, addresses} end)

  defp start_finch do
    name = :"pinned_finch_#{Unique.integer()}"
    start_supervised!({Finch, name: name})
    name
  end

  # Upstream pools are unused for a minute before they stop, unless a test shortens that.
  defp keep_idle_pools_for(milliseconds) do
    config = Application.fetch_env!(:lasso, :http_pool)
    Application.put_env(:lasso, :http_pool, Keyword.put(config, :max_idle_time, milliseconds))
    on_exit(fn -> Application.put_env(:lasso, :http_pool, config) end)
  end

  defp finch_pool(hostname, address, port),
    do: %Finch.Pool{scheme: :http, host: address, port: port, tag: {:origin, hostname}}

  # Every pool of a Finch instance registers here, however it was started.
  defp pool_count(finch), do: Registry.count(:"#{finch}.SupervisorRegistry")

  defp pool_owner(finch, pool) do
    case Registry.lookup(Lasso.Core.Transport.HTTP.Dial.Registry, {finch, pool}) do
      [{owner, _last_used}] -> owner
      [] -> nil
    end
  end

  defp settle_pool_count(finch, expected) do
    Settle.await("#{expected} pools", fn ->
      case pool_count(finch) do
        ^expected -> {:ok, expected}
        count -> count
      end
    end)
  end

  defp resume(process) do
    if pid = Process.whereis(process), do: :sys.resume(pid)
  end

  defp start_fleet(name), do: Fleet.start!(self(), "#{name}-#{Unique.integer()}")

  defp hostname(fleet, host),
    do: %{fleet | url: String.replace(fleet.url, "127.0.0.1", host)}

  defp start_upstream(ip \\ {127, 0, 0, 1}, socket_opts \\ [], port \\ 0) do
    ref = {Upstream, make_ref()}

    {:ok, _} =
      Plug.Cowboy.http(Upstream, self(),
        ref: ref,
        ip: ip,
        port: port,
        transport_options: [socket_opts: socket_opts]
      )

    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)
    :ranch.get_port(ref)
  end

  # Serves a certificate for `name` from a CA the test adds to the system trust store.
  defp start_tls_upstream(name, tmp_dir) do
    ref = {Upstream, make_ref()}
    observer = self()
    cert = [key: {:namedCurve, :secp256r1}, digest: :sha256]
    san = {:Extension, {2, 5, 29, 17}, false, [dNSName: String.to_charlist(name)]}
    chain = %{root: cert, peer: cert}

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{chain | peer: [{:extensions, [san]} | cert]},
        client_chain: chain
      })

    cacerts = Path.join(tmp_dir, "ca.pem")

    File.write!(
      cacerts,
      :public_key.pem_encode(Enum.map(client[:cacerts], &{:Certificate, &1, :not_encrypted}))
    )

    :ok = :public_key.cacerts_load(cacerts)

    {:ok, _} =
      Plug.Cowboy.https(Upstream, observer,
        ref: ref,
        ip: {127, 0, 0, 1},
        port: 0,
        cert: server[:cert],
        key: server[:key],
        sni_fun: fn server_name ->
          send(observer, {:sni, server_name})
          []
        end
      )

    on_exit(fn ->
      Plug.Cowboy.shutdown(ref)
      :public_key.cacerts_clear()
    end)

    :ranch.get_port(ref)
  end
end
