defmodule RequestCost.Workload do
  @moduledoc false
  import ExUnit.Assertions
  alias Lasso.Test.Harness.{Fleet, Rpc, Tenant}
  alias Lasso.RPC.{RequestOptions, RequestPipeline}

  @method "eth_getBalance"
  @params ["0x0000000000000000000000000000000000000001", "latest"]

  def with_fixture(run) do
    primary = Fleet.start!(self(), "cost-primary")
    alternate = Fleet.start!(self(), "cost-alternate")
    tenant = Tenant.open!([primary, alternate])
    Fleet.script(primary, @method, [], {:answer, "0x1"})
    Fleet.script(alternate, @method, [], {:answer, "0x2"})

    url =
      tenant.rpc_url
      |> String.replace_prefix("http:", "ws:")
      |> String.replace("/rpc/", "/ws/rpc/")

    wire = Rpc.wire!(url)

    try do
      run.(%{tenant: tenant, primary: primary, alternate: alternate, wire: wire})
    after
      Rpc.close!(wire)
      Tenant.close!(tenant)
      Fleet.stop(primary)
      Fleet.stop(alternate)
    end
  end

  def prepare(scenario, fixture) when scenario in [:failover, :pinned_failover] do
    %{tenant: tenant, primary: primary} = fixture
    Fleet.script(primary, @method, [], {:answer, "0x1"})

    options = %RequestOptions{
      profile: tenant.profile,
      strategy: :priority,
      timeout_ms: 5_000,
      provider_override: primary.name
    }

    {:ok, response, _} = RequestPipeline.execute_via_channels(31_337, @method, @params, options)
    Lasso.RPC.Response.Capacity.release(response, :consumed)
    Fleet.script(primary, @method, [], {:status, 503, [], "unavailable"})
  end

  def prepare(_scenario, %{primary: primary}),
    do: Fleet.script(primary, @method, [], {:answer, "0x1"})

  def request(:websocket, %{wire: wire}) do
    Rpc.send!(wire, @method, @params, 1)

    receive do
      {:rpc_frame, ref, {:text, text}} when ref == wire.reference ->
        assert %{"id" => 1, "result" => "0x1"} = Jason.decode!(text)
    after
      5_000 -> raise "WebSocket read timed out"
    end
  end

  def request(:pinned_failover, %{tenant: tenant, primary: primary}) do
    options = %RequestOptions{
      profile: tenant.profile,
      strategy: :priority,
      timeout_ms: 5_000,
      transport: :http,
      provider_override: primary.name,
      failover_on_override: true
    }

    {:ok, response, _} =
      RequestCost.Measure.root(fn ->
        result = RequestPipeline.execute_via_channels(31_337, @method, @params, options)
        {:ok, response, _} = result
        Lasso.RPC.Response.Capacity.release(response, :consumed)
        result
      end)

    assert %{"result" => "0x2"} = Jason.decode!(response.raw_bytes)
  end

  def request(scenario, %{tenant: tenant}) do
    items =
      if scenario == :batch,
        do: Enum.map(1..10, &item/1),
        else: item(1)

    response =
      Finch.build(
        :post,
        tenant.rpc_url,
        [{"content-type", "application/json"}],
        Jason.encode!(items)
      )
      |> Finch.request!(Lasso.Finch)

    assert response.status == 200
    decoded = Jason.decode!(response.body)

    case scenario do
      :batch ->
        assert Enum.sort(Enum.map(decoded, &{&1["id"], &1["result"]})) ==
                 Enum.map(1..10, &{&1, "0x1"})

      :failover ->
        assert %{"id" => 1, "result" => "0x2"} = decoded

      :read ->
        assert %{"id" => 1, "result" => "0x1"} = decoded
    end
  end

  defp item(id), do: %{jsonrpc: "2.0", id: id, method: @method, params: @params}

  def verify_attempts!(scenario, %{primary: primary, alternate: alternate}, {p0, a0}, count) do
    expected =
      case scenario do
        :batch -> count * 10
        scenario when scenario in [:failover, :pinned_failover] -> count * 2
        _ -> count
      end

    assert calls(primary) - p0 == expected

    assert calls(alternate) - a0 ==
             if(scenario in [:failover, :pinned_failover], do: count, else: 0)
  end

  def calls(fleet), do: Enum.count(Fleet.drain(fleet), &(&1.request["method"] == @method))
end
