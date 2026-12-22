defmodule Lasso.Harness.ResolverStallTest do
  @moduledoc """
  An origin resolver that is still answering when a send's connect timeout or deadline
  passes dialed nothing. Such a send is refused locally, for a hostname and an IP literal
  alike, and leaves the upstream's circuit alone; an upstream that itself leaves a send
  unanswered is still charged. Hostnames here end in `.invalid`, which only the resolver
  answers.
  """
  use ExUnit.Case, async: false

  alias Lasso.RPC.Transport.HTTP.Client
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant, Unique}

  @moduletag :harness
  @moduletag feature: ["core-dial-address-1"]
  @moduletag timeout: 120_000

  defmodule Upstream do
    import Plug.Conn

    def init(observer), do: observer

    def call(conn, observer) do
      {:ok, body, conn} = read_body(conn)
      send(observer, {:peer, conn.remote_ip})

      if conn.request_path == "/hold" do
        send(observer, {:holding, self()})

        receive do
          :release -> :ok
        end
      end

      request = Jason.decode!(body)
      send_resp(conn, 200, Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: "0x1"}))
    end
  end

  setup do
    previous = Application.fetch_env(:lasso, :custom_origin_resolver)
    client = Application.get_env(:lasso, :http_client)
    timeouts = Application.get_env(:lasso, :method_timeouts, %{})
    Application.put_env(:lasso, :http_client, Client.Finch)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, client)
      Application.put_env(:lasso, :method_timeouts, timeouts)

      case previous do
        {:ok, resolver} -> Application.put_env(:lasso, :custom_origin_resolver, resolver)
        :error -> Application.delete_env(:lasso, :custom_origin_resolver)
      end
    end)
  end

  test "a send still waiting on the resolver at its deadline is refused, not timed out" do
    stall(["stalled.invalid", "127.0.0.1"], 30_000)
    port = start_upstream()
    refusal = {:error, {:local_capacity_rejection, :dial_refused}}

    for url <- ["http://stalled.invalid:#{port}", "http://127.0.0.1:#{port}"] do
      assert bounded(url) == {:error, :dial_refused}
      assert Client.request(%{url: url}, "eth_blockNumber", [], timeout: 500) == refusal

      provider = Client.prepare_provider(%{url: url})
      assert Client.request(provider, "eth_blockNumber", [], timeout: 500) == refusal
    end

    refute_received {:peer, _}

    # An upstream that accepts the send and never answers still times out.
    held = "http://held.invalid:#{port}/hold"
    assert {:error, %Finch.TransportError{reason: :timeout}} = bounded(held)
    release_hold()

    assert Client.request(%{url: held}, "eth_blockNumber", [], timeout: 500) ==
             {:error, :timeout}

    release_hold()
  end

  test "a read whose resolver outlasts the connect timeout is served by the next upstream" do
    # Longer than the pool's 5 s connect timeout and shorter than the first attempt's share
    # of the read's 15 s budget.
    stall(["stalled.invalid"], 6_000)
    timeouts = Application.get_env(:lasso, :method_timeouts, %{})
    Application.put_env(:lasso, :method_timeouts, Map.put(timeouts, "eth_getBalance", 15_000))

    [stalled, allowed] = fleets = start_fleets(~w(stalled allowed))
    Fleet.script(allowed, "eth_getBalance", [], {:answer, "0x20"})
    stalled_route = hostname(stalled, "stalled.invalid")
    allowed_route = hostname(allowed, "allowed.invalid")

    # Opened with the allowed upstream first so the readiness read does not wait on the stall.
    tenant = Tenant.open!([allowed_route, stalled_route])
    terminals = Settle.listen([:lasso, :rpc, :request, :terminal])
    failures = Settle.listen([:lasso, :circuit_breaker, :failure])

    try do
      Tenant.replace!(tenant, [stalled_route, allowed_route])
      stalled_id = instance_id(tenant, stalled)

      # Each read's dial to the stalled origin ends after the connect timeout. Charged as a
      # connect failure, the third would open the circuit and the fourth would skip it.
      for n <- 1..4 do
        assert %{status: 200, body: %{"result" => "0x20"}} =
                 Rpc.call(Tenant.credentials(tenant), "eth_getBalance", ["0x#{n}", "latest"],
                   receive_timeout: 20_000
                 )

        {_, _, metadata} =
          Settle.event(
            terminals,
            &(&1.profile == tenant.profile and &1.method == "eth_getBalance" and
                &1.request_origin == :client),
            5_000
          )

        assert {metadata.candidate_admission_count, metadata.dispatch_count} == {2, 1}
      end

      refute stalled_id in http_instance_ids(failures)

      {:ok, providers} = Lasso.Providers.list_providers(tenant.profile, 31_337)
      assert Enum.find(providers, &(&1.id == stalled.name)).http_cb_state == :closed
      assert Fleet.drain(stalled) == []
    after
      Settle.unlisten(failures)
      Settle.unlisten(terminals)
      Tenant.close!(tenant)
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  # Stalls the resolver for `hosts`; every other host resolves to the IPv4 loopback.
  defp stall(hosts, stall_ms) do
    observer = self()

    Application.put_env(:lasso, :custom_origin_resolver, fn host ->
      if host in hosts do
        send(observer, {:stalled, host})
        Process.sleep(stall_ms)
      end

      {:ok, [{127, 0, 0, 1}]}
    end)
  end

  defp bounded(url) do
    body = Jason.encode!(%{jsonrpc: "2.0", method: "eth_blockNumber", params: [], id: 1})
    request = Finch.build(:post, url, [{"content-type", "application/json"}], body)
    Client.Finch.bounded_request(request, [receive_timeout: 500], & &1)
  end

  defp release_hold do
    assert_receive {:holding, upstream}, 1_000
    send(upstream, :release)
  end

  defp http_instance_ids(%{id: ref} = listener) do
    receive do
      {:surface, ^ref, _event, _measurements, %{transport: :http, instance_id: id}} ->
        [id | http_instance_ids(listener)]
    after
      0 -> []
    end
  end

  defp start_fleets(names) do
    unique = Unique.integer()
    for name <- names, do: Fleet.start!(self(), "#{name}-#{unique}")
  end

  defp instance_id(tenant, fleet),
    do: Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, fleet.name)

  defp hostname(fleet, host),
    do: %{fleet | url: String.replace(fleet.url, "127.0.0.1", host)}

  defp start_upstream do
    ref = {Upstream, make_ref()}
    {:ok, _} = Plug.Cowboy.http(Upstream, self(), ref: ref, ip: {127, 0, 0, 1}, port: 0)
    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)
    :ranch.get_port(ref)
  end
end
