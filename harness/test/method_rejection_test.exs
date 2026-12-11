defmodule Lasso.Harness.MethodRejectionTest do
  use ExUnit.Case, async: false

  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @balance ["0x1111111111111111111111111111111111111111", "latest"]

  # When every upstream answers -32601, the last rejection is the public response, whether
  # the sends reach the dispatch limit or the routes run out first. An error result with the
  # `request_returned` diagnostic is an upstream response.
  @tag feature: ["core-failover-10"]
  test "a read every upstream rejects as unsupported returns the last rejection" do
    owner = self()
    previous = Application.get_env(:lasso, :outcome_callback)

    Application.put_env(:lasso, :outcome_callback, fn outcome ->
      send(owner, {:outcome, outcome})
    end)

    on_exit(fn -> Application.put_env(:lasso, :outcome_callback, previous) end)

    for {routes, sends} <- [{~w(first second third fourth), 3}, {~w(first second), 2}] do
      assert rejected_walk(routes) ==
               {%{
                  result: :error,
                  diagnostic: :request_returned,
                  exhaustion_cause: nil,
                  provider_id: Enum.at(routes, sends - 1),
                  dispatch_count: sends
                }, Enum.take(routes, sends)}
    end
  end

  defp rejected_walk(routes) do
    fleets = Enum.map(routes, &Fleet.start!(self(), &1))

    for fleet <- fleets,
        do: Fleet.script(fleet, "eth_getBalance", [], {:error, -32_601, "method not found"})

    tenant = Tenant.open!(fleets)
    requests = Settle.listen([:lasso, :rpc, :request, :terminal])

    try do
      assert %{body: %{"error" => %{"code" => -32_601}}} =
               Rpc.call(Tenant.credentials(tenant), "eth_getBalance", @balance)

      assert_receive {:outcome,
                      %{
                        method: "eth_getBalance",
                        upstream_kind: :application_error,
                        error_code: -32_601,
                        capability_exhaustion: true,
                        served_provider: provider,
                        attempts: attempts,
                        billable?: false
                      }},
                     1_000

      assert provider == Enum.at(routes, attempts - 1)

      {_, _, request} = Settle.event(requests, &(&1.profile == tenant.profile))

      senders =
        for fleet <- fleets,
            Enum.any?(Fleet.drain(fleet), &(&1.request["method"] == "eth_getBalance")),
            do: fleet.name

      fields = [:result, :diagnostic, :exhaustion_cause, :provider_id, :dispatch_count]
      {Map.take(request, fields), senders}
    after
      Settle.unlisten(requests)
      :ok = Tenant.close!(tenant)
      Enum.each(fleets, &Fleet.stop/1)
    end
  end
end
