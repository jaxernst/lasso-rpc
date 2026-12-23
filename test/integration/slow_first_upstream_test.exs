defmodule Lasso.Integration.SlowFirstUpstreamTest do
  @moduledoc """
  A client WebSocket `eth_getBalance` at `latest` under the priority strategy, with two
  upstreams that each serve HTTP and WebSocket. The first hangs on both transports; the second
  answers at once. A hang belongs to the instance, not the wire, so the read must reach the
  second upstream before its 2 s deadline.
  """
  use ExUnit.Case, async: false

  alias Lasso.Operator.Commands
  alias Lasso.Test.Harness.{Fleet, Rpc}

  @moduletag :integration
  @balance ["0x0000000000000000000000000000000000000001", "latest"]

  setup do
    directory = Application.fetch_env!(:lasso, :backend_config)[:config][:profiles_dir]
    path = Path.join(directory, "public.yml")
    contents = File.read!(path)
    client = Application.fetch_env!(:lasso, :http_client)
    ws_client = Application.fetch_env!(:lasso, :ws_client_module)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)
    up1 = Fleet.start!(self(), "up1")
    up2 = Fleet.start!(self(), "up2")

    on_exit(fn ->
      File.write!(path, contents)
      assert :ok = Commands.reload()
      Application.put_env(:lasso, :http_client, client)
      Application.put_env(:lasso, :ws_client_module, ws_client)
    end)

    File.write!(path, profile([up1, up2]))
    assert :ok = Commands.reload()
    {:ok, up1: up1, up2: up2}
  end

  test "a read whose first upstream hangs on every transport is answered by the second", ctx do
    Fleet.script(ctx.up1, "eth_getBalance", [], {:hold, :hang})
    port = LassoWeb.Endpoint.config(:http)[:port]
    wire = Rpc.wire!("ws://127.0.0.1:#{port}/ws/rpc/profile/public/priority/31337")
    on_exit(fn -> if Process.alive?(wire.pid), do: GenServer.stop(wire.pid) end)

    Rpc.send!(wire, "eth_chainId", [], 1)
    assert_receive {:rpc_frame, _, {:text, _}}, 3_000
    Process.sleep(1_500)
    flush()

    started = System.monotonic_time(:millisecond)
    Rpc.send!(wire, "eth_getBalance", @balance, 2)
    {bytes, answered, calls} = await(started, [])

    IO.puts("answer at #{answered} ms: #{bytes}")
    IO.puts("calls: #{inspect(calls)}")

    assert %{"result" => "0x10"} = Jason.decode!(bytes)
    assert answered < 2_000
    assert [{"up1", _, _} | _] = calls
    assert Enum.any?(calls, &match?({"up2", _, _}, &1))
  end

  # The calls each upstream receives, each at the time it arrives, until the answer.
  defp await(started, calls) do
    receive do
      {:fleet, _, %{fleet: fleet, transport: transport, request: %{"method" => "eth_getBalance"}}} ->
        await(started, [{fleet, transport, elapsed(started)} | calls])

      {:rpc_frame, _, {:text, bytes}} ->
        {bytes, elapsed(started), Enum.reverse(calls)}
    after
      3_000 -> flunk("no answer, calls: #{inspect(Enum.reverse(calls))}")
    end
  end

  defp elapsed(started), do: System.monotonic_time(:millisecond) - started

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end

  defp profile(fleets) do
    providers =
      fleets
      |> Enum.with_index(1)
      |> Enum.map(fn {fleet, priority} ->
        %{
          id: fleet.name,
          url: fleet.url,
          ws_url: fleet.ws_url,
          priority: priority,
          background_observations: false,
          subscribe_new_heads: false
        }
      end)

    config = %{
      chains: %{
        anvil: %{
          chain_id: 31337,
          providers: providers,
          monitoring: %{http_heads_interval_ms: 1_000, chain_identity_interval_ms: 1_000}
        }
      }
    }

    "---\nname: public\nslug: public\n---\n" <> Jason.encode!(config)
  end
end
