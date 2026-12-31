defmodule Lasso.Integration.OneKeyJourneyTest do
  @moduledoc """
  The first run with one key: an empty directory gets the shipped public profile,
  `LASSO_PROVIDERS` names one account, and requests go to `/rpc/<chain>`.

  The shipped `alchemy` row is used as it is, except that its address points at a fake on
  127.0.0.1 and it has no WebSocket. The key is made up and nothing leaves the machine, so
  this says nothing about what a real key is entitled to.
  """
  use ExUnit.Case, async: false

  alias Lasso.Config.Backend.File, as: FileBackend
  alias Lasso.Config.{ConfigStore, ProviderTable}
  alias Lasso.Operator.Commands
  alias Lasso.Providers.ChainSleep

  @moduletag :integration
  @moduletag :tmp_dir
  @moduletag timeout: 60_000

  @key "madeupONEKEY0123456789abcdef"
  @address "0x0000000000000000000000000000000000000001"
  @widest 10

  # Answers `/<network>/v2/<key>` and reports each call to the test. It refuses a log range
  # wider than its limit, as a provider with a block cap does.
  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      %{"id" => id, "method" => method} = request = Jason.decode!(body)
      [network, "v2", key] = conn.path_info
      send(opts[:test_pid], {:hit, network, key, method, request["params"]})

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(
        200,
        Jason.encode!(
          Map.merge(
            %{jsonrpc: "2.0", id: id},
            answer(method, request["params"], opts[:chain_ids][network], opts[:widest])
          )
        )
      )
    end

    defp answer("eth_chainId", _params, chain_id, _widest), do: %{result: hex(chain_id)}
    defp answer("eth_blockNumber", _params, _chain_id, _widest), do: %{result: hex(50_000)}

    # Each network has its own balance, so a reply shows which one answered.
    defp answer("eth_getBalance", _params, chain_id, _widest), do: %{result: hex(chain_id * 2)}

    defp answer("eth_getLogs", [%{"fromBlock" => from, "toBlock" => to}], _chain_id, widest) do
      if number(to) - number(from) + 1 > widest,
        do: %{error: %{code: -32_000, message: "block range too large, max is #{widest}"}},
        else: %{result: []}
    end

    defp answer(_method, _params, _chain_id, _widest), do: %{result: nil}

    def hex(n), do: "0x" <> String.downcase(Integer.to_string(n, 16))
    defp number("0x" <> hex), do: String.to_integer(hex, 16)
  end

  setup %{tmp_dir: dir} do
    row = ProviderTable.fetch("alchemy")
    chain_ids = Map.new(row.chains, fn {name, network} -> {network, chain_id(name)} end)
    ref = {__MODULE__, :upstream}

    {:ok, _} =
      Plug.Cowboy.http(Upstream, [chain_ids: chain_ids, widest: @widest, test_pid: self()],
        ref: ref,
        port: 0
      )

    original_store = :sys.get_state(ConfigStore)

    saved =
      for key <- [:provider_table, :http_client], do: {key, Application.get_env(:lasso, key)}

    :ets.delete_all_objects(ChainSleep)

    on_exit(fn ->
      System.delete_env("LASSO_PROVIDERS")
      :ets.delete_all_objects(ChainSleep)

      for {key, value} <- saved do
        if value,
          do: Application.put_env(:lasso, key, value),
          else: Application.delete_env(:lasso, key)
      end

      TestHelper.restore_config_store_backend(original_store)
      ConfigStore.reload()
      TestHelper.restore_config_store_backend(original_store)
      Plug.Cowboy.shutdown(ref)
      TestHelper.forget_chain_sleep()
    end)

    http = "http://127.0.0.1:#{:ranch.get_port(ref)}/{network}/v2/{key}"
    Application.put_env(:lasso, :provider_table, [%{row | http: http, ws: nil, ws_chains: []}])
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)

    File.cp!("config/profiles/public.yml", Path.join(dir, "public.yml"))
    System.put_env("LASSO_PROVIDERS", "alchemy://#{@key}")
    {:ok, backend} = FileBackend.init(profiles_dir: dir, legacy_config_path: dir <> "/absent")

    :sys.replace_state(ConfigStore, fn state ->
      %{state | backend_module: FileBackend, backend_state: backend}
    end)

    assert :ok = ConfigStore.reload()
    %{dir: dir, networks: row.chains}
  end

  test "one key sets up every chain of the account, and check-config shows them without the key",
       %{dir: dir, networks: networks} do
    expanded = Commands.expanded_config(dir)
    chains = Jason.decode!(expanded)["public"]["chains"]

    assert Enum.sort(Map.keys(chains)) == Enum.sort(Map.keys(networks))
    for {_name, chain} <- chains, do: assert([%{"id" => "alchemy"}] = chain["providers"])
    refute expanded =~ @key
  end

  test "no chain calls the provider until it is used, and then only that chain does", %{
    networks: networks
  } do
    refute_receive {:hit, _, _, _, _}, 1_000

    # Lasso answers eth_chainId itself, so it neither wakes a chain nor tests the key.
    for {name, _network} <- networks,
        do: assert(rpc(name, "eth_chainId", [])["result"] == hex(chain_id(name)))

    refute_receive {:hit, _, _, _, _}, 1_000

    assert %{"result" => balance} = reply = rpc("base", "eth_getBalance", [@address, "latest"])
    assert balance == hex(chain_id("base") * 2)
    refute Jason.encode!(reply) =~ @key

    Process.sleep(1_000)
    calls = calls()

    assert {"base-mainnet", @key, "eth_getBalance"} in calls

    assert Enum.uniq(for {network, key, _method} <- calls, do: {network, key}) ==
             [{"base-mainnet", @key}]
  end

  test "a read on each chain reaches that chain's own network with the key", %{
    networks: networks
  } do
    for {name, network} <- networks do
      assert %{"result" => balance} = rpc(name, "eth_getBalance", [@address, "latest"])
      assert balance == hex(chain_id(name) * 2)
      assert_received {:hit, ^network, @key, "eth_getBalance", [@address, "latest"]}
    end
  end

  # The line declares no block cap and this base has no `log_ranges: split`, so the range goes
  # out whole. When split reads land here, this becomes the joined read.
  test "a log range over the provider's limit is refused, not cut or answered in part" do
    filter = %{"fromBlock" => hex(10_001), "toBlock" => hex(10_100)}
    reply = rpc("base", "eth_getLogs", [filter])

    assert %{"code" => -32_005, "data" => %{"action" => "reduce_block_range"}} = reply["error"]
    refute Map.has_key?(reply, "result")

    assert_received {:hit, "base-mainnet", @key, "eth_getLogs", [sent]}
    assert Map.take(sent, ["fromBlock", "toBlock"]) == filter
    refute_received {:hit, _, _, "eth_getLogs", _}
  end

  defp calls(acc \\ []) do
    receive do
      {:hit, network, key, method, _params} -> calls([{network, key, method} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp chain_id(name), do: ProviderTable.chain_settings(name)["chain_id"]
  defp hex(n), do: Upstream.hex(n)

  defp rpc(chain, method, params) do
    url = "http://127.0.0.1:#{LassoWeb.Endpoint.config(:http)[:port]}/rpc/#{chain}"
    body = Jason.encode!(%{jsonrpc: "2.0", method: method, params: params, id: 1})

    {:ok, response} =
      Finch.build(:post, url, [{"content-type", "application/json"}], body)
      |> Finch.request(Lasso.Finch, receive_timeout: 10_000)

    Jason.decode!(response.body)
  end
end
