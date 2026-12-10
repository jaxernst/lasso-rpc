defmodule Lasso.Harness.OutcomeTest do
  use ExUnit.Case, async: false

  alias Lasso.Test.Harness.{Fleet, Rpc, Tenant}
  alias LassoCore.Outcome

  @moduletag :harness
  @moduletag feature: ["core-outcome-1"]
  @method "eth_getBalance"

  setup do
    owner = self()
    previous = Application.get_env(:lasso, :outcome_callback)

    Application.put_env(:lasso, :outcome_callback, fn outcome ->
      send(owner, {:outcome, outcome})
      raise "host callback failure"
    end)

    on_exit(fn ->
      if previous do
        Application.put_env(:lasso, :outcome_callback, previous)
      else
        Application.delete_env(:lasso, :outcome_callback)
      end
    end)

    :ok
  end

  test "one upstream Outcome carries the fields a per-request billing host needs" do
    with_fleet(fn fleet, credentials ->
      Fleet.script(fleet, @method, [], {:answer, "0x1234"})
      id = "billable-outcome-read"

      assert %{body: %{"id" => ^id, "result" => "0x1234"}} =
               Rpc.call(credentials, @method, ["0x9876", "latest"], id: id)

      provider = fleet.name

      assert_receive {:outcome,
                      %Outcome{
                        v: 1,
                        scope: :request,
                        origin: :client,
                        op_id: ^id,
                        batch_position: nil,
                        chain_id: 31_337,
                        method: @method,
                        ingress_transport: :http,
                        ending: :upstream_success,
                        upstream_kind: :success,
                        served_provider: ^provider,
                        error_code: nil,
                        error_category: nil,
                        capability_exhaustion: false,
                        attempts: 1,
                        retries: 0,
                        estimated_cu: nil,
                        range_receipt: nil,
                        billable?: true
                      } = outcome},
                     1_000

      refute inspect(outcome) =~ "0x9876"
      refute inspect(outcome) =~ "0x1234"
      refute_receive {:outcome, %Outcome{op_id: ^id}}
    end)
  end

  test "one HTTP envelope Outcome for invalid JSON carries no item or billable fields" do
    with_fleet(fn _fleet, credentials ->
      id = "unparsable-outcome-envelope"
      assert %{status: 400} = post(credentials, id, "[{")

      assert_receive {:outcome,
                      %Outcome{
                        v: 1,
                        scope: :envelope,
                        op_id: ^id,
                        ingress_transport: :http,
                        http_status: 400,
                        method: nil,
                        item_count: nil,
                        batch_position: nil,
                        attempts: nil,
                        retries: nil,
                        estimated_cu: nil,
                        ending: :local_error,
                        error_code: -32_700,
                        upstream_kind: nil,
                        served_provider: nil,
                        billable?: false
                      }},
                     1_000

      refute_receive {:outcome, %Outcome{op_id: ^id}}
    end)
  end

  test "batch items retain their position, including unsupported and local requests" do
    with_fleet(fn fleet, credentials ->
      Fleet.script(fleet, @method, [], {:answer, "0x1234"})
      id = "batch-outcome-positions"

      items = [
        %{jsonrpc: "2.0", method: @method, params: ["0x1", "latest"], id: 0},
        %{jsonrpc: "2.0", method: "eth_chainId", params: [], id: 1},
        %{jsonrpc: "2.0", method: "eth_subscribe", params: ["newHeads"], id: 2}
      ]

      assert %{status: 200, body: body} = post(credentials, id, Jason.encode!(items))
      assert Enum.map(Jason.decode!(body), & &1["id"]) == [0, 1, 2]

      for {position, method, billable?} <-
            [{0, @method, true}, {1, "eth_chainId", false}, {2, "eth_subscribe", false}] do
        assert_receive {:outcome,
                        %Outcome{
                          op_id: ^id,
                          batch_position: ^position,
                          method: ^method,
                          billable?: ^billable?
                        }},
                       1_000
      end

      refute_receive {:outcome, %Outcome{op_id: ^id}}
    end)
  end

  test "an upstream application error keeps its provider and is never billed" do
    with_fleet(fn fleet, credentials ->
      Fleet.script(fleet, @method, [], {:error, -32_602, "invalid argument"})
      id = "upstream-error-outcome"
      provider = fleet.name

      assert %{body: %{"error" => %{"code" => -32_602}}} =
               Rpc.call(credentials, @method, ["0x1", "latest"], id: id)

      assert_receive {:outcome,
                      %Outcome{
                        op_id: ^id,
                        ending: :upstream_error,
                        upstream_kind: :application_error,
                        served_provider: ^provider,
                        error_code: -32_602,
                        error_category: :deterministic,
                        attempts: 1,
                        billable?: false
                      }},
                     1_000

      refute_receive {:outcome, %Outcome{op_id: ^id}}
    end)
  end

  test "a disconnected WebSocket caller settles its pending request exactly once" do
    with_fleet(fn fleet, credentials ->
      token = make_ref()
      owner = self()

      Fleet.script(
        fleet,
        @method,
        [],
        {:respond,
         fn _ ->
           send(owner, :upstream_dispatched)
           {:hold, token}
         end}
      )

      wire =
        credentials.rpc_url
        |> String.replace("http://", "ws://")
        |> String.replace("/rpc/", "/ws/rpc/")
        |> Rpc.wire!()

      Rpc.send!(wire, @method, ["0x1", "latest"], 1)

      try do
        assert_receive :upstream_dispatched, 1_000
        Rpc.close!(wire)

        assert_receive {:outcome,
                        %Outcome{
                          method: @method,
                          ingress_transport: :ws,
                          ending: :caller_gone,
                          billable?: false
                        }},
                       1_000

        refute_receive {:outcome, %Outcome{ingress_transport: :ws}}
      after
        Fleet.release(fleet, token, {:answer, "0x0"})
      end
    end)
  end

  test "WebSocket publishes one Outcome for each reply, including a unary subscription error" do
    with_fleet(fn fleet, credentials ->
      Fleet.script(fleet, @method, [], {:answer, "0x1234"})

      wire =
        credentials.rpc_url
        |> String.replace("http://", "ws://")
        |> String.replace("/rpc/", "/ws/rpc/")
        |> Rpc.wire!()

      try do
        Rpc.send!(wire, @method, ["0x1", "latest"], 1)
        Rpc.send!(wire, "eth_subscribe", ["unsupported"], 2)

        assert_receive {:outcome,
                        %Outcome{method: @method, ingress_transport: :ws, billable?: true}},
                       1_000

        assert_receive {:outcome,
                        %Outcome{
                          method: "eth_subscribe",
                          ingress_transport: :ws,
                          error_code: -32_602,
                          billable?: false
                        }},
                       1_000

        refute_receive {:outcome, %Outcome{ingress_transport: :ws}}
      after
        Rpc.close!(wire)
      end
    end)
  end

  defp post(credentials, id, body) do
    {:ok, response} =
      Finch.build(
        :post,
        credentials.rpc_url,
        [{"content-type", "application/json"}, {"x-request-id", id}],
        body
      )
      |> Finch.request(Lasso.Finch)

    response
  end

  defp with_fleet(fun) do
    unique = Lasso.Test.Harness.Unique.integer()
    fleet = Fleet.start!(self(), "outcome-#{unique}")
    tenant = Tenant.open!([fleet])

    try do
      fun.(fleet, Tenant.credentials(tenant))
    after
      Tenant.close!(tenant)
      Fleet.stop(fleet)
    end
  end
end
