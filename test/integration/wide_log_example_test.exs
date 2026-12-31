defmodule Lasso.Integration.WideLogExampleTest do
  @moduledoc """
  A 100-block `eth_getLogs` read through one provider that takes 10 blocks at a time, over HTTP
  on a `log_ranges: split` chain: the smallest example of a split read. `LogSplitTest` covers the
  rest. The provider is a fake on 127.0.0.1, so its limit and wording are not a real plan's.
  """
  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.RPC.ChainState
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  @head 50_000
  @from 10_001
  @to 10_100
  @widest 10

  # Holds one log per block, reports each log read, and refuses one wider than its limit. The
  # read holding `broken` always fails, and the read holding `slow` answers last.
  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)

      case answer(request["method"], request["params"], opts) do
        :unavailable ->
          send_resp(conn, 503, "unavailable")

        answer ->
          reply = Map.merge(%{jsonrpc: "2.0", id: request["id"]}, answer)

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(reply))
      end
    end

    defp answer("eth_chainId", _params, opts), do: %{result: hex(opts[:chain])}
    defp answer("eth_blockNumber", _params, opts), do: %{result: hex(opts[:head])}

    defp answer("eth_getBlockByNumber", [number, _full], _opts),
      do: %{result: %{"number" => number, "hash" => hash(number(number))}}

    defp answer("eth_getLogs", [%{"fromBlock" => from, "toBlock" => to}], opts) do
      range = number(from)..number(to)
      send(opts[:test_pid], {:asked, range})
      if opts[:slow] in range, do: Process.sleep(150)

      cond do
        Range.size(range) > opts[:widest] ->
          %{error: %{code: -32_000, message: "block range too large, max is #{opts[:widest]}"}}

        opts[:broken] in range ->
          :unavailable

        true ->
          send(opts[:test_pid], {:served, range})
          %{result: Enum.map(range, &log/1)}
      end
    end

    defp answer(_method, _params, _opts), do: %{result: nil}

    defp log(n),
      do: %{
        "address" => "0x" <> String.duplicate("aa", 20),
        "topics" => [],
        "data" => "0x",
        "blockNumber" => hex(n),
        "blockHash" => hash(n),
        "transactionHash" => "0x" <> String.duplicate("bb", 32),
        "transactionIndex" => "0x0",
        "logIndex" => "0x0",
        "removed" => false
      }

    def hex(n), do: "0x" <> String.downcase(Integer.to_string(n, 16))

    defp hash(n),
      do: "0x" <> String.pad_leading(String.downcase(Integer.to_string(n, 16)), 64, "0")

    defp number("0x" <> hex), do: String.to_integer(hex, 16)
  end

  setup do
    chain = 940_000_000 + rem(System.unique_integer([:positive]), 10_000_000)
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

  test "is read in ranges the provider takes, which cover it once and join in block order", %{
    chain: chain
  } do
    # The first range answers last, so rows joined as they arrive would be out of order.
    start(chain, slow: @from)
    reply = get_logs(chain)

    assert Enum.map(reply["result"], & &1["blockNumber"]) ==
             Enum.map(@from..@to, &Upstream.hex/1)

    asked = received(:asked)
    assert Enum.all?(asked, &(Range.size(&1) <= @widest))
    assert asked |> Enum.sort() |> Enum.flat_map(&Enum.to_list/1) == Enum.to_list(@from..@to)
  end

  test "ends in an error with no rows when one of its ranges can't be read", %{chain: chain} do
    start(chain, broken: @from + 54)
    reply = get_logs(chain)

    assert reply["error"]
    refute Map.has_key?(reply, "result")
    # Other ranges had been read by then, so there were rows to leave out.
    assert received(:served) != []
  end

  defp start(chain, opts) do
    :ok =
      ChainHelper.put_chain("public", chain, %{
        display_name: "Wide log example",
        providers: [],
        block_time_ms: 2_000,
        log_ranges: "split",
        verify_logs: "off"
      })

    ref = {__MODULE__, chain}
    opts = [chain: chain, head: @head, widest: @widest, test_pid: self()] ++ opts
    {:ok, _} = Plug.Cowboy.http(Upstream, opts, ref: ref, port: 0)
    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)

    {:ok, "only"} =
      Providers.add_provider(
        "public",
        chain,
        %{
          id: "only",
          name: "Only",
          priority: 1,
          url: "http://127.0.0.1:#{:ranch.get_port(ref)}",
          capabilities: %{limits: %{max_block_range: @widest}}
        },
        validate: false
      )

    await_head(chain)
  end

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

  defp received(kind, acc \\ []) do
    receive do
      {^kind, range} -> received(kind, [range | acc])
    after
      100 -> Enum.reverse(acc)
    end
  end

  defp get_logs(chain) do
    url = "http://127.0.0.1:#{LassoWeb.Endpoint.config(:http)[:port]}/rpc/priority/#{chain}"
    filter = %{"fromBlock" => Upstream.hex(@from), "toBlock" => Upstream.hex(@to)}
    body = Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "eth_getLogs", params: [filter]})

    {:ok, response} =
      Finch.build(:post, url, [{"content-type", "application/json"}], body)
      |> Finch.request(Lasso.Finch, receive_timeout: 15_000)

    Jason.decode!(response.body)
  end
end
