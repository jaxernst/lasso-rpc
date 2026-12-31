defmodule Lasso.PlanRefusalReplyTest do
  use Lasso.Test.LassoIntegrationCase

  @moduletag timeout: 30_000

  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.Test.Harness.Rpc

  @five_block_plan "eth_getLogs is limited to a 5 range, upgrade your plan to increase the limit"
  @one_block [%{"fromBlock" => "0x100", "toBlock" => "0x100"}]
  @wide [%{"fromBlock" => "0x100", "toBlock" => "0x1ff"}]

  # These codes name no plan, so the wording alone marks these as a plan's refusal.
  for {code, message} <- [
        {-32_000, "Free tier max block range is 10. Upgrade your plan."},
        {35, "ranges over 100 blocks are not supported on free plan"},
        {-32_602, "Maximum block range on the free plan is 100 blocks"}
      ] do
    test "a one-block plan refusal under #{code} moves on to a peer that serves it", %{
      chain: chain
    } do
      error = %{"code" => unquote(code), "message" => unquote(message), "data" => nil}
      setup_providers([refusing("plan", 1, error), serving("peer", 2)])

      assert ask(:http, chain, @one_block)["result"] == []
      assert calls() == ["plan", "peer"]
    end

    test "a one-block plan refusal under #{code} from every provider stays a provider's own", %{
      chain: chain
    } do
      [first, second] =
        for plan <- ["first", "second"],
            do: %{
              "code" => unquote(code),
              "message" => unquote(message),
              "data" => %{"plan" => plan}
            }

      setup_providers([refusing("first", 1, first), refusing("second", 2, second)])

      assert ask(:http, chain, @one_block)["error"] == second
      assert calls() == ["first", "second"]
    end
  end

  for message <- ["invalid params: unknown field", "invalid argument 0: maximum block range"] do
    test "#{inspect(message)} under -32602 ends the read without asking a peer", %{chain: chain} do
      error = %{"code" => -32_602, "message" => unquote(message), "data" => nil}
      setup_providers([refusing("first", 1, error), serving("peer", 2)])

      assert %{"code" => -32_602, "message" => unquote(message)} =
               ask(:http, chain, @one_block)["error"]

      assert calls() == ["first"]
    end
  end

  for surface <- [:http, :batch, :websocket] do
    for {label, params, message} <- [
          {"a one-block plan refusal", @one_block, @five_block_plan},
          {"a method the plan excludes", @wide,
           "eth_getLogs is not available on the free tier. Upgrade your plan to use it."}
        ] do
      test "#{surface} returns #{label} unchanged", %{chain: chain} do
        error = %{
          "code" => -32_600,
          "message" => unquote(message),
          "data" => %{"plan" => "free"}
        }

        setup_providers([refusing("sole", 1, error)])

        assert ask(unquote(surface), chain, unquote(Macro.escape(params)))["error"] == error
        assert calls() == ["sole"]
      end
    end

    test "#{surface} returns a malformed request's -32600 without asking a peer", %{chain: chain} do
      error = %{
        "code" => -32_600,
        "message" => "Invalid Request",
        "data" => %{"detail" => "missing method"}
      }

      setup_providers([refusing("first", 1, error), refusing("peer", 2, error)])

      assert ask(unquote(surface), chain, @wide)["error"] == error
      assert calls() == ["first"]
    end

    test "#{surface} stops after three plan refusals with a range error", %{chain: chain} do
      error = %{"code" => -32_600, "message" => @five_block_plan, "data" => %{"plan" => "free"}}
      setup_providers(for index <- 1..4, do: refusing("plan_#{index}", index, error))

      assert ask(unquote(surface), chain, @wide)["error"] == %{
               "code" => -32_005,
               "message" =>
                 "Block range is too large: query exceeds max block range 4 for this profile's providers; reduce the eth_getLogs block range",
               "data" => %{
                 "reason" => "log_range_too_large",
                 "action" => "reduce_block_range",
                 "max_block_range" => 4
               }
             }

      assert calls() == ["plan_1", "plan_2", "plan_3"]
    end
  end

  defp refusing(id, priority, %{"code" => code, "message" => message, "data" => data}),
    do: provider(id, priority, {:error, JError.new(code, message, data: data)})

  defp serving(id, priority), do: provider(id, priority, {:ok, []})

  defp provider(id, priority, answer) do
    observer = self()

    %{
      id: id,
      priority: priority,
      background_observations: false,
      behavior:
        {:conditional,
         fn "eth_getLogs", _, _ ->
           send(observer, {:called, id})
           answer
         end}
    }
  end

  defp calls do
    receive do
      {:called, id} -> [id | calls()]
    after
      0 -> []
    end
  end

  defp ask(:http, chain, params), do: Rpc.call(http(chain), "eth_getLogs", params).body

  defp ask(:batch, chain, params) do
    body = Jason.encode!([%{jsonrpc: "2.0", id: 1, method: "eth_getLogs", params: params}])
    headers = [{"content-type", "application/json"}]

    assert {:ok, %{status: 200, body: reply}} =
             Finch.build(:post, http(chain).rpc_url, headers, body) |> Finch.request(Lasso.Finch)

    assert [item] = Jason.decode!(reply)
    item
  end

  defp ask(:websocket, chain, params) do
    wire = Rpc.wire!("ws://127.0.0.1:#{port()}/ws/rpc/priority/#{chain}")
    on_exit(fn -> if Process.alive?(wire.pid), do: Rpc.close!(wire) end)

    Rpc.send!(wire, "eth_getLogs", params)
    assert_receive {:rpc_frame, _, {:text, raw}}, 10_000
    Jason.decode!(raw)
  end

  defp http(chain), do: %{rpc_url: "http://127.0.0.1:#{port()}/rpc/priority/#{chain}"}
  defp port, do: LassoWeb.Endpoint.config(:http)[:port]
end
