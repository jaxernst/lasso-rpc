defmodule Lasso.Integration.HedgedReadCapacityTest do
  use ExUnit.Case, async: false
  @moduletag :integration
  @moduletag timeout: 30_000

  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.Providers.{Catalog, InstanceState}
  alias Lasso.RPC.{RequestOptions, RequestPipeline, Response}
  alias Lasso.Testing.ChainHelper

  @balance ["0x0000000000000000000000000000000000000001", "latest"]
  @races 10

  defmodule Endpoint do
    import Plug.Conn
    def init(opts), do: opts

    # The first provider answers just after its hedge point and the second answers at once, so
    # the hedge and the attempt it overtakes both hold response bytes about a millisecond apart.
    def call(conn, _opts) do
      {:ok, bytes, conn} = read_body(conn)
      request = Jason.decode!(bytes)
      [chain, provider] = conn.path_info

      result =
        case {request["method"], provider} do
          {"eth_chainId", _} ->
            "0x" <> Integer.to_string(String.to_integer(chain), 16)

          {"eth_getBalance", "first"} ->
            Process.sleep(204)
            "0x" <> String.duplicate("1", 20_000)

          {"eth_getBalance", "second"} ->
            "0x" <> String.duplicate("2", 20_000)

          _ ->
            "0x64"
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: result}))
    end
  end

  setup do
    ref = {__MODULE__, System.unique_integer([:positive])}

    start_supervised!(
      Plug.Cowboy.child_spec(
        scheme: :http,
        plug: Endpoint,
        options: [port: 0, ref: ref]
      )
    )

    old = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    on_exit(fn -> Application.put_env(:lasso, :http_client, old) end)
    %{port: :ranch.get_port(ref), profile: "public"}
  end

  test "both attempts of a raced read release their response bytes", c do
    before = UpstreamAdmission.stats()
    releases = observe_releases()

    raced =
      for _ <- 1..@races do
        assert {:ok, response, ctx} =
                 RequestPipeline.execute_via_channels(
                   fresh_chain(c),
                   "eth_getBalance",
                   @balance,
                   opts(c)
                 )

        Response.Capacity.release(response, :test_consumed)
        raced?(ctx)
      end

    assert Enum.count(raced, & &1) >= div(@races, 2)

    await(fn -> UpstreamAdmission.stats().response_bytes == before.response_bytes end)
    assert_bytes_released(releases)
  end

  test "a raced read for a monitored caller leaves only the served bytes with that caller", c do
    before = UpstreamAdmission.stats()
    releases = observe_releases()
    caller = spawn(fn -> Process.sleep(:infinity) end)

    raced =
      for _ <- 1..@races do
        chain = fresh_chain(c)
        deadline_us = System.monotonic_time(:microsecond) + 2_000_000
        scope = ExecutionScope.monitored(self(), caller, deadline_us)

        assert {:ok, response, ctx} =
                 RequestPipeline.execute_owned(scope, chain, "eth_getBalance", @balance, opts(c))

        Response.Capacity.release(response, :test_consumed)
        raced?(ctx)
      end

    assert Enum.count(raced, & &1) >= div(@races, 2)

    await(fn -> UpstreamAdmission.stats().response_bytes == before.response_bytes end)
    assert_bytes_released(releases)
    Process.exit(caller, :kill)
  end

  defp observe_releases do
    test = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:lasso, :upstream_admission, :released],
      fn _event, %{bytes: bytes}, %{reason: reason}, _ ->
        send(test, {:released, reason, bytes})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
    id
  end

  # Every served answer stays charged until its consumer releases it, rather than being reclaimed
  # when the task that raced it exits.
  defp assert_bytes_released(id) do
    :telemetry.detach(id)
    released = drain_releases([])
    assert Enum.count(released, &match?({:test_consumed, _}, &1)) == @races
  end

  defp drain_releases(acc) do
    receive do
      {:released, reason, bytes} -> drain_releases([{reason, bytes} | acc])
    after
      0 -> acc
    end
  end

  # Every race runs on a chain of its own, so both routes start unmeasured and race at the floor
  # hedge point.
  defp fresh_chain(%{port: port, profile: profile}) do
    chain = 8_100_000 + System.unique_integer([:positive])
    url = &"http://127.0.0.1:#{port}/#{chain}/#{&1}"

    :ok =
      ChainHelper.put_chain(profile, chain, %{
        chain_id: chain,
        name: "Hedged read capacity",
        providers: [
          %{id: "first", name: "First", priority: 1, url: url.("first")},
          %{id: "second", name: "Second", priority: 2, url: url.("second")}
        ]
      })

    instances = Enum.map(Catalog.get_profile_providers(profile, chain), & &1.instance_id)
    Enum.each(instances, &CircuitBreaker.close({&1, :http}))

    on_exit(fn ->
      ChainHelper.remove_chain(profile, chain)
      Catalog.build_from_config()
      Enum.each(instances, &InstanceState.clear/1)
    end)

    chain
  end

  defp raced?(ctx) do
    Enum.map(ctx.request.attempted_channels, & &1.channel.provider_id) in [
      ["first", "second"],
      ["second", "first"]
    ]
  end

  defp opts(c) do
    %RequestOptions{profile: c.profile, strategy: :priority, transport: :http, timeout_ms: 2_000}
  end

  defp await(check, attempts \\ 100) do
    cond do
      check.() ->
        :ok

      attempts == 0 ->
        flunk("response bytes were not released: #{inspect(UpstreamAdmission.stats())}")

      true ->
        Process.sleep(20)
        await(check, attempts - 1)
    end
  end
end
