defmodule Lasso.Harness.PinnedOriginTest do
  @moduledoc """
  A configured origin resolver chooses the address every new upstream HTTP connection
  dials. The upstreams here have `.invalid` hostnames, which no DNS answers, so anything
  they receive went through the resolver.
  """
  use ExUnit.Case, async: false

  alias Lasso.Config.{ChainConfig, ConfigValidator}
  alias Lasso.Core.Transport.HTTP.DispatchTracker
  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.RPC.PreparedRequest
  alias Lasso.RPC.Transport.HTTP.Client
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant, Unique}

  @moduletag :harness
  @moduletag feature: ["core-dial-address-1"]
  @moduletag timeout: 60_000

  # An unlisted method whose parameter is a complete signed transaction is a signed send, which
  # ends indeterminate instead of moving on once it may have left.
  @signed_send "lasso_fixtureSubmit"
  @signed "0x02f86d827a6980843b9aca00850df84758008252089400000000000000000000000000000000c0ffee0280" <>
            "80c080a077259c0963d9a3010b42e879b2c00396770ed3cbf653234834de51402a135ef5a029d91af834" <>
            "d580356ada8394390e09bf60bfa665fc4ddcf916f2aad4696c5f29"

  defmodule Upstream do
    import Plug.Conn

    def init(observer), do: observer

    def call(conn, observer) do
      {:ok, body, conn} = read_body(conn)
      send(observer, {:peer, conn.remote_ip})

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

  test "evidence, lasso_meta, metric labels and Finch telemetry never carry the dialed address" do
    fleet = start_fleet("labels")
    terminals = Settle.listen([:lasso, :rpc, :request, :terminal])
    finch_requests = Settle.listen([:finch, :request, :start])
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

      {_, _, %{request: finch_request}} =
        Settle.event(finch_requests, &(&1.request.host == "labels.invalid"), 5_000)

      surfaces = [Jason.encode!(meta), metrics, terminal, finch_request]

      for surface <- Enum.map(surfaces, &inspect(&1, limit: :infinity)) do
        refute surface =~ "127.0.0.1"
        refute surface =~ "{127, 0, 0, 1}"
      end
    after
      Settle.unlisten(finch_requests)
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
    refute_received {:peer, _}
  end

  test "a refused dial reaches the next upstream even if the dispatch tracker restarts" do
    armed = :atomics.new(1, [])

    answer_with(fn
      "restarting" <> _ ->
        if :atomics.exchange(armed, 1, 0) == 1, do: restart_dispatch_tracker()
        {:error, :origin_not_permitted}

      _hostname ->
        {:ok, [{127, 0, 0, 1}]}
    end)

    timeouts = Application.get_env(:lasso, :method_timeouts, %{})
    Application.put_env(:lasso, :method_timeouts, Map.put(timeouts, @signed_send, 10_000))
    [restarting, allowed] = fleets = Enum.map(["restarting", "allowed"], &start_fleet/1)

    tenant =
      Tenant.open!([
        hostname(restarting, "restarting.invalid"),
        hostname(allowed, "allowed.invalid")
      ])

    try do
      Fleet.script(allowed, @signed_send, [], {:answer, signed_hash()})

      # With background observations off, only this send dials the refused upstream, so the
      # tracker restarts after the send took its tracker token and before its outcome. Reported
      # as a possible send, the refusal would end the request indeterminate.
      {:ok, token} = DispatchTracker.ready_token()
      :atomics.put(armed, 1, 1)

      assert %{status: 200, body: body} =
               Rpc.call(Tenant.credentials(tenant), @signed_send, [@signed],
                 receive_timeout: 15_000
               )

      assert body["result"] == signed_hash(), inspect(body)
      assert :atomics.get(armed, 1) == 0
      assert {:ok, restarted} = DispatchTracker.ready_token()
      assert restarted != token
      assert Fleet.drain(restarting) == []
    after
      Application.put_env(:lasso, :method_timeouts, timeouts)
      Tenant.close!(tenant)
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  test "an IP-literal origin is dialed only when the resolver's answer contains it" do
    {v4, v6} = {{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}}

    answer_with(fn
      "127.0.0.1" -> {:ok, [{127, 0, 0, 2}]}
      "::1" -> {:error, :origin_not_permitted}
      _hostname -> {:ok, [v4]}
    end)

    [literal, allowed] = fleets = Enum.map(["literal", "allowed"], &start_fleet/1)
    tenant = Tenant.open!([literal, hostname(allowed, "allowed.invalid")])

    try do
      for n <- 1..5 do
        assert %{status: 200, body: %{"result" => "0x10"}} =
                 Rpc.call(Tenant.credentials(tenant), "eth_getBalance", ["0x#{n}", "latest"])
      end

      assert Fleet.drain(literal) == []
    after
      Tenant.close!(tenant)
      Enum.each(fleets, &Fleet.stop/1)
    end

    refusal = {:error, {:local_capacity_rejection, :dial_refused}}

    urls = [
      "http://127.0.0.1:#{start_upstream()}",
      "http://[::1]:#{start_upstream(v6, [:inet6])}"
    ]

    for url <- urls do
      assert Client.request(%{url: url}, "eth_blockNumber", []) == refusal

      assert Client.request(Client.prepare_provider(%{url: url}), "eth_blockNumber", []) ==
               refusal

      assert bounded(url) == {:error, :dial_refused}
    end

    refute_received {:peer, _}
  end

  test "an IP-literal origin is checked against the resolver's current answer on every send" do
    allowed = :atomics.new(1, [])

    answer_with(fn "127.0.0.1" ->
      if :atomics.get(allowed, 1) == 1,
        do: {:ok, [{127, 0, 0, 1}]},
        else: {:error, :origin_not_permitted}
    end)

    url = "http://127.0.0.1:#{start_upstream()}"
    provider = Client.prepare_provider(%{url: url})
    refusal = {:error, {:local_capacity_rejection, :dial_refused}}

    # After an allowed send the pool holds an idle connection, which a refusal must not reuse.
    for answer <- [:refused, :allowed, :refused, :allowed, :refused] do
      :atomics.put(allowed, 1, if(answer == :allowed, do: 1, else: 0))

      case answer do
        :allowed ->
          assert {:ok, _response} = Client.request(provider, "eth_blockNumber", [])
          assert {:ok, %Finch.Response{status: 200}} = bounded(url)

        :refused ->
          assert Client.request(provider, "eth_blockNumber", []) == refusal
          assert bounded(url) == {:error, :dial_refused}
      end
    end

    assert length(peers()) == 4
  end

  test "a literal send whose deadline ends while the resolver holds its answer is refused" do
    answer_with(fn "127.0.0.1" ->
      Process.sleep(5_000)
      {:ok, [{127, 0, 0, 1}]}
    end)

    url = "http://127.0.0.1:#{start_upstream()}"

    assert Client.request(%{url: url}, "eth_blockNumber", [], timeout: 200) ==
             {:error, {:local_capacity_rejection, :dial_refused}}

    assert bounded(url, timeout: 200) == {:error, :dial_refused}
    assert_received {:resolved, "127.0.0.1"}
    assert_received {:resolved, "127.0.0.1"}
    refute_received {:peer, _}
  end

  test "refused identity probes leave provider health and readiness alone" do
    answer_with(fn
      "refused" <> _ -> {:error, :origin_not_permitted}
      _hostname -> {:ok, [{127, 0, 0, 1}]}
    end)

    [refused, allowed] = fleets = Enum.map(["probe-refused", "probe-allowed"], &start_fleet/1)

    # Identity probes run every second and head polls almost never, so nearly every resolver
    # call for the refused host is a probe.
    monitoring = %{"chain_identity_interval_ms" => 1_000, "http_heads_interval_ms" => 600_000}

    tenant =
      Tenant.open!([hostname(refused, "refused.invalid"), hostname(allowed, "allowed.invalid")],
        chain: %{"monitoring" => monitoring},
        providers: Map.new(fleets, &{&1.name, %{"background_observations" => true}})
      )

    try do
      # A probe refused locally stays due and is retried within seconds. Counted as failures,
      # three would take the upstream out and back its probes off for longer than this waits.
      for _ <- 1..6, do: assert_receive({:resolved, "refused.invalid"}, 10_000)

      {:ok, providers} = Lasso.Providers.list_providers(tenant.profile, 31_337)
      provider = Enum.find(providers, &(&1.id == refused.name))

      # Readiness counts an HTTP route with a closed circuit whose availability is up or limited.
      assert provider.http_availability in [:up, :limited]
      assert provider.http_cb_state == :closed
      assert Fleet.drain(refused) == []
    after
      Tenant.close!(tenant)
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  @tag :tmp_dir
  test "refused head polls leave provider health alone and failed TLS handshakes do not",
       %{tmp_dir: tmp_dir} do
    answer_with(fn
      "refused" <> _ -> {:error, :origin_not_permitted}
      _hostname -> {:ok, [{127, 0, 0, 1}]}
    end)

    [refused, allowed] = fleets = Enum.map(["poll-refused", "poll-allowed"], &start_fleet/1)

    # Lasso's pool does not trust the test CA and the certificate names another host, so every
    # handshake fails.
    tls = %{
      name: "poll-tls-#{Unique.integer()}",
      url: "https://tls-other.invalid:#{start_tls_upstream("tls.invalid", tmp_dir)}"
    }

    # Identity probes are off, so only head polls reach these upstreams.
    monitoring = %{"http_heads_interval_ms" => 1_000, "chain_identity_interval_ms" => 0}
    terminals = Settle.listen([:lasso, :rpc, :request, :terminal])
    routes = [hostname(refused, "refused.invalid"), tls, hostname(allowed, "allowed.invalid")]

    tenant =
      Tenant.open!(routes,
        chain: %{"monitoring" => monitoring},
        providers: Map.new(routes, &{&1.name, %{"background_observations" => true}})
      )

    try do
      # A head poll starts only once the previous poll's result is applied, so when an
      # upstream's third poll ends, two have been applied. Counted as failures, two mark it
      # degraded.
      await_head_polls(terminals, tenant, [refused, tls], 3)
      for _ <- 1..3, do: assert_received({:resolved, "refused.invalid"})

      {:ok, providers} = Lasso.Providers.list_providers(tenant.profile, 31_337)

      [refused_now, tls_now] =
        for %{name: name} <- [refused, tls], do: Enum.find(providers, &(&1.id == name))

      assert {refused_now.http_availability, refused_now.http_cb_state} == {:up, :closed}
      assert Fleet.drain(refused) == []
      assert tls_now.http_availability in [:limited, :down]
    after
      Settle.unlisten(terminals)
      Tenant.close!(tenant)
      Enum.each(fleets, &Fleet.stop/1)
    end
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

  test "each new connection resolves, and a pooled connection keeps its address" do
    port = start_upstream()
    start_upstream({0, 0, 0, 0, 0, 0, 0, 1}, [:inet6], port)
    url = "http://moving.invalid:#{port}"
    {v4, v6} = {{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}}

    answer_with(fn _ -> {:ok, [v4]} end)
    assert {:ok, %{status: 200}} = bounded(url)
    assert {:ok, %{status: 200}} = bounded(url)
    assert_received {:resolved, "moving.invalid"}
    refute_received {:resolved, _}
    assert [^v4, ^v4] = peers()

    # The held request occupies the pooled connection, so the next send opens another.
    answer_with(fn _ -> {:ok, [v6]} end)
    held = Task.async(fn -> bounded(url <> "/hold") end)
    assert_receive {:holding, upstream}
    assert {:ok, %{status: 200}} = bounded(url)
    assert [^v4, ^v6] = peers()

    # A refusal applies to new connections; both pooled ones still serve.
    answer_with(fn _ -> {:error, :origin_not_permitted} end)
    send(upstream, :release)
    assert {:ok, %{status: 200}} = Task.await(held)
    assert {:ok, %{status: 200}} = bounded(url)
    assert [_reused] = peers()
  end

  test "an answer is dialed in order over IPv4 or IPv6" do
    {v4, v6} = {{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}}
    both = start_upstream()
    start_upstream(v6, [:inet6], both)

    for {name, [first | _] = answer} <- [forward: [v4, v6], reverse: [v6, v4]] do
      answer_with(fn _ -> {:ok, answer} end)
      assert {:ok, %{status: 200}} = bounded("http://#{name}.invalid:#{both}")
      assert [^first] = peers()
    end

    # Nothing listens on the IPv4 loopback at this port, so the second address serves.
    answer_with(fn _ -> {:ok, [v4, v6]} end)

    assert {:ok, %{status: 200}} =
             bounded("http://either.invalid:#{start_upstream(v6, [:inet6])}")

    assert [^v6] = peers()
  end

  @tag :tmp_dir
  test "TLS names and verifies the hostname", %{tmp_dir: tmp_dir} do
    port = start_tls_upstream("pinned.invalid", tmp_dir)

    # Upstream pools take the trusted roots at start, so this one trusts the test CA.
    finch = :"pinned_tls_#{Unique.integer()}"

    start_supervised!(
      {Finch, name: finch, pools: %{default: Lasso.Application.http_pool_options()}}
    )

    assert {:ok, %{status: 200}} = bounded("https://pinned.invalid:#{port}", finch_name: finch)
    assert_received {:resolved, "pinned.invalid"}
    assert_received {:sni, ~c"pinned.invalid"}
    assert_received {:upstream, "eth_blockNumber", "pinned.invalid:" <> _}

    # The alert name varies across OTP releases; the hostname check is the contract.
    assert {:error, %Finch.TransportError{reason: {:tls_alert, {_name, alert}}}} =
             bounded("https://other.invalid:#{port}", finch_name: finch)

    assert to_string(alert) =~ "hostname_check_failed"
    refute_received {:upstream, _, _}
  end

  defp bounded(url, opts \\ [], consumer \\ & &1) do
    body = Jason.encode!(%{jsonrpc: "2.0", method: "eth_blockNumber", params: [], id: 1})
    request = Finch.build(:post, url, [{"content-type", "application/json"}], body)
    Client.Finch.bounded_request(request, opts, consumer)
  end

  defp answer_with(resolver) do
    observer = self()

    Application.put_env(:lasso, :custom_origin_resolver, fn host ->
      send(observer, {:resolved, host})
      resolver.(host)
    end)
  end

  # Waits until each provider's head polls, named by their request ID, have ended `count` times.
  defp await_head_polls(terminals, tenant, providers, count) do
    pending =
      Map.new(providers, fn provider ->
        instance =
          Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, provider.name)

        {"block-sync:#{instance}:", count}
      end)

    await_polls(terminals, pending)
  end

  defp await_polls(_terminals, pending) when map_size(pending) == 0, do: :ok

  defp await_polls(terminals, pending) do
    {_, _, %{request_id: id}} =
      Settle.event(
        terminals,
        &(&1.request_origin == :system and poll_of(pending, &1.request_id)),
        10_000
      )

    prefix = poll_of(pending, id)

    pending =
      if pending[prefix] == 1,
        do: Map.delete(pending, prefix),
        else: Map.update!(pending, prefix, &(&1 - 1))

    await_polls(terminals, pending)
  end

  defp poll_of(pending, id) when is_binary(id),
    do: Enum.find(Map.keys(pending), &String.starts_with?(id, &1))

  defp poll_of(_pending, _id), do: nil

  defp restart_dispatch_tracker do
    tracker = Process.whereis(DispatchTracker)
    Process.exit(tracker, :kill)

    wait_until(fn ->
      Process.whereis(DispatchTracker) not in [nil, tracker] and DispatchTracker.ready?()
    end)
  end

  defp wait_until(ready?) do
    unless ready?.() do
      Process.sleep(5)
      wait_until(ready?)
    end
  end

  defp signed_hash do
    "0x" <> raw = @signed
    "0x" <> Base.encode16(ExKeccak.hash_256(Base.decode16!(raw, case: :mixed)), case: :lower)
  end

  defp peers do
    receive do
      {:peer, address} -> [address | peers()]
    after
      0 -> []
    end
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
