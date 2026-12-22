defmodule Lasso.OldBlockRefusalTest do
  use ExUnit.Case, async: false

  alias Lasso.Core.Support.CredentialHealth
  alias Lasso.Providers
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  @address "0x0000000000000000000000000000000000000001"
  @old "0x7b"

  @refusals %{
    keyless_window:
      {200,
       %{
         code: -32_002,
         message:
           "keyless requests are served for the most recent 10000 blocks only; " <>
             "block 123 is older than that; use an API key for older blocks"
       }},
    recent_only:
      {200,
       %{
         code: -32_601,
         message:
           "public endpoint only serves recent blocks (last 1024). " <>
             "Register at example.com for historical / archive access."
       }},
    state_window:
      {400,
       %{
         code: -32_602,
         message: "request declined: this endpoint will not serve this request",
         data: "historical state read beyond the state window is not served by this endpoint"
       }},
    reth_window:
      {200,
       %{
         code: 4444,
         message: "pruned history unavailable: requested 123, " <> "earliest available 500"
       }},
    erigon_window:
      {200,
       %{
         code: -32_000,
         message:
           "old data not available due to pruning: requested block 123, " <>
             "history is available from block 500"
       }}
  }

  @future "0x1312d01"

  @old_reads [
    {"eth_getLogs", [%{fromBlock: @old, toBlock: @old}]},
    {"eth_getBalance", [@address, @old]}
  ]

  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)
      method = request["method"]

      cond do
        method == "eth_chainId" ->
          reply(conn, 200, request, %{result: "0x" <> Integer.to_string(opts[:chain], 16)})

        method == "eth_blockNumber" ->
          head(conn, request, opts[:head])

        method in ["eth_getLogs", "eth_getBalance"] ->
          age = age(request["params"])
          send(opts[:observer], {:called, opts[:name], method, age})

          case {age, opts[:refusal]} do
            {age, {status, error}} when age != :recent ->
              reply(conn, status, request, %{error: error})

            _served ->
              reply(conn, 200, request, %{result: result(method, opts[:name])})
          end

        true ->
          reply(conn, 200, request, %{result: "0x1312d00"})
      end
    end

    defp head(conn, request, :slow) do
      Process.sleep(10_000)
      head(conn, request, 0x1312D00)
    end

    defp head(conn, request, height),
      do: reply(conn, 200, request, %{result: "0x" <> Integer.to_string(height, 16)})

    defp age([%{"fromBlock" => block}]), do: block_age(block)
    defp age([_address, block]), do: block_age(block)
    defp age(_params), do: :recent

    defp block_age("0x7b"), do: :old
    defp block_age("0x1312d01"), do: :future
    defp block_age(_block), do: :recent

    defp result("eth_getLogs", _name), do: []
    defp result("eth_getBalance", name), do: "0x" <> Base.encode16(name, case: :lower)

    defp reply(conn, status, request, payload) do
      send_resp(
        conn,
        status,
        Jason.encode!(Map.merge(payload, %{jsonrpc: "2.0", id: request["id"]}))
      )
    end
  end

  setup do
    chain = 730_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    test_pid = self()
    handler = {__MODULE__, chain}

    :telemetry.attach_many(
      handler,
      [
        [:lasso, :error_classification, :classified],
        [:lasso, :provider, :credential_health]
      ],
      fn event, _measurements, metadata, _config -> send(test_pid, {event, metadata}) end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach(handler)
      Application.put_env(:lasso, :http_client, previous)
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
      Providers.Catalog.build_from_config()
    end)

    :ok = ChainHelper.put_chain("public", chain, %{display_name: "Old blocks", providers: []})
    %{chain: chain}
  end

  for shape <- [:keyless_window, :recent_only, :state_window] do
    describe "#{shape} refusal of an old block" do
      test "fails over to a deep route", %{chain: chain} do
        refusing = add_upstream(chain, "refusing", 1, Map.fetch!(@refusals, unquote(shape)))
        deep = add_upstream(chain, "deep", 2, nil)

        for {method, params} <- @old_reads do
          response = rpc(chain, method, params)
          assert Map.has_key?(response, "result"), inspect(response)
          assert_receive {:called, ^refusing, ^method, :old}
          assert_receive {:called, ^deep, ^method, :old}

          assert [refused, served] = response["lasso_meta"]["attempted_channels"],
                 inspect(response["lasso_meta"])

          assert Jason.encode!(refused) =~ refusing
          assert Jason.encode!(served) =~ deep
          assert refused["category"] == "capability_violation", inspect(refused)

          assert_receive {[:lasso, :error_classification, :classified],
                          %{provider_id: ^refusing, category: :capability_violation}}
        end
      end

      test "repeated refusals raise no credential alert and leave recent reads served", %{
        chain: chain
      } do
        refusing = add_upstream(chain, "refusing", 1, Map.fetch!(@refusals, unquote(shape)))
        deep = add_upstream(chain, "deep", 2, nil)

        for _round <- 1..4, {method, params} <- @old_reads do
          assert Map.has_key?(rpc(chain, method, params), "result")
        end

        :sys.get_state(CredentialHealth)

        refute_receive {[:lasso, :provider, :credential_health],
                        %{provider_id: ^refusing, status: :active}},
                       200

        recent_balance = "0x" <> Base.encode16(refusing, case: :lower)

        assert %{"result" => ^recent_balance} =
                 rpc(chain, "eth_getBalance", [@address, "latest"])

        assert %{"result" => []} = rpc(chain, "eth_getLogs", [%{fromBlock: "latest"}])
        assert_received {:called, ^refusing, "eth_getBalance", :recent}
        assert_received {:called, ^refusing, "eth_getLogs", :recent}
        refute_received {:called, ^deep, _method, :recent}
      end

      test "every route refusing returns the history refusal", %{chain: chain} do
        {_status, %{message: message}} = Map.fetch!(@refusals, unquote(shape))
        add_upstream(chain, "refusing-a", 1, Map.fetch!(@refusals, unquote(shape)))
        add_upstream(chain, "refusing-b", 2, Map.fetch!(@refusals, unquote(shape)))

        for {method, params} <- @old_reads do
          response = rpc(chain, method, params)
          assert %{"message" => ^message} = response["error"], inspect(response)
          attempts = response["lasso_meta"]["attempted_channels"]
          assert length(attempts) == 2, inspect(response["lasso_meta"])

          assert Enum.all?(attempts, &(&1["category"] == "capability_violation")),
                 inspect(response)
        end
      end
    end
  end

  for message <- ["invalid argument 1: hex string has odd length", "invalid params"] do
    test "#{message} with window data stops without trying another route", %{chain: chain} do
      refusal =
        {400,
         %{
           code: -32_602,
           message: unquote(message),
           data:
             "Public endpoint: serves the most recent 128 blocks only; " <>
               "use an API key for older blocks"
         }}

      refusing = add_upstream(chain, "refusing", 1, refusal)
      deep = add_upstream(chain, "deep", 2, nil)

      response = rpc(chain, "eth_getBalance", [@address, @old])
      assert %{"code" => -32_602} = response["error"], inspect(response)
      assert_receive {:called, ^refusing, "eth_getBalance", :old}
      refute_receive {:called, ^deep, _method, _age}, 100
    end
  end

  # With a qualified head, broad wording also leaves the send cap for a block below it.
  @below_head [
    {"missing trie node", {200, %{code: -32_000, message: "missing trie node 0x1234 (path )"}}},
    {"Erigon's pruned-history", @refusals.erigon_window}
  ]

  for {label, refusal} <- @below_head do
    test "a state read below a qualified head passes three #{label} refusals", %{chain: chain} do
      refusal = unquote(Macro.escape(refusal))

      refusers =
        for priority <- 1..3, do: add_upstream(chain, "pruned-#{priority}", priority, refusal)

      archive = add_upstream(chain, "archive", 4, nil)
      await_head(chain, :qualified)

      response = rpc(chain, "eth_getBalance", [@address, @old])
      assert %{"result" => _} = response, inspect(response)
      assert_asked_once(refusers ++ [archive], "eth_getBalance")
      assert length(response["lasso_meta"]["attempted_channels"]) == 4, inspect(response)
    end
  end

  test "an exact refusal of a block above the qualified head spends a send", %{chain: chain} do
    refusers =
      for priority <- 1..3 do
        add_upstream(chain, "pruned-#{priority}", priority, @refusals.state_window)
      end

    add_upstream(chain, "archive", 4, nil)
    await_head(chain, :qualified)

    response = rpc(chain, "eth_getBalance", [@address, @future])
    assert %{"error" => _} = response, inspect(response)
    assert_asked_once(refusers, "eth_getBalance")
    assert length(response["lasso_meta"]["attempted_channels"]) == 3, inspect(response)
  end

  # Without a usable head reference, only an exact refusal leaves the send cap.
  @head_states [
    {"before any head is known", :slow},
    {"while upstream heads disagree", :disagreeing}
  ]

  for {state, head} <- @head_states,
      shape <- [:keyless_window, :recent_only, :state_window, :reth_window, :erigon_window],
      {method, params} <- @old_reads do
    test "#{method} #{state} passes three #{shape} refusals to reach the archive", %{
      chain: chain
    } do
      {method, params, head} = {unquote(method), unquote(Macro.escape(params)), unquote(head)}
      refusal = Map.fetch!(@refusals, unquote(shape))

      refusers =
        for priority <- 1..3 do
          add_upstream(chain, "pruned-#{priority}", priority, refusal, head_at(head, priority))
        end

      archive = add_upstream(chain, "archive", 4, nil, head_at(head, 4))
      await_head(chain, head)

      response = rpc(chain, method, params)
      assert Map.has_key?(response, "result"), inspect(response)
      assert_asked_once(refusers ++ [archive], method)
      assert length(response["lasso_meta"]["attempted_channels"]) == 4, inspect(response)
    end
  end

  test "broad history wording before any head is known spends a send and stops at three", %{
    chain: chain
  } do
    refusal = {200, %{code: -32_000, message: "missing trie node 0x1234 (path )"}}

    refusers =
      for priority <- 1..3 do
        add_upstream(chain, "pruned-#{priority}", priority, refusal, :slow)
      end

    add_upstream(chain, "archive", 4, nil, :slow)

    response = rpc(chain, "eth_getBalance", [@address, @old])
    assert %{"error" => _} = response, inspect(response)
    assert_asked_once(refusers, "eth_getBalance")
    assert length(response["lasso_meta"]["attempted_channels"]) == 3, inspect(response)
  end

  defp head_at(:slow, _priority), do: :slow
  defp head_at(:disagreeing, priority), do: 0x1312D00 + priority * 1_000

  defp await_head(_chain, :slow), do: :ok

  defp await_head(chain, head) do
    qualification = if head == :qualified, do: :qualified, else: :ambiguous

    Lasso.Test.Eventually.assert_eventually(
      fn ->
        match?(
          {:ok, %{qualification: ^qualification, voter_count: 4}},
          Lasso.Providers.HeadEvidence.snapshot("public", chain)
        )
      end,
      timeout: 30_000
    )
  end

  defp assert_asked_once(providers, method) do
    for provider <- providers, do: assert_receive({:called, ^provider, ^method, _age})
    refute_receive {:called, _provider, ^method, _age}, 200
  end

  defp add_upstream(chain, name, priority, refusal, head \\ 0x1312D00) do
    id = "#{name}-#{chain}"
    ref = {__MODULE__, chain, name}

    {:ok, _} =
      Plug.Cowboy.http(
        Upstream,
        [chain: chain, name: id, refusal: refusal, head: head, observer: self()],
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

  defp rpc(chain, method, params) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    request = %{jsonrpc: "2.0", id: 1, method: method, params: params}

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/priority/#{chain}?include_meta=body",
        [{"content-type", "application/json"}],
        Jason.encode!(request)
      )
      |> Finch.request(Lasso.Finch)

    assert response.status == 200
    Jason.decode!(response.body)
  end
end
