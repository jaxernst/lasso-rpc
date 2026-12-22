defmodule Lasso.Integration.LogAddressFilterTest do
  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  @wanted "0x" <> String.duplicate("aa", 20)
  @other_wanted "0x" <> String.duplicate("cc", 20)
  @foreign "0x" <> String.duplicate("bb", 20)

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)

      case request["method"] do
        "eth_chainId" ->
          reply(conn, request, "0x" <> Integer.to_string(opts[:chain], 16))

        "eth_getLogs" ->
          send(opts[:observer], {:get_logs, opts[:name], request["params"]})
          reply(conn, request, opts[:logs])

        _other ->
          reply(conn, request, "0x100")
      end
    end

    defp reply(conn, request, result),
      do:
        send_resp(conn, 200, Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: result}))
  end

  setup do
    chain = 730_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, previous)
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
      Providers.Catalog.build_from_config()
    end)

    :ok =
      ChainHelper.put_chain("public", chain, %{display_name: "Log address filter", providers: []})

    %{chain: chain}
  end

  test "logs inside the filter pass unchanged after one send", %{chain: chain} do
    logs = [log(@wanted, 0, "11"), log(@wanted, 1, "12")]
    add_upstreams(chain, [{"a", 1, logs}, {"b", 2, [log(@wanted, 0, "99")]}])

    assert %{"result" => ^logs} = get_logs(chain, %{"address" => @wanted})
    assert_receive {:get_logs, "a", [%{"address" => @wanted}]}
    refute_received {:get_logs, "b", _}
  end

  for {label, reply} <- [
        {"a foreign log", [{:foreign, 0, "21"}]},
        {"a foreign log ahead of a valid log at the same index",
         [{:foreign, 0, "21"}, {:wanted, 0, "11"}]},
        {"a valid log ahead of a foreign log at the same index",
         [{:wanted, 0, "11"}, {:foreign, 0, "21"}]},
        {"a foreign log beside another valid log", [{:foreign, 0, "21"}, {:wanted, 1, "12"}]}
      ] do
    test "#{label} is refused and the next provider answers", %{chain: chain} do
      backup = [log(@wanted, 0, "11")]
      add_upstreams(chain, [{"a", 1, logs(unquote(Macro.escape(reply)))}, {"b", 2, backup}])

      assert %{"result" => ^backup} = get_logs(chain, %{"address" => [@wanted]})
      assert_receive {:get_logs, "a", [%{"address" => [@wanted]}]}
      assert_receive {:get_logs, "b", [%{"address" => [@wanted]}]}
    end
  end

  test "a foreign log with no alternate is an error, not a result", %{chain: chain} do
    add_upstreams(chain, [{"a", 1, [log(@foreign, 0, "21")]}])

    response = get_logs(chain, %{"address" => @wanted})
    refute Map.has_key?(response, "result")
    assert %{"error" => %{"code" => -32_000, "message" => "Invalid upstream response"}} = response
    assert_receive {:get_logs, "a", _}
  end

  test "foreign logs from every provider exhaust the request", %{chain: chain} do
    add_upstreams(chain, [
      {"a", 1, [log(@foreign, 0, "21")]},
      {"b", 2, [log(@wanted, 0, "11"), log(@foreign, 1, "22")]}
    ])

    response = get_logs(chain, %{"address" => @wanted})
    refute Map.has_key?(response, "result")
    assert %{"error" => _} = response
    assert_receive {:get_logs, "a", _}
    assert_receive {:get_logs, "b", _}
  end

  test "a pinned provider's foreign log is an error and no other provider is sent to", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", 1, [log(@foreign, 0, "21")]}, {"b", 2, [log(@wanted, 0, "11")]}])

    response = get_logs(chain, %{"address" => @wanted}, "/rpc/provider/a/#{chain}")
    refute Map.has_key?(response, "result")
    assert %{"error" => _} = response
    assert_receive {:get_logs, "a", _}
    refute_received {:get_logs, "b", _}
  end

  test "addresses compare as bytes, whatever their hex case", %{chain: chain} do
    logs = [log(String.upcase(@wanted) |> String.replace_prefix("0X", "0x"), 0, "11")]
    add_upstreams(chain, [{"a", 1, logs}])
    filter = %{"address" => [@other_wanted, "0x" <> String.duplicate("AA", 20)]}

    assert %{"result" => ^logs} = get_logs(chain, filter)
    assert_receive {:get_logs, "a", _}
  end

  test "ambiguous address keys cannot disqualify a provider", %{chain: chain} do
    logs = [log(@other_wanted, 0, "11")]
    add_upstreams(chain, [{"a", 1, logs}, {"b", 2, []}])
    filter = %{"address" => @wanted, "ADDRESS" => @other_wanted}

    assert %{"result" => ^logs} = get_logs(chain, filter)
    assert_receive {:get_logs, "a", [%{"address" => @wanted, "ADDRESS" => @other_wanted}]}
    refute_received {:get_logs, "b", _}
  end

  for {label, filter} <- [
        {"no address", %{}},
        {"a null address", %{"address" => nil}},
        {"an empty address list", %{"address" => []}}
      ] do
    test "a filter with #{label} accepts any contract", %{chain: chain} do
      logs = [log(@foreign, 0, "21"), log(@wanted, 1, "11")]
      add_upstreams(chain, [{"a", 1, logs}, {"b", 2, []}])

      assert %{"result" => ^logs} = get_logs(chain, unquote(Macro.escape(filter)))
      assert_receive {:get_logs, "a", _}
      refute_received {:get_logs, "b", _}
    end
  end

  defp logs(reply) do
    Enum.map(reply, fn
      {:wanted, index, tx} -> log(@wanted, index, tx)
      {:foreign, index, tx} -> log(@foreign, index, tx)
    end)
  end

  defp log(address, index, tx) do
    %{
      "address" => address,
      "topics" => ["0x" <> String.duplicate("01", 32)],
      "data" => "0x",
      "blockNumber" => "0x1f4",
      "blockHash" => "0x" <> String.duplicate("02", 32),
      "transactionHash" => "0x" <> String.duplicate(tx, 32),
      "transactionIndex" => "0x0",
      "logIndex" => "0x" <> Integer.to_string(index, 16),
      "removed" => false
    }
  end

  defp add_upstreams(chain, upstreams) do
    for {name, priority, logs} <- upstreams do
      ref = {__MODULE__, chain, name}

      {:ok, _} =
        Plug.Cowboy.http(
          Upstream,
          [chain: chain, name: name, logs: logs, observer: self()],
          ref: ref,
          port: 0
        )

      on_exit(fn -> Plug.Cowboy.shutdown(ref) end)

      assert {:ok, ^name} =
               Providers.add_provider(
                 chain,
                 %{
                   id: name,
                   name: name,
                   priority: priority,
                   url: "http://127.0.0.1:#{:ranch.get_port(ref)}"
                 },
                 validate: false
               )
    end
  end

  defp get_logs(chain, filter, path \\ nil) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    path = path || "/rpc/priority/#{chain}"
    filter = Map.merge(%{"fromBlock" => "0x1f4", "toBlock" => "0x1f4"}, filter)
    request = %{jsonrpc: "2.0", id: 1, method: "eth_getLogs", params: [filter]}

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}#{path}",
        [{"content-type", "application/json"}],
        Jason.encode!(request)
      )
      |> Finch.request(Lasso.Finch)

    assert response.status == 200
    Jason.decode!(response.body)
  end
end
