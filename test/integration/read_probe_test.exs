defmodule Lasso.ReadProbeTest do
  use ExUnit.Case, async: false

  alias Lasso.Operator.Commands
  alias Lasso.Test.Harness.Fleet

  @moduletag :integration

  setup do
    directory = Application.fetch_env!(:lasso, :backend_config)[:config][:profiles_dir]
    path = Path.join(directory, "public.yml")
    contents = File.read!(path)
    client = Application.fetch_env!(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    test = self()

    events =
      for e <- [:open, :close, :half_open, :proactive_recovery], do: [:lasso, :circuit_breaker, e]

    handler = fn [_, _, e], _, meta, _ -> send(test, {:circuit, e, meta.instance_id}) end
    :telemetry.attach_many(self(), events, handler, nil)

    on_exit(fn ->
      :telemetry.detach(test)
      File.write!(path, contents)
      assert :ok = Commands.reload()
      Application.put_env(:lasso, :http_client, client)
    end)

    {:ok, path: path}
  end

  test "a route that hangs on a read stays out until the replayed read answers", ctx do
    [p1 | _] =
      publish(ctx, [
        %{"eth_getBalance" => {[], {:hold, :hang}}},
        %{"eth_getBalance" => {[], {:answer, "0x2"}}}
      ])

    assert %{"result" => "0x2"} = read()
    assert_receive {:circuit, :open, _}, 12_000

    refute_receive {:circuit, :close, _}, 3_000
    refute_received {:circuit, :half_open, _}
    refute_received {:circuit, :proactive_recovery, _}
    {elapsed, answer} = :timer.tc(fn -> read() end, :millisecond)
    assert %{"result" => "0x2"} = answer
    assert elapsed < 1_000

    Fleet.script(p1, "eth_getBalance", [], {:answer, "0x1"})
    assert_receive {:circuit, :close, _}, 8_000
    assert %{"result" => "0x1"} = read()
  end

  test "a read too heavy for every route opens no circuit", ctx do
    too_heavy = {:error, -32_000, "execution timeout"}

    publish(ctx, [
      %{"eth_getBalance" => {[], {:hold, :hang}}},
      %{"eth_getBalance" => {[], too_heavy}}
    ])

    assert %{"error" => _} = read()
    assert %{"error" => _} = read()
    refute_receive {:circuit, :open, _}, 8_000
  end

  defp read(method \\ "eth_getBalance") do
    port = LassoWeb.Endpoint.config(:http)[:port]

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/profile/public/priority/31337",
        [{"content-type", "application/json"}],
        Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: []})
      )
      |> Finch.request(Lasso.Finch, receive_timeout: 5_000)

    Jason.decode!(response.body)
  end

  defp publish(ctx, scripts) do
    fleets =
      for {methods, n} <- Enum.with_index(scripts, 1) do
        fleet = Fleet.start!(self(), "p#{n}")
        for {m, {calls, fallback}} <- methods, do: Fleet.script(fleet, m, calls, fallback)
        fleet
      end

    Process.put(:fleets, fleets)

    providers =
      for {fleet, n} <- Enum.with_index(fleets, 1) do
        %{
          id: fleet.name,
          url: fleet.url,
          priority: n,
          background_observations: false,
          subscribe_new_heads: false
        }
      end

    config = %{chains: %{anvil: %{chain_id: 31_337, providers: providers}}}
    File.write!(ctx.path, "---\nname: public\nslug: public\n---\n" <> Jason.encode!(config))
    assert :ok = Commands.reload()
    fleets
  end
end
