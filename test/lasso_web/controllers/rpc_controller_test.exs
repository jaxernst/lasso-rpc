defmodule LassoWeb.RPCControllerTest do
  @moduledoc """
  Integration tests for the RPC controller endpoints.
  """

  use ExUnit.Case, async: true

  # Deleted meaningless test that only validates test data

  describe "health endpoints" do
    test "health controller exists" do
      assert Code.ensure_loaded?(LassoWeb.HealthController)
      assert function_exported?(LassoWeb.HealthController, :health, 2)
    end

    # StatusController was removed - status endpoint functionality moved elsewhere
  end
end

defmodule LassoWeb.RPCControllerWireContractTest do
  use Lasso.Test.LassoIntegrationCase

  import Phoenix.ConnTest

  @endpoint LassoWeb.Endpoint

  test "browser metadata attributes local chain identity for single and batch requests", %{
    chain: chain
  } do
    setup_providers([%{id: "local-chain-metadata", behavior: :healthy}])
    request = %{"jsonrpc" => "2.0", "id" => 1, "method" => "eth_chainId", "params" => []}

    for {payload, entry} <- [{request, & &1}, {[request], &hd/1}] do
      conn =
        build_conn()
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.Conn.put_req_header("origin", "https://app.example")
        |> Plug.Conn.put_req_header("x-lasso-include-meta", "headers")
        |> post("/rpc/#{chain}", Jason.encode!(payload))

      [encoded] = Plug.Conn.get_resp_header(conn, "x-lasso-meta")
      metadata = encoded |> Base.url_decode64!(padding: false) |> Jason.decode!() |> entry.()
      assert metadata["chain_id"] == chain
      assert metadata["service_profile_id"] == "public"
      assert metadata["profile_id"] == "public"
      assert Plug.Conn.get_resp_header(conn, "x-lasso-request-id") == [metadata["request_id"]]

      assert hd(Plug.Conn.get_resp_header(conn, "access-control-expose-headers")) =~
               "x-lasso-meta"

      refute Map.has_key?(metadata, "executed_channel")
    end
  end

  describe "JSON-RPC wire contract" do
    test "restricted methods never reach the provider in single or batch HTTP requests", %{
      chain: chain
    } do
      caller = self()

      setup_providers([
        %{
          id: "product-policy-upstream",
          profile: "public",
          behavior:
            {:conditional,
             fn method, params, _state ->
               send(caller, {:upstream_request, method, params})
               {:ok, "0x2a"}
             end}
        }
      ])

      restricted = Lasso.Config.MethodConstraints.disallowed_methods()

      for method <- restricted do
        conn =
          post_json("/rpc/#{chain}", %{
            "jsonrpc" => "2.0",
            "id" => method,
            "method" => method,
            "params" => []
          })

        assert %{"id" => ^method, "error" => %{"code" => -32_601}} = json_response(conn, 200)
        refute_received {:upstream_request, ^method, _}
      end

      batch =
        restricted
        |> Enum.with_index()
        |> Enum.map(fn {method, id} ->
          %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => []}
        end)

      assert results = post_json("/rpc/#{chain}", batch) |> json_response(200)
      assert length(results) == length(restricted)
      assert Enum.all?(results, &match?(%{"error" => %{"code" => -32_601}}, &1))

      for method <- restricted do
        refute_received {:upstream_request, ^method, _}
      end

      assert {:error, %Lasso.JSONRPC.Error{code: -32_601}, _ctx} =
               Lasso.RPC.RequestPipeline.execute_via_channels(
                 chain,
                 "eth_newFilter",
                 [],
                 %Lasso.RPC.RequestOptions{
                   profile: "public",
                   strategy: :load_balanced,
                   timeout_ms: 2_000
                 }
               )

      refute_received {:upstream_request, "eth_newFilter", _}

      assert %{"result" => "0x2a"} =
               post_json("/rpc/#{chain}", %{
                 "jsonrpc" => "2.0",
                 "id" => "control",
                 "method" => "eth_getBalance",
                 "params" => ["0x0000000000000000000000000000000000000000", "latest"]
               })
               |> json_response(200)

      assert_receive {:upstream_request, "eth_getBalance", _}
    end

    test "malformed envelopes and conflicting block selectors fail before upstream dispatch", %{
      chain: chain
    } do
      setup_providers([%{id: "validation-upstream", behavior: :healthy, profile: "public"}])

      cases = [
        {%{"id" => 1, "method" => "eth_blockNumber", "params" => []}, -32_600, 1},
        {%{"jsonrpc" => "2.0", "id" => true, "method" => "eth_blockNumber"}, -32_600, nil},
        {%{"jsonrpc" => "2.0", "id" => 2, "method" => "eth_blockNumber", "params" => 1}, -32_602,
         2},
        {%{
           "jsonrpc" => "2.0",
           "id" => 3,
           "method" => "eth_getBalance",
           "params" => [
             "0x0000000000000000000000000000000000000000",
             %{"blockNumber" => "0x1", "blockHash" => "0x" <> String.duplicate("0", 64)}
           ]
         }, -32_602, 3}
      ]

      for {request, code, id} <- cases do
        conn = post_json("/rpc/#{chain}", request)
        assert conn.status == 200
        assert %{"id" => ^id, "error" => %{"code" => ^code}} = json_response(conn, 200)
      end
    end

    test "invalid notification parameters produce no response in a batch", %{chain: chain} do
      setup_providers([%{id: "validation-upstream", behavior: :healthy, profile: "public"}])

      conn =
        post_json("/rpc/#{chain}", [
          %{"jsonrpc" => "2.0", "method" => "eth_getLogs", "params" => [%{"blockHash" => "bad"}]},
          %{"jsonrpc" => "2.0", "id" => 4, "method" => "eth_chainId", "params" => []}
        ])

      assert conn.status == 200
      assert [%{"id" => 4, "result" => result}] = json_response(conn, 200)
      assert is_binary(result)
    end

    test "object parameters reach the upstream unchanged", %{chain: chain} do
      caller = self()

      setup_providers([
        %{
          id: "object-params",
          profile: "public",
          behavior:
            {:conditional,
             fn method, params, _state ->
               send(caller, {:upstream_request, method, params})
               {:ok, "0x2a"}
             end}
        }
      ])

      params = %{"address" => "0x0000000000000000000000000000000000000000"}

      conn =
        post_json("/rpc/#{chain}", %{
          "jsonrpc" => "2.0",
          "id" => 7,
          "method" => "eth_getBalance",
          "params" => params
        })

      assert conn.status == 200
      assert %{"id" => 7, "result" => "0x2a"} = json_response(conn, 200)
      assert_receive {:upstream_request, "eth_getBalance", ^params}
    end

    test "empty batch returns Invalid Request", %{chain: chain} do
      setup_providers([%{id: "batch-local", behavior: :healthy, profile: "public"}])
      conn = post_json("/rpc/#{chain}", [])

      assert conn.status == 200

      assert %{
               "jsonrpc" => "2.0",
               "id" => nil,
               "error" => %{"code" => -32_600, "message" => "Invalid Request"}
             } = json_response(conn, 200)
    end

    test "notification-only batch executes without a response body", %{chain: chain} do
      setup_providers([%{id: "batch-local", behavior: :healthy, profile: "public"}])

      notification = %{
        "jsonrpc" => "2.0",
        "method" => "eth_chainId",
        "params" => []
      }

      conn = post_json("/rpc/#{chain}", [notification, notification])

      assert conn.status == 204
      assert conn.resp_body == ""
    end

    test "single notification executes without a response body", %{chain: chain} do
      setup_providers([%{id: "single-notification", behavior: :healthy, profile: "public"}])

      notification = %{
        "jsonrpc" => "2.0",
        "method" => "eth_blockNumber",
        "params" => []
      }

      conn = post_json("/rpc/#{chain}", notification)

      assert conn.status == 204
      assert conn.resp_body == ""
    end

    test "single explicit null ID receives a response", %{chain: chain} do
      setup_providers([%{id: "single-null", behavior: :healthy, profile: "public"}])

      request = %{
        "jsonrpc" => "2.0",
        "method" => "eth_blockNumber",
        "params" => [],
        "id" => nil
      }

      conn = post_json("/rpc/#{chain}", request)

      assert conn.status == 200
      assert %{"jsonrpc" => "2.0", "id" => nil, "result" => result} = json_response(conn, 200)
      assert is_binary(result)
    end

    test "missing IDs are omitted while an explicit null ID receives a response", %{chain: chain} do
      setup_providers([%{id: "batch-local", behavior: :healthy, profile: "public"}])

      batch = [
        %{"jsonrpc" => "2.0", "method" => "eth_chainId", "params" => []},
        %{"jsonrpc" => "2.0", "method" => "eth_chainId", "params" => [], "id" => nil}
      ]

      conn = post_json("/rpc/#{chain}", batch)

      assert conn.status == 200
      assert [%{"jsonrpc" => "2.0", "id" => nil, "result" => result}] = json_response(conn, 200)
      assert is_binary(result)
    end

    test "forwarded notification and explicit null ID remain distinct", %{chain: chain} do
      setup_providers([%{id: "batch-forwarded", behavior: :healthy, profile: "public"}])

      batch = [
        %{"jsonrpc" => "2.0", "method" => "eth_blockNumber", "params" => []},
        %{"jsonrpc" => "2.0", "method" => "eth_blockNumber", "params" => [], "id" => nil}
      ]

      conn = post_json("/rpc/#{chain}", batch)

      assert conn.status == 200
      assert [%{"jsonrpc" => "2.0", "id" => nil, "result" => result}] = json_response(conn, 200)
      assert is_binary(result)
    end

    test "a batch returns distinct results for repeated request IDs", %{chain: chain} do
      setup_providers([%{id: "batch-repeated-id", behavior: :healthy, profile: "public"}])

      batch = [
        %{"jsonrpc" => "2.0", "method" => "eth_chainId", "params" => [], "id" => "same"},
        %{"jsonrpc" => "2.0", "method" => "eth_blockNumber", "params" => [], "id" => "same"}
      ]

      conn = post_json("/rpc/#{chain}", batch)

      assert conn.status == 200

      assert [
               %{"id" => "same", "result" => chain_result},
               %{"id" => "same", "result" => block_result}
             ] =
               json_response(conn, 200)

      assert chain_result == "0x" <> (chain |> Integer.to_string(16) |> String.downcase())
      assert is_binary(block_result)
    end

    test "invalid batch members receive null-ID errors", %{chain: chain} do
      setup_providers([%{id: "batch-local", behavior: :healthy, profile: "public"}])
      conn = post_json("/rpc/#{chain}", [%{}, 42])

      assert conn.status == 200

      assert [
               %{"jsonrpc" => "2.0", "id" => nil, "error" => %{"code" => -32_600}},
               %{"jsonrpc" => "2.0", "id" => nil, "error" => %{"code" => -32_600}}
             ] = json_response(conn, 200)
    end

    test "provider exhaustion returns an HTTP 200 JSON-RPC error with the client ID", %{
      chain: chain
    } do
      Lasso.Test.CircuitBreakerHelper.hold_open_cooldown(10_000)

      setup_providers([
        %{id: "unavailable", priority: 10, behavior: :healthy, profile: "public"}
      ])

      instance_id = Lasso.Providers.Catalog.lookup_instance_id("public", chain, "unavailable")
      Lasso.Test.CircuitBreakerHelper.force_open({instance_id, :http})

      request = %{
        "jsonrpc" => "2.0",
        "method" => "eth_blockNumber",
        "params" => [],
        "id" => "client-request-42"
      }

      conn = post(build_conn(), "/rpc/#{chain}", request)

      assert conn.status == 200

      body = json_response(conn, 200)

      assert Map.keys(body) |> Enum.sort() == ["error", "id", "jsonrpc"]
      assert Map.keys(body["error"]) |> Enum.sort() == ["code", "data", "message"]

      assert Map.keys(body["error"]["data"]) |> Enum.sort() ==
               ["reason", "retry_after_ms", "upstream_attempts"]

      assert %{
               "jsonrpc" => "2.0",
               "id" => "client-request-42",
               "error" => %{
                 "code" => -32_000,
                 "message" => message,
                 "data" => %{
                   "reason" => "no_eligible_providers",
                   "retry_after_ms" => retry_after_ms,
                   "upstream_attempts" => 0
                 }
               }
             } = body

      # The held cooldown is ten seconds plus at most a twentieth of it in jitter.
      assert is_integer(retry_after_ms) and retry_after_ms > 0 and retry_after_ms <= 10_500

      # The stated wait rounds up to whole seconds.
      stated_wait = if retry_after_ms <= 10_000, do: "10s", else: "11s"

      assert message ==
               "No available channels for method: eth_blockNumber. All circuits open, " <>
                 "retry after " <> stated_wait
    end
  end

  defp post_json(path, body) do
    build_conn()
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> post(path, Jason.encode!(body))
  end
end
