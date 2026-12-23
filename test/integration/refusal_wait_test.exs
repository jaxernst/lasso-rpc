defmodule Lasso.RefusalWaitTest do
  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)
      [name, chain] = conn.path_info

      case request["method"] do
        "eth_chainId" ->
          reply(conn, 200, request, %{
            result: "0x" <> Integer.to_string(String.to_integer(chain), 16)
          })

        method when method in ["eth_call", "eth_getBalance"] ->
          send(opts[:observer], {:called, name, chain, System.monotonic_time(:millisecond)})
          answer(conn, request, name, Agent.get(opts[:modes], &Map.get(&1, name, :ok)))

        _other ->
          reply(conn, 200, request, %{result: "0x100"})
      end
    end

    defp answer(conn, request, name, {:busy_until, at}) do
      if System.monotonic_time(:millisecond) < at,
        do: answer(conn, request, name, :busy),
        else: answer(conn, request, name, :ok)
    end

    defp answer(conn, request, name, :ok), do: reply(conn, 200, request, %{result: answer(name)})

    defp answer(conn, request, _name, :busy),
      do: reply(conn, 429, request, %{error: %{code: -32_005, message: "Too many requests"}})

    defp answer(conn, request, _name, {:header_wait, seconds}) do
      conn
      |> put_resp_header("retry-after", seconds)
      |> reply(429, request, %{error: %{code: -32_005, message: "Too many requests"}})
    end

    defp answer(conn, request, _name, :spent) do
      reply(conn, 403, request, %{
        error: %{code: -32_005, message: "Monthly request quota exceeded. Upgrade your plan."}
      })
    end

    defp answer(conn, request, _name, :broken),
      do: reply(conn, 500, request, %{error: %{code: -32_603, message: "internal error"}})

    defp answer(name), do: %{"first" => "0x1", "second" => "0x2"}[name]

    defp reply(conn, status, request, payload),
      do:
        send_resp(
          conn,
          status,
          Jason.encode!(Map.merge(payload, %{jsonrpc: "2.0", id: request["id"]}))
        )
  end

  setup do
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    on_exit(fn -> Application.put_env(:lasso, :http_client, previous) end)

    {:ok, modes} = Agent.start_link(fn -> %{} end)
    ref = {__MODULE__, System.unique_integer([:positive])}
    {:ok, _} = Plug.Cowboy.http(Upstream, [modes: modes, observer: self()], ref: ref, port: 0)
    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)
    %{modes: modes, base: "http://127.0.0.1:#{:ranch.get_port(ref)}"}
  end

  test "a read arriving while the only provider rests is sent once, after the rest", ctx do
    chain = chain(ctx.base, ["first"])
    rest_ends = rest(ctx.modes, chain, "first", 1_000)
    set(ctx.modes, "first", {:busy_until, rest_ends})

    {ms, answer} = timed(fn -> read(chain) end)

    assert answer == "first"
    assert [sent] = drain(chain, "first")
    assert sent >= rest_ends - 10
    assert ms < 2_100
  end

  test "a read arriving while every provider rests is answered by the first rest to end", ctx do
    chain = chain(ctx.base, ["first", "second"])
    first_ends = rest(ctx.modes, chain, "first", 1_000)
    second_ends = rest(ctx.modes, chain, "second", 1_000)
    set(ctx.modes, "first", {:busy_until, first_ends})
    set(ctx.modes, "second", {:busy_until, second_ends})

    assert read(chain) in ["first", "second"]
    assert length(drain(chain, "first") ++ drain(chain, "second")) == 1
  end

  test "a read refused once waits for a provider resting when it was refused", ctx do
    chain = chain(ctx.base, ["first", "second"])
    second_ends = rest(ctx.modes, chain, "second", 1_000)
    set(ctx.modes, "second", {:busy_until, second_ends})
    set(ctx.modes, "first", :busy)

    assert read(chain) == "second"
    assert [_] = drain(chain, "first")
    assert [sent] = drain(chain, "second")
    assert sent >= second_ends - 10
  end

  test "a rest longer than the wait is tried at once, as without waiting", ctx do
    chain = chain(ctx.base, ["first"])
    set(ctx.modes, "first", :spent)
    assert %{"error" => _} = read(chain)
    assert [_] = drain(chain, "first")

    set(ctx.modes, "first", :ok)
    {ms, answer} = timed(fn -> read(chain) end)
    assert answer == "first"
    assert ms < 300
  end

  test "a read whose send failed otherwise does not wait", ctx do
    chain = chain(ctx.base, ["first", "second"])
    second_ends = rest(ctx.modes, chain, "second", 1_500)
    set(ctx.modes, "second", {:busy_until, second_ends})
    set(ctx.modes, "first", :broken)

    {ms, _answer} = timed(fn -> read(chain) end)

    assert ms < 300
    assert [sent] = drain(chain, "second")
    assert sent < second_ends
  end

  test "a read whose client has gone while it waits is not sent", ctx do
    chain = chain(ctx.base, ["first"])
    rest_ends = rest(ctx.modes, chain, "first", 1_000)
    set(ctx.modes, "first", {:busy_until, rest_ends})

    port = LassoWeb.Endpoint.config(:http)[:port]
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

    body =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: 1,
        method: "eth_call",
        params: params("eth_call")
      })

    :ok =
      :gen_tcp.send(socket, [
        "POST /rpc/priority/#{chain} HTTP/1.1\r\nhost: localhost\r\n",
        "content-type: application/json\r\ncontent-length: #{byte_size(body)}\r\n\r\n",
        body
      ])

    Process.sleep(300)
    :ok = :gen_tcp.close(socket)
    Process.sleep(2_200)
    assert drain(chain, "first") == []
  end

  test "a read whose wait would leave less than half its method's timeout is sent at once", ctx do
    chain = chain(ctx.base, ["first"])
    rest_ends = rest(ctx.modes, chain, "first", 2_000)
    set(ctx.modes, "first", {:busy_until, rest_ends})

    {ms, answer} = timed(fn -> read(chain, nil, "eth_getBalance") end)

    assert %{"error" => %{"code" => -32_005}} = answer
    assert [sent] = drain(chain, "first")
    assert sent < rest_ends
    assert ms < 300
  end

  # Rests `name` for `ms`, in whole seconds, with one refused read sent to it alone.
  defp rest(modes, chain, name, ms) do
    set(modes, name, {:header_wait, Integer.to_string(div(ms, 1_000))})
    started = System.monotonic_time(:millisecond)
    read(chain, "/rpc/provider/#{name}/#{chain}")
    assert [_] = drain(chain, name)
    started + ms
  end

  defp chain(base, names) do
    chain = 730_000_000 + rem(System.unique_integer([:positive]), 100_000_000)

    on_exit(fn ->
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
      Providers.Catalog.build_from_config()
    end)

    :ok = ChainHelper.put_chain("public", chain, %{display_name: "Waits", providers: []})

    for {name, priority} <- Enum.with_index(names, 1) do
      provider = %{id: name, name: name, priority: priority, url: "#{base}/#{name}/#{chain}"}
      assert {:ok, ^name} = Providers.add_provider(chain, provider, validate: false)
    end

    chain
  end

  defp set(modes, name, mode), do: Agent.update(modes, &Map.put(&1, name, mode))

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    answer = fun.()
    {System.monotonic_time(:millisecond) - started, answer}
  end

  defp drain(chain, name), do: drain(Integer.to_string(chain), name, [])

  defp drain(chain, name, acc) do
    receive do
      {:called, ^name, ^chain, at} -> drain(chain, name, [at | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp read(chain, path \\ nil, method \\ "eth_call") do
    port = LassoWeb.Endpoint.config(:http)[:port]

    request = %{
      jsonrpc: "2.0",
      id: 1,
      method: method,
      params: params(method)
    }

    :post
    |> Finch.build(
      "http://127.0.0.1:#{port}#{path || "/rpc/priority/#{chain}"}",
      [{"content-type", "application/json"}],
      Jason.encode!(request)
    )
    |> Finch.request(Lasso.Finch)
    |> case do
      {:ok, response} ->
        case Jason.decode!(response.body) do
          %{"result" => "0x1"} -> "first"
          %{"result" => "0x2"} -> "second"
          other -> other
        end

      error ->
        error
    end
  end

  defp params("eth_call"),
    do: [%{to: "0x0000000000000000000000000000000000000001", data: "0x"}, "latest"]

  defp params("eth_getBalance"), do: ["0x0000000000000000000000000000000000000001", "latest"]
end
