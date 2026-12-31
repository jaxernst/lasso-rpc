defmodule Lasso.StalledDeadlineConnectionTest do
  @moduledoc """
  Reads that hang until their deadline, seen through the HTTP endpoint of a chain with one
  provider, with and without a stall of the processes that end them. A connection that still
  owes a reply must not carry another request: the provider would not read it until that
  reply was sent.
  """

  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  @method "web3_clientVersion"
  @budget_ms 500
  # Longer than the budget plus a second.
  @stall_ms 2_200
  # The health probe that a timeout asks for can take one idle connection before the next read
  # does, so more than one read hangs.
  @reads 3

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, bytes, conn} = read_body(conn)
      body = Jason.decode!(bytes)

      cond do
        body["method"] == "eth_chainId" ->
          reply(conn, body, "0x" <> Integer.to_string(opts[:chain], 16))

        Agent.get(opts[:hold], & &1) ->
          {_adapter, request} = conn.adapter
          send(opts[:owner], {:held, request.pid})
          Process.sleep(10_000)
          reply(conn, body, "late")

        true ->
          reply(conn, body, "answered")
      end
    end

    defp reply(conn, body, result),
      do: send_resp(conn, 200, Jason.encode!(%{jsonrpc: "2.0", id: body["id"], result: result}))
  end

  setup do
    chain = 600_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    hold = start_supervised!({Agent, fn -> false end})
    ref = {__MODULE__, chain}
    previous = Application.get_env(:lasso, :http_client)
    previous_timeouts = Application.get_env(:lasso, :method_timeouts)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)

    Application.put_env(
      :lasso,
      :method_timeouts,
      Map.put(previous_timeouts || %{}, @method, @budget_ms)
    )

    :ok =
      ChainHelper.put_chain("public", chain, %{
        providers: [],
        head_policy: "off",
        monitoring: %{background_observations: false}
      })

    {:ok, _} =
      Plug.Cowboy.http(Upstream, [chain: chain, hold: hold, owner: self()], ref: ref, port: 0)

    port = :ranch.get_port(ref)
    id = "stalled-deadline-#{chain}"

    assert {:ok, ^id} =
             Providers.add_provider(
               chain,
               %{
                 id: id,
                 name: id,
                 url: "http://127.0.0.1:#{port}",
                 subscribe_new_heads: false
               },
               validate: false
             )

    # Runs in the process that waits for the provider's reply. Its callers are the attempt and
    # the request, which end it at the deadline.
    owner = self()
    handler = "stalled-deadline-#{chain}"

    :ok =
      :telemetry.attach(
        handler,
        [:finch, :send, :stop],
        fn _event, _measurements, %{request: request}, _config ->
          if request.port == port and IO.iodata_to_binary(request.body) =~ @method,
            do: send(owner, {:sent, Process.get(:"$callers")})
        end,
        nil
      )

    on_exit(fn ->
      :telemetry.detach(handler)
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
    assert_receive {:sent, _callers}
    %{chain: chain, hold: hold}
  end

  test "reads after ones that hung to their deadline are answered", ctx do
    hang(ctx, fn _callers -> :ok end)
    assert_answered(ctx)
  end

  test "reads after ones whose deadline was enforced over a second late are answered", ctx do
    hang(ctx, fn callers ->
      Enum.each(callers, &:erlang.suspend_process/1)
      Process.sleep(@stall_ms)
      Enum.each(callers, &:erlang.resume_process/1)
    end)

    assert_answered(ctx)
  end

  defp hang(ctx, during) do
    Agent.update(ctx.hold, fn _ -> true end)
    reads = for _ <- 1..@reads, do: Task.async(fn -> rpc(ctx.chain) end)

    callers =
      for _ <- 1..@reads do
        assert_receive {:sent, [_attempt, _request | _] = callers}, @budget_ms
        callers
      end

    # The process that serves one connection ends when that connection closes.
    connections =
      for _ <- 1..@reads do
        assert_receive {:held, connection}, @budget_ms
        Process.monitor(connection)
      end

    during.(callers |> List.flatten() |> Enum.uniq())
    for read <- reads, do: assert(%{"error" => _} = Task.await(read, 10_000))

    # Checked before any later read, so neither a fresh connection nor one closed for being idle
    # when next used can hide a connection kept with its reply still owed.
    for connection <- connections do
      assert_receive {:DOWN, ^connection, :process, _pid, _reason},
                     1_000,
                     "a connection stayed open after its read timed out"
    end

    Agent.update(ctx.hold, fn _ -> false end)
  end

  defp assert_answered(ctx) do
    assert for(_ <- 1..@reads, do: rpc(ctx.chain)["result"]) ==
             List.duplicate("answered", @reads)
  end

  defp rpc(chain) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    url = "http://127.0.0.1:#{port}/rpc/profile/public/priority/#{chain}"

    body =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: System.unique_integer([:positive]),
        method: @method,
        params: []
      })

    {:ok, response} =
      Finch.build(:post, url, [{"content-type", "application/json"}], body)
      |> Finch.request(Lasso.Finch, receive_timeout: 10_000)

    Jason.decode!(response.body)
  end
end
