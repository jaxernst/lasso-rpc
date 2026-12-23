defmodule Lasso.FailingReadsDefaultRouteMeasureTest do
  @moduledoc """
  Throwaway measurement, not for merge. Upstream X answers head polls and fails every read with
  one error shape; peer Y is healthy. Reads go to the default route. Prints how many reads
  reached X in the first 2 s and in the rest of the window, per error shape and method.
  """

  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.Testing.ChainHelper

  @moduletag :integration
  @moduletag timeout: 600_000
  @window_ms 20_000
  @read_gap_ms 100

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, bytes, conn} = read_body(conn)
      body = Jason.decode!(bytes)
      name = opts[:name]
      method = body["method"]
      mode = Agent.get(opts[:modes], &Map.fetch!(&1, name))
      Agent.update(opts[:hits], &[{name, method, mode, System.monotonic_time(:millisecond)} | &1])

      case {mode, method} do
        {_mode, "eth_chainId"} -> reply(conn, body, "0x" <> Integer.to_string(opts[:chain], 16))
        {_mode, "eth_blockNumber"} -> reply(conn, body, "0x3")
        {:ok, "eth_getBalance"} -> reply(conn, body, "0x1")
        {:ok, _method} -> reply(conn, body, name)
        {:http_500_text, _} -> send_resp(conn, 500, "internal error")
        {:http_503_text, _} -> send_resp(conn, 503, "service unavailable")
        {{:rpc, code, message}, _} -> error(conn, body, code, message)
      end
    end

    defp reply(conn, body, result),
      do: send_resp(conn, 200, Jason.encode!(%{jsonrpc: "2.0", id: body["id"], result: result}))

    defp error(conn, body, code, message) do
      payload = %{jsonrpc: "2.0", id: body["id"], error: %{code: code, message: message}}
      send_resp(conn, 200, Jason.encode!(payload))
    end
  end

  setup do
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
          http_heads_interval_ms: 1_000,
          chain_identity_interval_ms: 600_000,
          subscribe_new_heads: false
        }
      })

    upstreams =
      for {name, priority} <- [{"a", 1}, {"b", 2}] do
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
                     background_observations: true,
                     subscribe_new_heads: false
                   },
                   validate: false
                 )

        %{ref: ref, id: id}
      end

    on_exit(fn ->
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

  shapes = [
    {:http_500_text, :http_500_text},
    {:http_503_text, :http_503_text},
    {:rpc_32000_internal, {:rpc, -32_000, "internal error"}},
    {:rpc_32603_internal, {:rpc, -32_603, "Internal error"}},
    {:rpc_32000_execution_aborted, {:rpc, -32_000, "execution aborted (timeout = 5s)"}}
  ]

  for {label, mode} <- shapes, method <- ["eth_getBalance", "web3_clientVersion"] do
    @tag mode: mode, label: label, method: method
    test "measure #{label} #{method}", ctx do
      for _ <- 1..20, do: rpc(ctx.chain, ctx.method) && Process.sleep(20)
      Agent.update(ctx.hits, fn _ -> [] end)
      Agent.update(ctx.modes, &Map.put(&1, "a", ctx.mode))
      start = now()
      deadline = start + @window_ms

      results =
        Stream.repeatedly(fn ->
          response = rpc(ctx.chain, ctx.method)
          Process.sleep(@read_gap_ms)
          response
        end)
        |> Enum.take_while(fn _ -> now() < deadline end)

      x_reads =
        for {"a", method, _mode, at} <- Agent.get(ctx.hits, & &1),
            method not in ["eth_blockNumber", "eth_chainId"],
            do: at - start

      early = Enum.count(x_reads, &(&1 < 2_000))
      late = Enum.count(x_reads, &(&1 >= 2_000))
      served = Enum.count(results, &Map.has_key?(&1, "result"))

      IO.puts(
        "FAILING_READS shape=#{ctx.label} method=#{ctx.method} reads=#{length(results)} " <>
          "served=#{served} x_reads_first_2s=#{early} x_reads_after_2s=#{late}"
      )
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp rpc(chain, method) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    url = "http://127.0.0.1:#{port}/rpc/profile/public/#{chain}"

    params =
      if method == "eth_getBalance",
        do: ["0x0000000000000000000000000000000000000001", "latest"],
        else: []

    body =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: System.unique_integer([:positive]),
        method: method,
        params: params
      })

    {:ok, response} =
      Finch.build(:post, url, [{"content-type", "application/json"}], body)
      |> Finch.request(Lasso.Finch, receive_timeout: 5_000)

    Jason.decode!(response.body)
  end
end
