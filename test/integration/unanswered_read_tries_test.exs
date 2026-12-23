defmodule Lasso.UnansweredReadTriesTest do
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

  @page {:status, 503, [], "<html>Service Unavailable</html>"}
  @unknown {:error, -32_000, "provider said no: unrecognized condition"}
  @quota {:error, -32_005, "Too many requests"}

  test "a read behind three providers that answer with an error page reaches the fourth", ctx do
    publish(ctx, [@page, @page, @page, {:answer, "0x10"}])

    assert %{"result" => "0x10"} = read()
    assert asked() == [1, 1, 1, 1]
  end

  test "a read every provider answers with an error page asks each once", ctx do
    publish(ctx, List.duplicate(@page, 5))

    assert %{"error" => _} = read()
    assert asked() == [1, 1, 1, 1, 1]
  end

  test "a JSON-RPC error still spends one of the three tries", ctx do
    publish(ctx, [@unknown, @unknown, @unknown, {:answer, "0x10"}])

    assert %{"error" => _} = read()
    assert asked() == [1, 1, 1, 0]
  end

  test "a quota refusal still spends one of the three tries", ctx do
    publish(ctx, [@quota, @quota, @quota, {:answer, "0x10"}])

    assert %{"error" => %{"code" => -32_005}} = read()
    assert asked() == [1, 1, 1, 0]
  end

  test "error pages beside JSON-RPC errors free only the pages", ctx do
    publish(ctx, [@page, @unknown, @page, @unknown, @unknown, {:answer, "0x10"}])

    assert %{"error" => _} = read()
    assert asked() == [1, 1, 1, 1, 1, 0]
  end

  test "a transaction send behind error pages keeps its own limit", ctx do
    publish(ctx, [@page, @page, @page, {:answer, "0x" <> String.duplicate("a", 64)}])

    read("eth_sendRawTransaction", ["0x02"])
    assert Enum.sum(asked("eth_sendRawTransaction")) <= 3
    assert List.last(asked("eth_sendRawTransaction")) == 0
  end

  defp read(method \\ "eth_getBalance", params \\ []) do
    port = LassoWeb.Endpoint.config(:http)[:port]

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/profile/public/priority/31337",
        [{"content-type", "application/json"}],
        Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params})
      )
      |> Finch.request(Lasso.Finch, receive_timeout: 5_000)

    Jason.decode!(response.body)
  end

  defp asked(method \\ "eth_getBalance") do
    counts = Enum.frequencies(for %{request: %{"method" => ^method}} = c <- calls(), do: c.fleet)
    for n <- 1..length(Process.get(:fleets)), do: Map.get(counts, "p#{n}", 0)
  end

  defp calls,
    do:
      Enum.flat_map(Process.get(:fleets), &Enum.filter(Fleet.drain(&1), fn c -> c[:request] end))

  defp publish(ctx, actions) do
    fleets =
      for {action, n} <- Enum.with_index(actions, 1) do
        fleet = Fleet.start!(self(), "p#{n}")

        for m <- ["eth_getBalance", "eth_sendRawTransaction"],
            do: Fleet.script(fleet, m, [], action)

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
