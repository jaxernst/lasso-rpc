defmodule Lasso.RateLimitRestTest do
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
      name = opts[:name]

      case request["method"] do
        "eth_chainId" ->
          reply(conn, 200, request, %{result: "0x" <> Integer.to_string(opts[:chain], 16)})

        method when method in ["eth_getBalance", "eth_sendRawTransaction"] ->
          send(opts[:observer], {:called, name, System.monotonic_time(:millisecond)})
          answer(conn, request, name, take_mode(opts[:modes], name))

        _other ->
          reply(conn, 200, request, %{result: "0x100"})
      end
    end

    defp take_mode(modes, name) do
      Agent.get_and_update(modes, fn modes ->
        case Map.get(modes, name, :ok) do
          :refuse_once -> {:refuse, Map.put(modes, name, :ok)}
          mode -> {mode, modes}
        end
      end)
    end

    defp answer(conn, _request, _name, :fail), do: send_resp(conn, 500, "Internal Server Error")

    defp answer(conn, request, name, :ok),
      do: reply(conn, 200, request, %{result: if(name == "first", do: "0x1", else: "0x2")})

    defp answer(conn, request, _name, :refuse), do: too_many(conn, request)

    defp answer(conn, request, _name, {:refuse, retry_after}),
      do: conn |> put_resp_header("retry-after", retry_after) |> too_many(request)

    defp answer(conn, request, _name, {:slow_refuse, delay_ms}) do
      Process.sleep(delay_ms)
      too_many(conn, request)
    end

    defp answer(conn, _request, _name, :spent), do: send_resp(conn, 402, "Payment Required")

    defp too_many(conn, request) do
      reply(conn, 429, request, %{error: %{code: -32_005, message: "Too many requests"}})
    end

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

    chain = 720_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    {:ok, modes} = Agent.start_link(fn -> %{} end)

    on_exit(fn ->
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
      Providers.Catalog.build_from_config()
    end)

    :ok = ChainHelper.put_chain("public", chain, %{display_name: "Rate rest", providers: []})

    for {name, priority} <- [{"first", 1}, {"second", 2}] do
      ref = {__MODULE__, chain, name}

      {:ok, _} =
        Plug.Cowboy.http(Upstream, [chain: chain, name: name, modes: modes, observer: self()],
          ref: ref,
          port: 0
        )

      on_exit(fn -> Plug.Cowboy.shutdown(ref) end)

      assert {:ok, ^name} =
               Providers.add_provider(
                 chain,
                 %{
                   id: name,
                   name: name,
                   priority: priority,
                   url: "http://127.0.0.1:#{:ranch.get_port(ref)}"
                 },
                 validate: false
               )
    end

    %{chain: chain, modes: modes}
  end

  test "a provider refused once without a stated wait is asked first again within half a second",
       %{chain: chain, modes: modes} do
    set(modes, "first", :refuse)
    assert answered_by(chain) == "second"
    assert [_] = drain("first")
    drain("second")

    set(modes, "first", :ok)
    Process.sleep(400)
    assert answered_by(chain) == "first"
    assert drain("second") == []
  end

  test "a provider that keeps refusing is asked less and less, and one answer resets it",
       %{chain: chain, modes: modes} do
    set(modes, "first", :refuse)
    asks = asks_while_reading(chain, 2_300)

    assert length(asks) >= 4, "asked #{length(asks)} times in 2.3 s"
    gaps = asks |> Enum.chunk_every(2, 1, :discard) |> Enum.map(fn [a, b] -> b - a end)
    assert hd(gaps) < 600

    for [shorter, longer] <- Enum.chunk_every(gaps, 2, 1, :discard),
        do: assert(longer > shorter * 1.4, "gaps #{inspect(gaps)}")

    set(modes, "first", :ok)
    assert eventually_answered_by(chain, "first", 5_000)

    set(modes, "first", :refuse)
    assert answered_by(chain) == "second"
    assert_receive {:called, "first", _}
    set(modes, "first", :ok)
    Process.sleep(400)
    assert answered_by(chain) == "first"
  end

  test "a burst of refusals in flight together counts as one", %{chain: chain, modes: modes} do
    set(modes, "first", {:slow_refuse, 150})

    results =
      1..8
      |> Task.async_stream(fn _ -> answered_by(chain) end, max_concurrency: 8, timeout: 10_000)
      |> Enum.map(fn {:ok, by} -> by end)

    assert results == List.duplicate("second", 8)
    assert length(drain("first")) == 8

    Process.sleep(350)
    assert answered_by(chain) == "second"
    assert [_] = drain("first")

    Process.sleep(650)
    assert answered_by(chain) == "second"
    assert [_] = drain("first")
  end

  test "a stated Retry-After is honoured", %{chain: chain, modes: modes} do
    set(modes, "first", {:refuse, "1"})
    assert answered_by(chain) == "second"
    assert_receive {:called, "first", _}

    set(modes, "first", :ok)
    Process.sleep(400)
    assert answered_by(chain) == "second"
    refute_received {:called, "first", _}

    Process.sleep(800)
    assert answered_by(chain) == "first"
  end

  test "a used-up provider beside a healthy one loses no reads", %{chain: chain, modes: modes} do
    set(modes, "first", :spent)

    answers =
      for _ <- 1..60 do
        Process.sleep(30)
        answered_by(chain)
      end

    assert answers == List.duplicate("second", 60)
    asked = length(drain("first"))
    assert asked in 1..6, "used-up provider asked #{asked} times"
  end

  test "with no refusals every read goes to the first provider once", %{chain: chain} do
    for _ <- 1..20, do: assert(answered_by(chain) == "first")
    assert length(drain("first")) == 20
    assert drain("second") == []
  end

  test "a read every provider refuses briefly is answered by a second walk",
       %{chain: chain, modes: modes} do
    set(modes, "first", :refuse_once)
    set(modes, "second", :refuse_once)

    assert answered_by(chain) in ["first", "second"]
    assert length(drain("first")) + length(drain("second")) == 3
  end

  test "a write every provider refuses is never sent again", %{chain: chain, modes: modes} do
    set(modes, "first", :refuse_once)
    set(modes, "second", :refuse_once)

    assert %{"error" => _} =
             answered_by(chain, "eth_sendRawTransaction", ["0x02f86c0180808080808080c0"])

    Process.sleep(1_200)
    assert length(drain("first")) <= 1
    assert length(drain("second")) <= 1
  end

  test "a read refused once and failed once is not walked again", %{chain: chain, modes: modes} do
    set(modes, "first", :refuse_once)
    set(modes, "second", :fail)

    assert %{"error" => _} = answered_by(chain)
    assert [_] = drain("first")
    assert [_] = drain("second")
  end

  defp set(modes, name, mode), do: Agent.update(modes, &Map.put(&1, name, mode))

  defp asks_while_reading(chain, duration_ms) do
    stop = System.monotonic_time(:millisecond) + duration_ms

    Stream.repeatedly(fn ->
      answered_by(chain)
      Process.sleep(40)
    end)
    |> Stream.take_while(fn _ -> System.monotonic_time(:millisecond) < stop end)
    |> Stream.run()

    drain("first")
  end

  defp eventually_answered_by(chain, name, within_ms) do
    stop = System.monotonic_time(:millisecond) + within_ms

    Enum.reduce_while(Stream.repeatedly(fn -> :tick end), false, fn _, _ ->
      cond do
        answered_by(chain) == name -> {:halt, true}
        System.monotonic_time(:millisecond) > stop -> {:halt, false}
        true -> Process.sleep(40) && {:cont, false}
      end
    end)
  end

  defp drain(name, acc \\ []) do
    receive do
      {:called, ^name, at} -> drain(name, [at | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp answered_by(
         chain,
         method \\ "eth_getBalance",
         params \\ ["0x0000000000000000000000000000000000000001", "latest"]
       ) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    request = %{jsonrpc: "2.0", id: 1, method: method, params: params}

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/priority/#{chain}",
        [{"content-type", "application/json"}],
        Jason.encode!(request)
      )
      |> Finch.request(Lasso.Finch)

    case Jason.decode!(response.body) do
      %{"result" => "0x1"} -> "first"
      %{"result" => "0x2"} -> "second"
      other -> other
    end
  end
end
