defmodule Lasso.BreakerRestartHalfOpenTest do
  @moduledoc """
  A circuit breaker process that dies and is restarted by its supervisor while its circuit is
  half-open, seen through the HTTP endpoint of a chain with one provider. Background
  observations are off, so only client reads can test the provider.
  """

  use ExUnit.Case, async: false

  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Providers
  alias Lasso.Providers.Catalog
  alias Lasso.Test.Eventually
  alias Lasso.Testing.ChainHelper

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, bytes, conn} = read_body(conn)
      body = Jason.decode!(bytes)

      case {body["method"], Agent.get(opts[:mode], & &1)} do
        {"eth_chainId", _mode} ->
          reply(conn, body, "0x" <> Integer.to_string(opts[:chain], 16))

        {_method, :fail} ->
          send_resp(conn, 500, "internal error")

        {_method, :answer} ->
          reply(conn, body, "answered")

        {_method, :hold} ->
          send(opts[:owner], {:held, self()})

          receive do
            :release -> reply(conn, body, "released")
          after
            10_000 -> send_resp(conn, 500, "never released")
          end
      end
    end

    defp reply(conn, body, result),
      do: send_resp(conn, 200, Jason.encode!(%{jsonrpc: "2.0", id: body["id"], result: result}))
  end

  setup do
    chain = 700_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    mode = start_supervised!({Agent, fn -> :answer end})
    ref = {__MODULE__, chain}
    previous = Application.get_env(:lasso, :http_client)
    previous_timeouts = Application.get_env(:lasso, :method_timeouts)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)

    # Longer than the test needs, so the held read outlives every step after it.
    Application.put_env(
      :lasso,
      :method_timeouts,
      Map.put(previous_timeouts || %{}, "web3_clientVersion", 8_000)
    )

    :ok =
      ChainHelper.put_chain("public", chain, %{
        providers: [],
        head_policy: "off",
        monitoring: %{background_observations: false}
      })

    {:ok, _} =
      Plug.Cowboy.http(Upstream, [owner: self(), chain: chain, mode: mode], ref: ref, port: 0)

    id = "breaker-restart-#{chain}"

    assert {:ok, ^id} =
             Providers.add_provider(
               chain,
               %{
                 id: id,
                 name: id,
                 url: "http://127.0.0.1:#{:ranch.get_port(ref)}",
                 subscribe_new_heads: false
               },
               validate: false
             )

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, previous)

      if previous_timeouts,
        do: Application.put_env(:lasso, :method_timeouts, previous_timeouts),
        else: Application.delete_env(:lasso, :method_timeouts)

      Providers.remove_provider(chain, id)
      Plug.Cowboy.shutdown(ref)
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
    end)

    assert %{"result" => "answered"} = rpc(chain)
    breaker = {Catalog.lookup_instance_id("public", chain, id), :http}
    half_open(chain, mode, breaker)

    %{chain: chain, mode: mode, breaker: breaker}
  end

  test "a breaker restarted between half-open attempts serves the next read", ctx do
    Agent.update(ctx.mode, fn _ -> :answer end)
    restart(ctx.breaker)
    assert %{"result" => "answered"} = rpc(ctx.chain)
  end

  test "a breaker restarted during a half-open attempt serves the next read before it ends",
       ctx do
    Agent.update(ctx.mode, fn _ -> :hold end)
    held = Task.async(fn -> rpc(ctx.chain) end)
    assert_receive {:held, upstream}, 5_000

    # One half-open attempt at a time: while the breaker lives, the next read is refused.
    Agent.update(ctx.mode, fn _ -> :answer end)
    assert %{"error" => _} = rpc(ctx.chain)

    restart(ctx.breaker)
    assert %{"result" => "answered"} = rpc(ctx.chain)

    assert Task.yield(held, 0) == nil
    send(upstream, :release)
    assert %{"result" => "released"} = Task.await(held)
    assert %{"result" => "answered"} = rpc(ctx.chain)
  end

  defp half_open(chain, mode, breaker) do
    Agent.update(mode, fn _ -> :fail end)

    Eventually.assert_eventually(fn ->
      rpc(chain)
      CircuitBreaker.get_state(breaker).state == :open
    end)

    Eventually.assert_eventually(fn -> CircuitBreaker.get_state(breaker).state == :half_open end)
  end

  defp restart(breaker) do
    name = CircuitBreaker.via_name(breaker)
    pid = GenServer.whereis(name)
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 1_000

    Eventually.assert_eventually(fn ->
      restarted = CircuitBreaker.safe_whereis(name)
      is_pid(restarted) and restarted != pid and is_map(CircuitBreaker.get_state(breaker))
    end)
  end

  defp rpc(chain) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    url = "http://127.0.0.1:#{port}/rpc/profile/public/priority/#{chain}"

    body =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: System.unique_integer([:positive]),
        method: "web3_clientVersion",
        params: []
      })

    {:ok, response} =
      Finch.build(:post, url, [{"content-type", "application/json"}], body)
      |> Finch.request(Lasso.Finch, receive_timeout: 12_000)

    Jason.decode!(response.body)
  end
end
