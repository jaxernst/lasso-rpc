defmodule Lasso.HeadPollMeasureTest do
  @moduledoc """
  Throwaway measurement, not for merge. Upstream X answers head polls and fails every read;
  peer Y is healthy. For each head poll interval and client read rate it sends reads on
  `/priority` (X first) for one minute and prints how many reads reached X and failed there.
  """

  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.Providers.Catalog
  alias Lasso.Testing.ChainHelper

  @moduletag :integration
  @moduletag timeout: 240_000
  @window_ms 60_000

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, bytes, conn} = read_body(conn)
      body = Jason.decode!(bytes)
      name = opts[:name]
      method = body["method"]
      mode = Agent.get(opts[:modes], &Map.fetch!(&1, name))
      Agent.update(opts[:hits], &[{name, method, mode} | &1])

      case {mode, method} do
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
    hits = start_supervised!({Agent, fn -> [] end}, id: :hits)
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
        opts = [name: name, chain: chain, modes: modes, hits: hits]
        {:ok, _} = Plug.Cowboy.http(Upstream, opts, ref: ref, port: 0)
        id = "measure-#{chain}-#{name}"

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
    handler = "measure-#{chain}"
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler,
        [:lasso, :circuit_breaker, :open],
        fn _event, _measurements, meta, _config ->
          if meta.instance_id == instance_id and meta.transport == :http,
            do: send(test_pid, :x_opened)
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

    %{chain: chain, modes: modes, hits: hits}
  end

  for {poll_ms, read_gap_ms} <-
        [{1_000, 1_500}, {1_000, 1_000}] ++
          for(
            poll_ms <- [1_000, 5_000, 12_000],
            read_gap_ms <- [500, 100],
            do: {poll_ms, read_gap_ms}
          ) do
    @tag poll_ms: poll_ms, read_gap_ms: read_gap_ms
    test "measure poll #{poll_ms} ms, one read per #{read_gap_ms} ms", ctx do
      assert %{"result" => "a"} = rpc(ctx.chain)
      Agent.update(ctx.modes, &Map.put(&1, "a", :reads_fail))
      deadline = now() + @window_ms

      results =
        Stream.repeatedly(fn ->
          response = rpc(ctx.chain)
          Process.sleep(ctx.read_gap_ms)
          response
        end)
        |> Enum.take_while(fn _ -> now() < deadline end)

      failed_at_x =
        Enum.count(Agent.get(ctx.hits, & &1), fn {name, method, mode} ->
          name == "a" and mode == :reads_fail and
            method not in ["eth_blockNumber", "eth_chainId"]
        end)

      opens = drain_opens(0)
      served = Enum.count(results, &Map.has_key?(&1, "result"))

      IO.puts(
        "POLL_MEASURE poll_ms=#{ctx.poll_ms} read_gap_ms=#{ctx.read_gap_ms} " <>
          "reads=#{length(results)} served=#{served} x_failed_reads_per_min=#{failed_at_x} " <>
          "x_opens=#{opens}"
      )
    end
  end

  defp drain_opens(count) do
    receive do
      :x_opened -> drain_opens(count + 1)
    after
      0 -> count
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
