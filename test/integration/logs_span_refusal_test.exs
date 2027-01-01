defmodule Lasso.LogsSpanRefusalTest do
  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  @head 0x1312D00
  @node_span 10_000

  # go-ethereum's refusal of a log range wider than its --rpc.rangelimit.
  @geth_refusal %{code: -32_000, message: "exceed maximum block range: 10000"}

  @plan_span 5
  @plan_refusal %{
    code: -32_600,
    message: "eth_getLogs is limited to a 5 range, upgrade your plan to increase the limit"
  }

  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)

      case request["method"] do
        "eth_chainId" ->
          reply(conn, request, %{result: "0x" <> Integer.to_string(opts[:chain], 16)})

        "eth_getLogs" ->
          send(opts[:observer], {:called, opts[:name]})
          [%{"fromBlock" => from, "toBlock" => to}] = request["params"]

          if opts[:span] && quantity(to) - quantity(from) + 1 > opts[:span],
            do: reply(conn, request, %{error: opts[:refusal]}),
            else: reply(conn, request, %{result: []})

        _other ->
          reply(conn, request, %{result: "0x1312d00"})
      end
    end

    defp quantity("0x" <> hex), do: String.to_integer(hex, 16)

    defp reply(conn, request, payload) do
      send_resp(
        conn,
        200,
        Jason.encode!(Map.merge(payload, %{jsonrpc: "2.0", id: request["id"]}))
      )
    end
  end

  setup do
    chain = 740_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, previous)
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
      Providers.Catalog.build_from_config()
    end)

    :ok = ChainHelper.put_chain("public", chain, %{display_name: "Log spans", providers: []})
    %{chain: chain}
  end

  for {label, span, refusal} <- [
        {"a node refusing wide logs in geth's words", @node_span, @geth_refusal},
        {"a provider refusing wide logs for its plan", @plan_span, @plan_refusal}
      ] do
    test "#{label} is learned, so wide reads skip it and narrow ones do not", %{chain: chain} do
      assert_span_learned(chain, unquote(span), unquote(Macro.escape(refusal)))
    end
  end

  defp assert_span_learned(chain, span, refusal) do
    node = add_upstream(chain, "node", 1, span: span, refusal: refusal)
    archive = add_upstream(chain, "archive", 2, [])
    await_reference_head(chain)

    {outcome, walks} =
      Enum.reduce_while(1..8, {:walked, []}, fn read, {:walked, walks} ->
        assert %{"result" => []} = rpc(chain, logs(read * 10, 50_000))

        case drain_calls() do
          [^archive] -> {:halt, {:archive_first, walks}}
          called -> {:cont, {:walked, [called | walks]}}
        end
      end)

    assert outcome == :archive_first, inspect(Enum.reverse(walks))
    assert [_ | _] = walks
    assert Enum.all?(walks, &(&1 == [node, archive])), inspect(Enum.reverse(walks))

    # The refusals neither rest the provider nor open its circuit.
    for blocks <- [span, 1] do
      assert %{"result" => []} = rpc(chain, logs(5, blocks))
      assert drain_calls() == [node]
    end
  end

  defp logs(offset, blocks) do
    from = @head - 60_000 + offset

    [
      %{
        fromBlock: "0x" <> Integer.to_string(from, 16),
        toBlock: "0x" <> Integer.to_string(from + blocks - 1, 16)
      }
    ]
  end

  defp drain_calls do
    receive do
      {:called, name} -> [name | drain_calls()]
    after
      0 -> []
    end
  end

  defp await_reference_head(chain) do
    Lasso.Test.Eventually.assert_eventually(
      fn ->
        match?(
          {:ok, %{qualification: :qualified, reference_height: height}}
          when is_integer(height) and height > 0,
          Lasso.Providers.HeadEvidence.snapshot("public", chain)
        )
      end,
      timeout: 30_000
    )
  end

  defp add_upstream(chain, name, priority, opts) do
    id = "#{name}-#{chain}"
    ref = {__MODULE__, chain, name}

    {:ok, _} =
      Plug.Cowboy.http(
        Upstream,
        [chain: chain, name: id, observer: self()] ++ opts,
        ref: ref,
        port: 0
      )

    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)

    assert {:ok, ^id} =
             Providers.add_provider(
               chain,
               %{
                 id: id,
                 name: name,
                 priority: priority,
                 url: "http://127.0.0.1:#{:ranch.get_port(ref)}"
               },
               validate: false
             )

    id
  end

  defp rpc(chain, params) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    request = %{jsonrpc: "2.0", id: 1, method: "eth_getLogs", params: params}

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/priority/#{chain}",
        [{"content-type", "application/json"}],
        Jason.encode!(request)
      )
      |> Finch.request(Lasso.Finch)

    assert response.status == 200
    Jason.decode!(response.body)
  end
end
