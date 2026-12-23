defmodule Lasso.HeadPollLeftoverFailuresTest do
  @moduledoc """
  Failures a head poll should forget, seen through the HTTP endpoint and circuit telemetry. A
  poll keeps the failure count only while client failures keep arriving between polls, so
  sparse failures and a single failed poll after older failures leave every circuit closed.
  """

  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.Providers.Catalog
  alias Lasso.Testing.ChainHelper

  @poll_ms 1_000

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, bytes, conn} = read_body(conn)
      body = Jason.decode!(bytes)
      name = opts[:name]
      send(opts[:test_pid], {:hit, name, body["method"]})

      case {body["method"], mode(opts[:modes], name, body["method"])} do
        {"eth_chainId", _mode} -> reply(conn, body, "0x" <> Integer.to_string(opts[:chain], 16))
        {"eth_blockNumber", :fail_poll} -> send_resp(conn, 500, "internal error")
        {"web3_clientVersion", :reads_fail} -> send_resp(conn, 500, "internal error")
        {"web3_clientVersion", :rpc_error} -> rpc_error(conn, body)
        {"web3_clientVersion", _mode} -> reply(conn, body, name)
        {_method, _mode} -> reply(conn, body, "0x3")
      end
    end

    defp mode(modes, name, "eth_blockNumber") do
      Agent.get_and_update(modes, fn modes ->
        if modes[{:fail_poll, name}],
          do: {:fail_poll, Map.delete(modes, {:fail_poll, name})},
          else: {modes[name], modes}
      end)
    end

    defp mode(modes, name, _method), do: Agent.get(modes, &Map.fetch!(&1, name))

    defp reply(conn, body, result),
      do: send_resp(conn, 200, Jason.encode!(%{jsonrpc: "2.0", id: body["id"], result: result}))

    defp rpc_error(conn, body) do
      error = %{code: -32_603, message: "boom"}
      send_resp(conn, 200, Jason.encode!(%{jsonrpc: "2.0", id: body["id"], error: error}))
    end
  end

  setup ctx do
    chain = 900_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    names = ctx.upstreams
    modes = start_supervised!({Agent, fn -> Map.new(names, &{&1, :ok}) end}, id: :modes)
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    test_pid = self()

    :ok =
      ChainHelper.put_chain("public", chain, %{
        providers: [],
        head_policy: "off",
        monitoring: %{
          http_heads_interval_ms: @poll_ms,
          chain_identity_interval_ms: 600_000,
          subscribe_new_heads: false
        }
      })

    upstreams =
      for {name, priority} <- Enum.with_index(names, 1) do
        ref = {__MODULE__, chain, name}
        opts = [name: name, chain: chain, modes: modes, test_pid: test_pid]
        {:ok, _} = Plug.Cowboy.http(Upstream, opts, ref: ref, port: 0)
        id = "leftover-#{chain}-#{name}"

        assert {:ok, ^id} =
                 Providers.add_provider(
                   chain,
                   %{
                     id: id,
                     name: name,
                     priority: priority,
                     url: "http://127.0.0.1:#{:ranch.get_port(ref)}",
                     background_observations: name in ctx.polled,
                     subscribe_new_heads: false
                   },
                   validate: false
                 )

        %{ref: ref, id: id, name: name}
      end

    names_by_instance =
      Map.new(upstreams, &{Catalog.lookup_instance_id("public", chain, &1.id), &1.name})

    handler = "leftover-#{chain}"

    :ok =
      :telemetry.attach(
        handler,
        [:lasso, :circuit_breaker, :open],
        fn _event, _measurements, meta, _config ->
          name = names_by_instance[meta.instance_id]
          if name && meta.transport == :http, do: send(test_pid, {:opened, name})
        end,
        nil
      )

    on_exit(fn ->
      :telemetry.detach(handler)
      Application.put_env(:lasso, :http_client, previous)

      for u <- upstreams do
        Providers.remove_provider(chain, u.id)
        Plug.Cowboy.shutdown(u.ref)
      end

      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
    end)

    %{chain: chain, modes: modes}
  end

  @tag upstreams: ["x", "y", "z"], polled: ["x", "y", "z"]
  test "sparse errors that every upstream returns open no circuit", ctx do
    assert %{"result" => "x"} = rpc(ctx.chain)
    Agent.update(ctx.modes, &Map.new(&1, fn {name, _mode} -> {name, :rpc_error} end))

    for _ <- 1..5 do
      flush_hits()
      assert %{"error" => _error} = rpc(ctx.chain)
      assert_received {:hit, "x", "web3_clientVersion"}
      assert_received {:hit, "y", "web3_clientVersion"}
      assert_received {:hit, "z", "web3_clientVersion"}
      await_polls(["x", "y", "z"], 3)
    end

    refute_receive {:opened, _name}, 500
  end

  @tag upstreams: ["a", "b"], polled: ["a"]
  test "a failed poll after older failed reads opens no circuit", ctx do
    assert %{"result" => "a"} = rpc(ctx.chain)
    Agent.update(ctx.modes, &Map.put(&1, "a", :reads_fail))
    for _ <- 1..4, do: assert(%{"result" => "b"} = rpc(ctx.chain))

    Agent.update(ctx.modes, &Map.put(&1, "a", :ok))
    flush_hits()
    await_polls(["a"], 3)

    Agent.update(ctx.modes, &Map.put(&1, {:fail_poll, "a"}, true))
    await_polls(["a"], 2)

    refute_receive {:opened, _name}, 500
  end

  @tag upstreams: ["a"], polled: ["a"]
  test "polls that fail every other time open no circuit on an idle provider", ctx do
    flush_hits()

    for _ <- 1..6 do
      Agent.update(ctx.modes, &Map.put(&1, {:fail_poll, "a"}, true))
      await_polls(["a"], 2)
    end

    refute_receive {:opened, _name}, 500
  end

  defp await_polls(names, count) do
    for name <- names, _ <- 1..count do
      assert_receive {:hit, ^name, "eth_blockNumber"}, @poll_ms * 3
    end

    Process.sleep(100)
  end

  defp flush_hits do
    receive do
      {:hit, _name, _method} -> flush_hits()
    after
      0 -> :ok
    end
  end

  defp rpc(chain) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    url = "http://127.0.0.1:#{port}/rpc/profile/public/priority/#{chain}"

    body =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: System.unique_integer([:positive]),
        method: "web3_clientVersion",
        params: []
      })

    {:ok, response} =
      Finch.build(:post, url, [{"content-type", "application/json"}], body)
      |> Finch.request(Lasso.Finch, receive_timeout: 5_000)

    Jason.decode!(response.body)
  end
end
