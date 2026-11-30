defmodule Lasso.RPC.Transport.HTTP.ClientTest do
  use ExUnit.Case, async: false

  alias Lasso.Core.Transport.AttemptProtocol
  alias Lasso.RPC.PreparedRequest
  alias Lasso.RPC.Transport.HTTP.Client

  defmodule SinkClient do
    def request_prepared(_provider, prepared, _opts) do
      send(:persistent_term.get(__MODULE__), {:submitted, prepared.method})
      {:ok, {:raw, ~s({"jsonrpc":"2.0","id":1,"result":"0x1"})}}
    end
  end

  setup do
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, SinkClient)
    :persistent_term.put(SinkClient, self())

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, previous)
      :persistent_term.erase(SinkClient)
    end)

    :ok
  end

  test "a refused send start never reaches the adapter" do
    {:ok, prepared} =
      PreparedRequest.new(
        %{"jsonrpc" => "2.0", "id" => 1, "method" => "vendor_submit", "params" => []},
        "lasso-client-test"
      )

    owner = spawn(fn -> :ok end)
    monitor = Process.monitor(owner)
    assert_receive {:DOWN, ^monitor, :process, ^owner, _reason}

    for {context, reason} <- [
          {AttemptProtocol.new_context(self(), make_ref(), System.monotonic_time(:microsecond)),
           :deadline},
          {AttemptProtocol.new_context(owner, make_ref(), future_deadline()), :dispatch_cancelled}
        ] do
      assert {:error, {:local_capacity_rejection, ^reason}} =
               Client.request_prepared(%{url: "http://sink"}, prepared, attempt_dispatch: context)

      assert AttemptProtocol.dispatch_state(context) == :not_started
    end

    refute_received {:submitted, _method}
  end

  defp future_deadline, do: System.monotonic_time(:microsecond) + 1_000_000
end
