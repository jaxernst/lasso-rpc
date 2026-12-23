defmodule Lasso.Integration.LogFilterTest do
  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.RPC.Transport.WebSocket.Client
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  @wanted "0x" <> String.duplicate("aa", 20)
  @other_wanted "0x" <> String.duplicate("cc", 20)
  @foreign "0x" <> String.duplicate("bb", 20)
  @topic "0x" <> String.duplicate("01", 32)
  @wrong_topic "0x" <> String.duplicate("03", 32)
  @block_hash "0x" <> String.duplicate("02", 32)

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

  defmodule Socket do
    def handle_connect(_connection, owner), do: {:ok, owner}
    def handle_cast({:send, payload}, owner), do: {:reply, {:text, Jason.encode!(payload)}, owner}
    def handle_info(_message, owner), do: {:ok, owner}
    def handle_disconnect(_reason, owner), do: {:ok, owner}

    def handle_frame({:text, body}, owner) do
      send(owner, {:frame, Jason.decode!(body)})
      {:ok, owner}
    end

    def handle_frame(_frame, owner), do: {:ok, owner}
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
      ChainHelper.put_chain("public", chain, %{display_name: "Log filter", providers: []})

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

  # The breaker opens after five consecutive failures and is shared by every method and
  # caller, while a mismatch depends on one caller's filter.
  test "repeated foreign logs never block the provider for other requests", %{chain: chain} do
    add_upstreams(chain, [{"a", 1, [log(@foreign, 0, "21")]}])

    for _ <- 1..8 do
      response = get_logs(chain, %{"address" => @wanted})
      assert %{"error" => %{"message" => "Invalid upstream response"}} = response
      assert_receive {:get_logs, "a", _}
    end

    {response, _} = rpc(chain, balance_request(1), nil)
    assert response["result"] == "0x100"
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

  for {label, filter, wrong} <- [
        {"a wrong topic behind a good row", %{"topics" => [@topic]},
         %{"topics" => [@wrong_topic]}},
        {"a topic outside an OR list",
         %{"topics" => [[@wrong_topic, @topic]], "address" => @wanted},
         %{"topics" => ["0x" <> String.duplicate("04", 32)]}},
        {"a row short of a named topic position", %{"topics" => [nil, @topic]},
         %{"topics" => [@topic]}},
        {"a row below fromBlock", %{}, %{"blockNumber" => "0x1f3"}},
        {"a row above toBlock", %{"toBlock" => "0x01f4"}, %{"blockNumber" => "0x1f5"}},
        {"a row from another block", %{"blockHash" => @block_hash},
         %{"blockHash" => "0x" <> String.duplicate("05", 32)}}
      ] do
    test "#{label} is refused and the next provider answers", %{chain: chain} do
      filter = unquote(Macro.escape(filter))
      good = log(@wanted, 0, "11")
      wrong = Map.merge(log(@wanted, 1, "12"), unquote(Macro.escape(wrong)))
      backup = [good]
      add_upstreams(chain, [{"a", 1, [good, wrong]}, {"b", 2, backup}])

      {response, _} = get_logs_meta(chain, filter, "body")
      assert response["result"] == backup
      assert response["lasso_meta"]["selected_provider"]["id"] == "b"
      assert_receive {:get_logs, "a", _}
      assert_receive {:get_logs, "b", _}
    end
  end

  test "a row injected into an empty answer is refused", %{chain: chain} do
    add_upstreams(chain, [
      {"a", 1, [log(@wanted, 0, "11", %{"topics" => [@wrong_topic]})]},
      {"b", 2, []}
    ])

    assert %{"result" => []} = get_logs(chain, %{"address" => @wanted, "topics" => [@topic]})
    assert_receive {:get_logs, "a", _}
    assert_receive {:get_logs, "b", _}
  end

  test "wrong rows from every provider exhaust the request", %{chain: chain} do
    add_upstreams(chain, [
      {"a", 1, [log(@wanted, 0, "11", %{"topics" => [@wrong_topic]})]},
      {"b", 2, [log(@wanted, 0, "11", %{"blockNumber" => "0x1f5"})]}
    ])

    response = get_logs(chain, %{"topics" => [@topic]})
    refute Map.has_key?(response, "result")
    assert %{"error" => %{"message" => "Invalid upstream response"}} = response
    assert_receive {:get_logs, "a", _}
    assert_receive {:get_logs, "b", _}
  end

  for {label, filter} <- [
        {"an empty topic alternative list", %{"topics" => [[]]}},
        {"a null among topic alternatives", %{"topics" => [[@wrong_topic, nil]]}},
        {"a case variant of the topics key", %{"topics" => [@wrong_topic], "Topics" => [@topic]}},
        {"a case variant of a bound", %{"fromBlock" => "0x1f5", "FromBlock" => "0x1"}},
        {"tag bounds", %{"fromBlock" => "latest", "toBlock" => "pending"}}
      ] do
    test "#{label} cannot disqualify a provider", %{chain: chain} do
      logs = [log(@wanted, 0, "11")]
      add_upstreams(chain, [{"a", 1, logs}, {"b", 2, []}])

      assert %{"result" => ^logs} = get_logs(chain, unquote(Macro.escape(filter)))
      assert_receive {:get_logs, "a", _}
      refute_received {:get_logs, "b", _}
    end
  end

  test "rows in every accepted spelling pass after one send", %{chain: chain} do
    logs = [
      log(@wanted, 0, "11", %{
        "topics" => [String.upcase(@topic) |> String.replace_prefix("0X", "0x"), @wrong_topic]
      }),
      log(@wanted, 1, "12", %{"blockNumber" => "0x01f4", "removed" => true})
    ]

    add_upstreams(chain, [{"a", 1, logs}, {"b", 2, []}])

    filter = %{"address" => @wanted, "topics" => [[@wrong_topic, @topic]]}
    assert %{"result" => ^logs} = get_logs(chain, filter)
    assert_receive {:get_logs, "a", _}
    refute_received {:get_logs, "b", _}
  end

  describe "client metadata" do
    for {label, filter, served, match} <- [
          {"logs inside the filter", %{"address" => @wanted, "topics" => [@topic]},
           [{:wanted, 0, "11"}], "matched"},
          {"an empty result", %{"address" => [@wanted]}, [], "matched"},
          {"a filter without addresses", %{}, [{:foreign, 0, "21"}], "matched"},
          {"a tag bound", %{"address" => @wanted, "toBlock" => "latest"}, [{:wanted, 0, "11"}],
           "partial"},
          {"a log without an address", %{"address" => @wanted}, :no_address, "partial"},
          {"ambiguous address keys", %{"address" => @wanted, "ADDRESS" => @foreign},
           [{:foreign, 0, "21"}], "partial"},
          {"a filter with nothing checkable", %{"fromBlock" => "latest", "toBlock" => "latest"},
           [{:foreign, 0, "21"}], "unverified"}
        ] do
      test "#{label} reports #{match} filter match on headers and body", %{
        chain: chain
      } do
        add_upstreams(chain, [{"a", 1, served(unquote(Macro.escape(served)))}])
        filter = unquote(Macro.escape(filter))

        for mode <- ["headers", "body"] do
          {response, header} = get_logs_meta(chain, filter, mode)
          meta = if mode == "body", do: response["lasso_meta"], else: header

          assert meta["log_check"] == log_check(unquote(match))
          assert response["result"] == served(unquote(Macro.escape(served)))
          refute_body_free(meta)
        end
      end
    end

    test "a refused primary lends nothing to the fallback that answers", %{chain: chain} do
      add_upstreams(chain, [
        {"a", 1, [log(@wanted, 0, "11"), log(@foreign, 1, "21")]},
        {"b", 2, served(:no_address)}
      ])

      {response, _} = get_logs_meta(chain, %{"address" => @wanted}, "body")
      assert response["result"] == served(:no_address)
      assert response["lasso_meta"]["selected_provider"]["id"] == "b"
      assert response["lasso_meta"]["log_check"] == log_check("partial")
      refute_body_free(response["lasso_meta"])
    end

    test "other methods and requests without metadata carry no log check", %{chain: chain} do
      logs = [log(@wanted, 0, "11")]
      add_upstreams(chain, [{"a", 1, logs}])

      {response, _} = rpc(chain, balance_request(1), "body")
      assert response["result"] == "0x100"
      refute Map.has_key?(response["lasso_meta"], "log_check")

      {response, headers} = rpc(chain, logs_request(1, %{"address" => @wanted}), nil)
      assert response == %{"jsonrpc" => "2.0", "id" => 1, "result" => logs}
      refute List.keymember?(headers, "x-lasso-meta", 0)
    end

    test "each batch item reports its own check", %{chain: chain} do
      add_upstreams(chain, [{"a", 1, [log(@wanted, 0, "11")]}])

      batch = [
        logs_request(1, %{"address" => @wanted}),
        logs_request(2, %{}),
        logs_request(3, %{"address" => @wanted, "Address" => @wanted}),
        balance_request(4)
      ]

      expected = [log_check("matched"), log_check("matched"), log_check("partial"), nil]

      {items, _} = rpc(chain, batch, "body")
      items = Enum.sort_by(items, & &1["id"])
      assert Enum.map(items, & &1["lasso_meta"]["log_check"]) == expected

      # Four items' metadata exceeds the header limit, so headers mode carries two.
      {_items, headers} = rpc(chain, [hd(batch), List.last(batch)], "headers")
      {_, encoded} = List.keyfind(headers, "x-lasso-meta", 0)
      metas = encoded |> Base.url_decode64!(padding: false) |> Jason.decode!()
      assert Enum.map(metas, & &1["log_check"]) == [hd(expected), List.last(expected)]
      Enum.each(metas, &refute_body_free/1)
    end

    test "a WebSocket notification reports the check", %{chain: chain} do
      add_upstreams(chain, [{"a", 1, [log(@wanted, 0, "11")]}])
      port = LassoWeb.Endpoint.config(:http)[:port]
      url = "ws://127.0.0.1:#{port}/ws/rpc/priority/#{chain}"
      assert {:ok, socket} = Client.start_link(url, Socket, self())

      for {id, filter, match} <- [
            {7, %{"address" => @wanted}, "matched"},
            {8, %{"ADDRESS" => @wanted}, "partial"}
          ] do
        Client.cast(socket, {:send, Map.put(logs_request(id, filter), "lasso_meta", "notify")})
        assert_receive {:frame, %{"id" => ^id, "result" => [_]}}, 5_000
        assert_receive {:frame, %{"method" => "lasso_meta", "params" => meta}}, 5_000
        assert meta["log_check"] == log_check(match)
        refute_body_free(meta)
      end

      GenServer.stop(socket)
    end
  end

  describe "host reply rewrite and outcome" do
    setup do
      previous =
        for key <- [:reply_callback, :outcome_callback, :observability],
            do: {key, Application.fetch_env(:lasso, key)}

      on_exit(fn ->
        for {key, value} <- previous do
          case value do
            {:ok, value} -> Application.put_env(:lasso, key, value)
            :error -> Application.delete_env(:lasso, key)
          end
        end
      end)

      :ok
    end

    test "the Outcome records the served reply's check and stays body-free", %{chain: chain} do
      test_pid = self()
      Application.put_env(:lasso, :outcome_callback, &send(test_pid, {:outcome, &1}))
      add_upstreams(chain, [{"a", 1, [log(@wanted, 0, "11")]}])

      {_response, _} = rpc(chain, logs_request(1, %{"address" => @wanted}), nil)
      assert_receive {:outcome, %{method: "eth_getLogs"} = outcome}, 5_000
      assert outcome.log_filter_check == :matched
      refute_body_free(inspect(outcome))

      {_response, _} = rpc(chain, balance_request(2), nil)
      assert_receive {:outcome, %{method: "eth_getBalance"} = outcome}, 5_000
      refute Map.has_key?(outcome, :log_filter_check)
    end

    test "a host-rewritten answer is unverified and a host-built error has no check", %{
      chain: chain
    } do
      add_upstreams(chain, [{"a", 1, [log(@wanted, 0, "11")]}])

      Application.put_env(:lasso, :reply_callback, fn
        {:ok, _served}, %{method: "eth_getLogs", request_id: 2} ->
          {:error, %Lasso.JSONRPC.Error{code: -32_000, message: "withheld"}}

        {:ok, _served}, %{method: "eth_getLogs"} ->
          {:ok, []}

        reply, _context ->
          reply
      end)

      for mode <- ["headers", "body"] do
        {response, header} = get_logs_meta(chain, %{"address" => @wanted}, mode)
        meta = if mode == "body", do: response["lasso_meta"], else: header
        assert response["result"] == []
        assert meta["log_check"] == log_check("unverified")
      end

      {response, _} = rpc(chain, logs_request(2, %{"address" => @wanted}), "body")
      assert response["error"]["message"] == "withheld"
      refute Map.has_key?(response["lasso_meta"], "log_check")

      {items, _} = rpc(chain, [logs_request(1, %{"address" => @wanted})], "body")
      assert [%{"result" => [], "lasso_meta" => %{"log_check" => check}}] = items
      assert check == log_check("unverified")

      port = LassoWeb.Endpoint.config(:http)[:port]
      url = "ws://127.0.0.1:#{port}/ws/rpc/priority/#{chain}"
      assert {:ok, socket} = Client.start_link(url, Socket, self())
      request = &Map.put(logs_request(&1, %{"address" => @wanted}), "lasso_meta", "notify")

      Client.cast(socket, {:send, request.(7)})
      assert_receive {:frame, %{"id" => 7, "result" => []}}, 5_000
      assert_receive {:frame, %{"method" => "lasso_meta", "params" => meta}}, 5_000
      assert meta["log_check"] == log_check("unverified")

      Client.cast(socket, {:send, [request.(8)]})
      assert_receive {:frame, [%{"id" => 8, "result" => []}]}, 5_000
      assert_receive {:frame, %{"method" => "lasso_meta", "params" => meta}}, 5_000
      assert meta["log_check"] == log_check("unverified")

      GenServer.stop(socket)
    end

    test "metadata too large for a header leaves the answer unchanged", %{chain: chain} do
      Application.put_env(:lasso, :observability, max_meta_header_bytes: 64)
      logs = [log(@wanted, 0, "11")]
      add_upstreams(chain, [{"a", 1, logs}])

      {response, headers} = rpc(chain, logs_request(1, %{"address" => @wanted}), "headers")
      assert response == %{"jsonrpc" => "2.0", "id" => 1, "result" => logs}
      refute List.keymember?(headers, "x-lasso-meta", 0)
      assert List.keymember?(headers, "x-lasso-request-id", 0)
    end
  end

  defp log_check(match) do
    %{
      "filter_match" => match,
      "completeness" => "unverified",
      "log_contents" => "unverified",
      "canonicality" => "unverified",
      "verify_logs" => "off"
    }
  end

  defp refute_body_free(meta) when is_binary(meta) do
    encoded = String.downcase(meta)

    for address <- [@wanted, @other_wanted, @foreign] do
      refute String.contains?(encoded, String.trim_leading(address, "0x"))
    end

    for value <- [@topic, @wrong_topic, @block_hash, "0x" <> String.duplicate("11", 32)] do
      refute String.contains?(encoded, String.trim_leading(value, "0x"))
    end
  end

  defp refute_body_free(meta), do: refute_body_free(Jason.encode!(meta))

  defp served(:no_address), do: [Map.delete(log(@wanted, 0, "11"), "address")]
  defp served(reply), do: logs(reply)

  defp logs_request(id, filter) do
    filter = with_bounds(filter)
    %{jsonrpc: "2.0", id: id, method: "eth_getLogs", params: [filter]}
  end

  defp with_bounds(%{"blockHash" => _} = filter), do: filter
  defp with_bounds(filter), do: Map.merge(%{"fromBlock" => "0x1f4", "toBlock" => "0x1f4"}, filter)

  defp balance_request(id) do
    params = ["0x" <> String.duplicate("0", 40), "latest"]
    %{jsonrpc: "2.0", id: id, method: "eth_getBalance", params: params}
  end

  defp get_logs_meta(chain, filter, mode) do
    {response, headers} = rpc(chain, logs_request(1, filter), mode)

    header =
      case List.keyfind(headers, "x-lasso-meta", 0) do
        {_, encoded} -> encoded |> Base.url_decode64!(padding: false) |> Jason.decode!()
        nil -> nil
      end

    {response, header}
  end

  defp rpc(chain, request, mode) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    query = if mode, do: "?include_meta=#{mode}", else: ""

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/priority/#{chain}#{query}",
        [{"content-type", "application/json"}],
        Jason.encode!(request)
      )
      |> Finch.request(Lasso.Finch)

    assert response.status == 200
    {Jason.decode!(response.body), response.headers}
  end

  defp logs(reply) do
    Enum.map(reply, fn
      {:wanted, index, tx} -> log(@wanted, index, tx)
      {:foreign, index, tx} -> log(@foreign, index, tx)
    end)
  end

  defp log(address, index, tx, overrides \\ %{}) do
    %{
      "address" => address,
      "topics" => [@topic, @topic],
      "data" => "0x",
      "blockNumber" => "0x1f4",
      "blockHash" => @block_hash,
      "transactionHash" => "0x" <> String.duplicate(tx, 32),
      "transactionIndex" => "0x0",
      "logIndex" => "0x" <> Integer.to_string(index, 16),
      "removed" => false
    }
    |> Map.merge(overrides)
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
    filter = with_bounds(filter)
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
