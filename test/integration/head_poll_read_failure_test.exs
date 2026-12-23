defmodule Lasso.HeadPollReadFailureTest do
  @moduledoc """
  An upstream that answers head polls while it fails every read, seen through the HTTP
  endpoint and circuit telemetry. Reads arrive slowly enough that fewer than five fall between
  two polls, so a poll success that cleared the read failures would keep the circuit closed.
  """

  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.Providers.Catalog
  alias Lasso.Testing.ChainHelper

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, bytes, conn} = read_body(conn)
      body = Jason.decode!(bytes)
      name = opts[:name]
      mode = Agent.get(opts[:modes], &Map.fetch!(&1, name))

      case {mode, body["method"]} do
        {_mode, "eth_chainId"} -> reply(conn, body, "0x" <> Integer.to_string(opts[:chain], 16))
        {_mode, "eth_blockNumber"} -> reply(conn, body, "0x3")
        {:ok, _method} -> reply(conn, body, name)
        {:reads_fail, _method} -> send_resp(conn, 500, "internal error")
      end
    end

    defp reply(conn, body, result),
      do: send_resp(conn, 200, Jason.encode!(%{jsonrpc: "2.0", id: body["id"], result: result}))
  end

  setup ctx do
    chain = 900_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    modes = start_supervised!({Agent, fn -> %{"a" => :ok, "b" => :ok} end}, id: :modes)
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)

    :ok =
      ChainHelper.put_chain("public", chain, %{
        providers: [],
        head_policy: "off",
        monitoring: %{
          http_heads_interval_ms: ctx.poll_ms,
          chain_identity_interval_ms: 600_000,
          subscribe_new_heads: false
        }
      })

    upstreams =
      for {name, priority, observations} <- [{"a", 1, true}, {"b", 2, false}] do
        ref = {__MODULE__, chain, name}
        opts = [name: name, chain: chain, modes: modes]
        {:ok, _} = Plug.Cowboy.http(Upstream, opts, ref: ref, port: 0)
        id = "head-poll-#{chain}-#{name}"

        assert {:ok, ^id} =
                 Providers.add_provider(
                   chain,
                   %{
                     id: id,
                     name: name,
                     priority: priority,
                     url: "http://127.0.0.1:#{:ranch.get_port(ref)}",
                     background_observations: observations,
                     subscribe_new_heads: false
                   },
                   validate: false
                 )

        %{ref: ref, id: id}
      end

    instance_id = Catalog.lookup_instance_id("public", chain, hd(upstreams).id)
    handler = "head-poll-#{chain}"
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler,
        [:lasso, :circuit_breaker, :open],
        fn _event, _measurements, meta, _config ->
          if meta.instance_id == instance_id and meta.transport == :http,
            do: send(test_pid, {:x_opened, System.monotonic_time(:millisecond)})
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

  for poll_ms <- [1_000, 2_000] do
    @tag poll_ms: poll_ms
    test "with a #{poll_ms} ms head poll, failed reads open the circuit and polls bring it back",
         ctx do
      assert %{"result" => "a"} = rpc(ctx.chain)
      Agent.update(ctx.modes, &Map.put(&1, "a", :reads_fail))

      # About two and a half reads per poll interval: a poll success that forgot the failed
      # reads would leave at most three to count, never the five that open the circuit.
      read_gap_ms = div(ctx.poll_ms * 2, 5)

      opened =
        Enum.find_value(1..15, fn _ ->
          assert %{"result" => "b"} = rpc(ctx.chain)

          receive do
            {:x_opened, at} -> at
          after
            read_gap_ms -> nil
          end
        end)

      assert opened, "a circuit that only head polls tested never opened"

      Agent.update(ctx.modes, &Map.put(&1, "a", :ok))
      recovered_at = now()

      served_by_a =
        Enum.find_value(1..100, fn _ ->
          Process.sleep(50)
          rpc(ctx.chain)["result"] == "a" and now()
        end)

      assert served_by_a
      assert served_by_a - recovered_at < 1_050 + ctx.poll_ms + 1_000
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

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
