defmodule Lasso.Integration.LogSplitTest do
  @moduledoc """
  Wide `eth_getLogs` reads on a `split_logs: on` chain, served by local fake upstreams that hold
  one log per block, refuse ranges wider than their own limit and count every call.
  """
  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.RPC.ChainState
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  @head 50_000

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)
      method = request["method"]

      if method in ~w(eth_getLogs eth_getBlockByNumber),
        do: send(opts[:observer], {:upstream, opts[:name], method, request["params"]})

      case method do
        "eth_chainId" -> reply(conn, request, hex(opts[:chain]))
        "eth_blockNumber" -> reply(conn, request, hex(opts[:head]))
        "eth_getLogs" -> logs(conn, request, opts)
        "eth_getBlockByNumber" -> header(conn, request, opts)
        _other -> reply(conn, request, nil)
      end
    end

    defp logs(conn, request, opts) do
      [%{"fromBlock" => from, "toBlock" => to}] = request["params"]
      {from, to} = {number(from), number(to)}

      cond do
        opts[:fail] == :always ->
          send_resp(conn, 503, "unavailable")

        to - from + 1 > opts[:span] ->
          error(conn, request, -32_000, "block range too large, max is #{opts[:span]}")

        true ->
          reply(conn, request, for(n <- from..to, do: log(n, opts[:hashes].(n))))
      end
    end

    defp header(conn, request, opts) do
      [n, _full] = request["params"]
      n = number(n)
      reply(conn, request, %{"number" => hex(n), "hash" => opts[:hashes].(n)})
    end

    def log(n, hash),
      do: %{
        "address" => "0x" <> String.duplicate("aa", 20),
        "topics" => [],
        "data" => "0x",
        "blockNumber" => hex(n),
        "blockHash" => hash,
        "transactionHash" => "0x" <> String.duplicate("bb", 32),
        "transactionIndex" => "0x0",
        "logIndex" => "0x0",
        "removed" => false
      }

    def hex(n), do: "0x" <> String.downcase(Integer.to_string(n, 16))
    defp number("0x" <> hex), do: String.to_integer(hex, 16)

    defp reply(conn, request, result),
      do:
        send_resp(conn, 200, Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: result}))

    defp error(conn, request, code, message),
      do:
        send_resp(
          conn,
          200,
          Jason.encode!(%{
            jsonrpc: "2.0",
            id: request["id"],
            error: %{code: code, message: message}
          })
        )
  end

  setup do
    chain = 840_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, previous)
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
      Providers.Catalog.build_from_config()
    end)

    %{chain: chain}
  end

  test "a range no provider takes whole is read as pieces and joined in block order", %{
    chain: chain
  } do
    start(chain, "on", [{"a", 1_000}, {"b", 1_000}])

    response = get_logs(chain, 10_001, 13_000)

    assert Enum.map(response["result"], & &1["blockNumber"]) ==
             Enum.map(10_001..13_000, &Upstream.hex/1)

    calls = calls()
    assert length(calls) == 3
    assert Enum.all?(calls, fn {_name, method, _params} -> method == "eth_getLogs" end)
  end

  test "with split_logs off the same read is refused with zero calls", %{chain: chain} do
    start(chain, "off", [{"a", 1_000}, {"b", 1_000}])

    response = get_logs(chain, 10_001, 13_000)

    assert response["error"]["code"] == -32_005
    assert calls() == []
  end

  test "a read one provider takes whole is sent whole, once", %{chain: chain} do
    start(chain, "on", [{"a", 5_000}, {"b", 1_000}])

    response = get_logs(chain, 10_001, 13_000)

    assert length(response["result"]) == 3_000
    assert [{"a", "eth_getLogs", _params}] = calls()
  end

  test "a range reaching the unsettled tail reads its last block's hash before and after", %{
    chain: chain
  } do
    start(chain, "on", [{"a", 1_000}, {"b", 1_000}])

    response = get_logs(chain, @head - 2_999, @head)

    assert length(response["result"]) == 3_000
    headers = for {_name, "eth_getBlockByNumber", params} <- calls(), do: params
    assert headers == [[Upstream.hex(@head), false], [Upstream.hex(@head), false]]
  end

  test "a piece no provider can serve fails the whole read, never a shorter list", %{
    chain: chain
  } do
    start(chain, "on", [{"a", 1_000, fail: :always}, {"b", 1_000, fail: :always}])

    response = get_logs(chain, 10_001, 13_000)

    assert response["error"]
    refute response["result"]
  end

  defp start(chain, split, upstreams) do
    :ok =
      ChainHelper.put_chain("public", chain, %{
        display_name: "Log split",
        providers: [],
        block_time_ms: 2_000,
        split_logs: split
      })

    for {spec, priority} <- Enum.with_index(upstreams, 1) do
      {name, span, opts} =
        case spec do
          {name, span} -> {name, span, []}
          {name, span, opts} -> {name, span, opts}
        end

      ref = {__MODULE__, chain, name}

      {:ok, _} =
        Plug.Cowboy.http(
          Upstream,
          [
            chain: chain,
            name: name,
            span: span,
            head: @head,
            fail: opts[:fail],
            hashes: opts[:hashes] || (&canonical/1),
            observer: self()
          ],
          ref: ref,
          port: 0
        )

      on_exit(fn -> Plug.Cowboy.shutdown(ref) end)

      assert {:ok, ^name} =
               Providers.add_provider(
                 "public",
                 chain,
                 %{
                   id: name,
                   name: name,
                   priority: priority,
                   url: "http://#{name}.localhost:#{:ranch.get_port(ref)}",
                   capabilities: %{limits: %{max_block_range: span}}
                 },
                 validate: false
               )
    end

    await_head(chain)
    flush()
  end

  def canonical(n),
    do: ("0x" <> String.pad_leading(Integer.to_string(n, 16), 64, "0")) |> String.downcase()

  defp await_head(chain, attempts \\ 100) do
    case ChainState.consensus_height(chain) do
      {:ok, @head} ->
        :ok

      _not_yet when attempts > 0 ->
        Process.sleep(50)
        await_head(chain, attempts - 1)

      other ->
        flunk("no head for chain #{chain}: #{inspect(other)}")
    end
  end

  defp calls(acc \\ []) do
    receive do
      {:upstream, name, method, params} -> calls([{name, method, params} | acc])
    after
      100 -> Enum.reverse(acc)
    end
  end

  defp flush do
    receive do
      {:upstream, _name, _method, _params} -> flush()
    after
      0 -> :ok
    end
  end

  defp get_logs(chain, from, to) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    filter = %{"fromBlock" => Upstream.hex(from), "toBlock" => Upstream.hex(to)}
    request = %{jsonrpc: "2.0", id: 1, method: "eth_getLogs", params: [filter]}

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/priority/#{chain}",
        [{"content-type", "application/json"}],
        Jason.encode!(request)
      )
      |> Finch.request(Lasso.Finch)

    Jason.decode!(response.body)
  end
end
