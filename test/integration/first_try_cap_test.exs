defmodule Lasso.FirstTryCapTest do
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

    on_exit(fn ->
      File.write!(path, contents)
      assert :ok = Commands.reload()
      Application.put_env(:lasso, :http_client, client)
    end)

    {:ok, path: path}
  end

  test "a route that answered quickly before is left after a second, not three", ctx do
    quick = for _ <- 1..5, do: {:answer, "0x1"}

    publish(ctx, [
      %{"eth_call" => {quick, {:hold, :hang}}},
      %{"eth_call" => {[], {:answer, "0x2"}}}
    ])

    for _ <- 1..5, do: assert(%{"result" => "0x1"} = read())

    {ms, answer} = :timer.tc(&read/0, :millisecond)
    assert answer["result"] == "0x2"
    assert ms >= 900 and ms < 1_800
    assert asked() == [6, 1]
  end

  test "a route with no answers yet keeps the whole first share", ctx do
    publish(ctx, [
      %{"eth_call" => {[], {:hold, :hang}}},
      %{"eth_call" => {[], {:answer, "0x2"}}}
    ])

    {ms, answer} = :timer.tc(&read/0, :millisecond)
    assert answer["result"] == "0x2"
    assert ms >= 2_800
  end

  defp read(method \\ "eth_call") do
    port = LassoWeb.Endpoint.config(:http)[:port]

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/profile/public/priority/31337",
        [{"content-type", "application/json"}],
        Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: []})
      )
      |> Finch.request(Lasso.Finch, receive_timeout: 10_000)

    Jason.decode!(response.body)
  end

  defp asked(method \\ "eth_call") do
    calls = Enum.flat_map(Process.get(:fleets), &Fleet.drain/1)
    counts = Enum.frequencies(for %{request: %{"method" => ^method}} = c <- calls, do: c.fleet)
    for n <- 1..length(Process.get(:fleets)), do: Map.get(counts, "p#{n}", 0)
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
  end
end
