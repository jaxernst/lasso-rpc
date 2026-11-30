defmodule Lasso.Test.Harness.AdapterDispatchGateTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-failover-2"]

  @method "vendor_signed_submit"
  @signed "0x02e2018001028252089411111111111111111111111111111111111111118080c0800101"

  # A configured HTTP client that submits the target method to a local sink and
  # never answers, without reporting when its send starts. Every other request
  # goes through the default client.
  defmodule SilentClient do
    @default Lasso.RPC.Transport.HTTP.Client.Finch
    @method "vendor_signed_submit"

    def prepare_provider(provider), do: @default.prepare_provider(provider)

    def request(provider, method, params, opts),
      do: @default.request(provider, method, params, opts)

    def request_prepared(provider, %{method: @method}, _opts) do
      send(:persistent_term.get(__MODULE__), {:submitted, provider.url})

      receive do
        :never -> {:error, {:network_error, "unreachable"}}
      end
    end

    def request_prepared(provider, prepared, opts),
      do: @default.request_prepared(provider, prepared, opts)
  end

  setup do
    previous_client = Application.get_env(:lasso, :http_client)
    previous_timeouts = Application.get_env(:lasso, :method_timeouts, %{})
    Application.put_env(:lasso, :method_timeouts, Map.put(previous_timeouts, @method, 600))
    :persistent_term.put(SilentClient, self())

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, previous_client)
      Application.put_env(:lasso, :method_timeouts, previous_timeouts)
      :persistent_term.erase(SilentClient)
    end)

    :ok
  end

  # The client gives no signal when it writes, so a cutoff cannot tell an
  # unsent request from one the upstream already holds. A signed request that
  # may run only once is then treated as possibly sent: it ends indeterminate
  # and never goes to the next upstream.
  test "a client that never reports its send cannot earn a signed request a second send" do
    fleets = for n <- 1..2, do: Fleet.start!(self(), "silent-#{n}")
    [first, _second] = fleets
    tenant = Tenant.open!(fleets)

    try do
      Application.put_env(:lasso, :http_client, SilentClient)
      response = Rpc.call(Tenant.credentials(tenant), @method, [@signed])

      assert submitted() == [first.url]

      assert %{"code" => -32_000, "message" => "Upstream dispatch outcome is indeterminate"} =
               response.body["error"]
    after
      Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
      Tenant.close!(tenant)
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp submitted do
    receive do
      {:submitted, url} -> [url | submitted()]
    after
      0 -> []
    end
  end
end
