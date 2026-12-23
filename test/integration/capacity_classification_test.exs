defmodule Lasso.CapacityClassificationTest do
  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  # Code 429 inside an HTTP 200 answer, worded so that no rate-limit pattern matches and the
  # transient "try again" does.
  @code_429 %{code: 429, message: "Too many request, try again later"}

  # A public endpoint's eth_getLogs refusal. It arrived with HTTP 429, which already reads as a
  # rate limit; at HTTP 200 or over WebSocket only the body says so.
  @request_limit %{code: -32_011, message: "request limit reached"}

  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)

      payload =
        case request["method"] do
          "eth_chainId" ->
            %{result: "0x" <> Integer.to_string(opts[:chain], 16)}

          "eth_getBalance" ->
            send(opts[:observer], {:called, opts[:name]})
            if opts[:error], do: %{error: opts[:error]}, else: %{result: "0x123"}

          _other ->
            %{result: "0x100"}
        end

      reply = Map.merge(payload, %{jsonrpc: "2.0", id: request["id"]})
      send_resp(conn, 200, Jason.encode!(reply))
    end
  end

  setup do
    chain = 760_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach_many(
        handler,
        [
          [:lasso, :circuit_breaker, :failure],
          [:lasso, :circuit_breaker, :open],
          [:lasso, :rpc, :upstream_capacity]
        ],
        fn event, _measurements, metadata, pid -> send(pid, {:event, event, metadata}) end,
        self()
      )

    on_exit(fn ->
      :telemetry.detach(handler)
      Application.put_env(:lasso, :http_client, previous)
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
      Providers.Catalog.build_from_config()
    end)

    :ok = ChainHelper.put_chain("public", chain, %{display_name: "Capacity", providers: []})
    %{chain: chain}
  end

  test "a JSON-RPC 429 error rests its provider without a circuit failure", %{chain: chain} do
    limited = add_upstream(chain, "limited", 1, @code_429)
    add_upstream(chain, "peer", 2, nil)

    assert %{"result" => "0x123"} = rpc(chain)
    assert_receive {:called, "limited"}
    assert_receive {:called, "peer"}
    assert_receive {:event, [:lasso, :rpc, :upstream_capacity], %{outcome: :throttled}}

    assert %{"result" => "0x123"} = rpc(chain)
    assert_receive {:called, "peer"}
    refute_received {:called, "limited"}
    refute_receive {:event, [:lasso, :circuit_breaker, :failure], %{instance_id: ^limited}}, 200
  end

  test "a whole request limit reached reply rests its provider as a rate limit", %{chain: chain} do
    limited = add_upstream(chain, "limited", 1, @request_limit)
    add_upstream(chain, "peer", 2, nil)

    assert %{"result" => "0x123"} = rpc(chain)
    assert_receive {:called, "limited"}
    assert_receive {:called, "peer"}
    assert_receive {:event, [:lasso, :rpc, :upstream_capacity], %{outcome: :throttled}}

    assert %{"result" => "0x123"} = rpc(chain)
    assert_receive {:called, "peer"}
    refute_received {:called, "limited"}
    refute_receive {:event, [:lasso, :circuit_breaker, :failure], %{instance_id: ^limited}}, 200
  end

  for {label, error} <- [{"JSON-RPC 429", @code_429}, {"request limit reached", @request_limit}] do
    test "a provider's own #{label} rate limit never counts against its circuit", %{chain: chain} do
      limited = add_upstream(chain, "limited", 1, unquote(Macro.escape(error)))

      for _request <- 1..7 do
        assert %{"error" => _error} = rpc(chain)
        assert_receive {:called, "limited"}
      end

      refute_receive {:event, [:lasso, :circuit_breaker, :open], %{instance_id: ^limited}}, 200
      refute_received {:event, [:lasso, :circuit_breaker, :failure], %{instance_id: ^limited}}
    end
  end

  defp add_upstream(chain, name, priority, error) do
    ref = {__MODULE__, chain, name}

    {:ok, _} =
      Plug.Cowboy.http(Upstream, [chain: chain, name: name, error: error, observer: self()],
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

    instance_id = Providers.Catalog.lookup_instance_id("public", chain, name)
    assert is_binary(instance_id)
    instance_id
  end

  defp rpc(chain) do
    port = LassoWeb.Endpoint.config(:http)[:port]

    request = %{
      jsonrpc: "2.0",
      id: 1,
      method: "eth_getBalance",
      params: ["0x0000000000000000000000000000000000000001", "latest"]
    }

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
