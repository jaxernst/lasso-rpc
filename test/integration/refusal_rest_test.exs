defmodule Lasso.RefusalRestTest do
  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  # One fake plan per name, shared by every chain that points at it.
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

        "eth_getBalance" ->
          send(opts[:observer], {:called, name, chain, System.monotonic_time(:millisecond)})
          answer(conn, request, name, Agent.get(opts[:modes], &Map.get(&1, name, :ok)))

        "eth_blockNumber" ->
          send(opts[:observer], {:head, name, chain})
          answer(conn, request, name, Agent.get(opts[:modes], &Map.get(&1, {name, :head}, :head)))

        _other ->
          reply(conn, 200, request, %{result: "0x100"})
      end
    end

    defp answer(conn, request, name, :ok), do: reply(conn, 200, request, %{result: answer(name)})
    defp answer(conn, request, _name, :head), do: reply(conn, 200, request, %{result: "0x100"})

    defp answer(conn, request, _name, :busy),
      do: reply(conn, 429, request, %{error: %{code: -32_005, message: "Too many requests"}})

    defp answer(conn, request, _name, :busy_in_200),
      do: reply(conn, 200, request, %{error: %{code: -32_005, message: "Too many requests"}})

    defp answer(conn, request, name, {:slow, delay_ms, mode}) do
      Process.sleep(delay_ms)
      answer(conn, request, name, mode)
    end

    defp answer(conn, request, _name, {:spent_wait, seconds}) do
      conn
      |> put_resp_header("retry-after", seconds)
      |> reply(429, request, %{
        error: %{code: 429, message: "Monthly capacity limit exceeded. Upgrade your plan."}
      })
    end

    defp answer(conn, request, _name, {:header_wait, seconds}) do
      conn
      |> put_resp_header("retry-after", seconds)
      |> reply(429, request, %{error: %{code: -32_005, message: "Too many requests"}})
    end

    defp answer(conn, request, _name, {:body_wait, seconds}) do
      reply(conn, 200, request, %{
        error: %{code: -32_005, message: "Too many requests", data: %{retry_after: seconds}}
      })
    end

    defp answer(conn, request, _name, :spent) do
      reply(conn, 403, request, %{
        error: %{code: -32_005, message: "Monthly request quota exceeded. Upgrade your plan."}
      })
    end

    defp answer(conn, request, _name, :spent_at_503) do
      reply(conn, 503, request, %{
        error: %{code: -32_000, message: "Monthly request quota exceeded. Upgrade your plan."}
      })
    end

    defp answer(conn, request, _name, :spent_in_200) do
      reply(conn, 200, request, %{
        error: %{
          code: 35,
          message: "You have reached the free tier monthly limit, please upgrade your plan"
        }
      })
    end

    defp answer(conn, request, _name, {:spent_402, id}) do
      body = %{
        jsonrpc: "2.0",
        id: reply_id(id, request),
        error: %{
          code: 402,
          event: -33_000,
          message: "Payment Required",
          details: "You have reached your daily credit limit."
        }
      }

      send_resp(conn, 402, Jason.encode!(body))
    end

    defp reply_id(:fixed, _request), do: 1
    defp reply_id(:null, _request), do: nil
    defp reply_id(:same, request), do: request["id"]

    defp answer(name), do: %{"first" => "0x1", "second" => "0x2", "third" => "0x3"}[name]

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

    {:ok, _} =
      Plug.Cowboy.http(Upstream, [modes: modes, observer: self()], ref: ref, port: 0)

    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)
    %{modes: modes, base: "http://127.0.0.1:#{:ranch.get_port(ref)}"}
  end

  defp chain(base, names, settings \\ %{}) do
    chain = 720_000_000 + rem(System.unique_integer([:positive]), 100_000_000)

    on_exit(fn ->
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
      Providers.Catalog.build_from_config()
    end)

    :ok =
      ChainHelper.put_chain(
        "public",
        chain,
        Map.merge(%{display_name: "Refusals", providers: []}, settings)
      )

    for {name, priority} <- Enum.with_index(names, 1) do
      provider = %{id: name, name: name, priority: priority, url: "#{base}/#{name}/#{chain}"}
      assert {:ok, ^name} = Providers.add_provider(chain, provider, validate: false)
    end

    chain
  end

  describe "a busy second" do
    test "rests a provider about a quarter second, then asks it first again", ctx do
      for mode <- [:busy, :busy_in_200] do
        chain = chain(ctx.base, ["first", "second"])
        set(ctx.modes, "first", mode)
        assert answered_by(chain) == "second"
        assert [_] = drain(chain, "first")

        set(ctx.modes, "first", :ok)
        Process.sleep(400)
        assert answered_by(chain) == "first"
      end
    end
  end

  describe "a busy minute" do
    test "asks a provider that keeps refusing less and less, and one answer resets it", ctx do
      chain = chain(ctx.base, ["first", "second"])
      set(ctx.modes, "first", :busy)
      asks = asks_while_reading(chain, 2_300)

      assert length(asks) >= 4, "asked #{length(asks)} times in 2.3 s"
      gaps = asks |> Enum.chunk_every(2, 1, :discard) |> Enum.map(fn [a, b] -> b - a end)

      for [shorter, longer] <- Enum.chunk_every(gaps, 2, 1, :discard),
          do: assert(longer > shorter * 1.4, "gaps #{inspect(gaps)}")

      set(ctx.modes, "first", :ok)
      assert eventually_answered_by(chain, "first", 5_000)

      set(ctx.modes, "first", :busy)
      assert answered_by(chain) == "second"
      set(ctx.modes, "first", :ok)
      Process.sleep(400)
      assert answered_by(chain) == "first"
    end
  end

  describe "a stated wait" do
    test "is honoured from a Retry-After header and from a JSON-RPC error body", ctx do
      for mode <- [{:header_wait, "1"}, {:body_wait, 1}] do
        chain = chain(ctx.base, ["first", "second"])
        set(ctx.modes, "first", mode)
        assert answered_by(chain) == "second"
        assert [_] = drain(chain, "first")

        set(ctx.modes, "first", :ok)
        Process.sleep(500)
        assert answered_by(chain) == "second"
        assert drain(chain, "first") == []

        Process.sleep(700)
        assert answered_by(chain) == "first"
      end
    end
  end

  describe "a refusal that keeps stating a one-second wait" do
    test "for a used-up month rests 1, 1, 1, 2 and 4 seconds, and one answer resets it", ctx do
      assert_stated_wait_doubles(ctx, {:spent_wait, "1"})
    end

    test "for a busy second rests a bit longer each time, and one answer resets it", ctx do
      assert_stated_wait_doubles(ctx, {:header_wait, "1"})
    end
  end

  describe "reads in flight when a refusal lands" do
    test "leave the rest as it is and double the next one only once", ctx do
      chain = chain(ctx.base, ["first", "second"])
      set(ctx.modes, "first", {:slow, 200, :busy})

      answers =
        1..10
        |> Task.async_stream(fn _ -> answered_by(chain) end, max_concurrency: 10)
        |> Enum.map(fn {:ok, answer} -> answer end)

      assert answers == List.duplicate("second", 10)
      assert [_, _ | _] = drain(chain, "first")

      Process.sleep(300)
      set(ctx.modes, "first", :busy)
      assert answered_by(chain) == "second"
      assert [_] = drain(chain, "first")

      set(ctx.modes, "first", :ok)
      Process.sleep(700)
      assert answered_by(chain) == "first"
    end
  end

  describe "a head check" do
    test "waits out a stated wait before it checks again", ctx do
      set(ctx.modes, {"first", :head}, {:header_wait, "9"})
      chain = chain(ctx.base, ["first"], %{block_time_ms: 1_000})
      chain_name = Integer.to_string(chain)
      assert_receive {:head, "first", ^chain_name}, 15_000
      set(ctx.modes, {"first", :head}, :head)

      refute_receive {:head, "first", ^chain_name}, 7_500
      assert_receive {:head, "first", ^chain_name}, 8_000
    end
  end

  describe "a used-up month" do
    test "is asked once, not again, and an answer as a last resort brings it back", ctx do
      for mode <- [:spent, :spent_in_200, :spent_at_503] do
        chain = chain(ctx.base, ["first", "second"])
        set(ctx.modes, "first", mode)
        set(ctx.modes, "second", :ok)

        for _ <- 1..30 do
          Process.sleep(50)
          assert answered_by(chain) == "second"
        end

        assert [_] = drain(chain, "first")

        set(ctx.modes, "first", :ok)
        set(ctx.modes, "second", :busy)
        assert answered_by(chain) == "first"
        set(ctx.modes, "second", :ok)
        Process.sleep(300)
        assert answered_by(chain) == "first"
      end
    end

    test "seen by a head check rests the provider for client reads too", ctx do
      chain = chain(ctx.base, ["first", "second"])
      chain_name = Integer.to_string(chain)
      assert_receive {:head, "first", ^chain_name}, 15_000
      assert answered_by(chain) == "first"
      assert [_] = drain(chain, "first")

      set(ctx.modes, {"first", :head}, :spent)
      flush_heads("first", chain_name)
      assert_receive {:head, "first", ^chain_name}, 15_000
      Process.sleep(200)

      for _ <- 1..5, do: assert(answered_by(chain) == "second")
      assert drain(chain, "first") == []
    end
  end

  describe "a generic used-up 402 body" do
    test "rests the provider whatever id it carries", ctx do
      for id <- [:fixed, :null, :same] do
        chain = chain(ctx.base, ["first", "second"])
        set(ctx.modes, "first", {:spent_402, id})

        for _ <- 1..20, do: assert(answered_by(chain) == "second")
        assert [_] = drain(chain, "first")
      end
    end

    test "seen by a head check rests the provider for client reads too", ctx do
      chain = chain(ctx.base, ["first", "second"])
      chain_name = Integer.to_string(chain)
      assert_receive {:head, "first", ^chain_name}, 15_000
      assert answered_by(chain) == "first"
      assert [_] = drain(chain, "first")

      set(ctx.modes, {"first", :head}, {:spent_402, :fixed})
      flush_heads("first", chain_name)
      assert_receive {:head, "first", ^chain_name}, 15_000
      Process.sleep(200)

      for _ <- 1..5, do: assert(answered_by(chain) == "second")
      assert drain(chain, "first") == []
    end

    test "from the only provider is asked on every read and returned as an error", ctx do
      chain = chain(ctx.base, ["first"])
      set(ctx.modes, "first", {:spent_402, :fixed})

      for _ <- 1..5, do: assert(%{"error" => %{}} = answered_by(chain))
      assert length(drain(chain, "first")) == 5
    end
  end

  describe "one plan on two chains" do
    test "each chain learns from its own one refusal", ctx do
      chain_a = chain(ctx.base, ["first", "second"])
      chain_b = chain(ctx.base, ["first", "second"])
      set(ctx.modes, "first", :spent)

      for _ <- 1..10 do
        assert answered_by(chain_a) == "second"
        assert answered_by(chain_b) == "second"
      end

      assert [_] = drain(chain_a, "first")
      assert [_] = drain(chain_b, "first")
    end
  end

  describe "when nobody refuses" do
    test "every read goes to the first provider once", ctx do
      chain = chain(ctx.base, ["first", "second"])
      for _ <- 1..20, do: assert(answered_by(chain) == "first")
      assert length(drain(chain, "first")) == 20
      assert drain(chain, "second") == []
    end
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

    drain(chain, "first")
  end

  defp assert_stated_wait_doubles(ctx, mode) do
    chain = chain(ctx.base, ["first", "second"])
    set(ctx.modes, "first", mode)
    asks = asks_while_reading(chain, 11_000)
    gaps = asks |> Enum.chunk_every(2, 1, :discard) |> Enum.map(fn [a, b] -> b - a end)
    assert length(gaps) == 5, "gaps #{inspect(gaps)}"

    for {gap, rest} <- Enum.zip(gaps, [1_000, 1_000, 1_000, 2_000, 4_000]),
        do: assert(gap >= rest - 20 and gap < rest + 600, "gaps #{inspect(gaps)}")

    set(ctx.modes, "first", :ok)
    assert eventually_answered_by(chain, "first", 9_000)

    set(ctx.modes, "first", mode)
    assert answered_by(chain) == "second"
    set(ctx.modes, "first", :ok)
    Process.sleep(1_200)
    assert answered_by(chain) == "first"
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

  defp drain(chain, name), do: drain(Integer.to_string(chain), name, [])

  defp drain(chain, name, acc) do
    receive do
      {:called, ^name, ^chain, at} -> drain(chain, name, [at | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp flush_heads(name, chain) do
    receive do
      {:head, ^name, ^chain} -> flush_heads(name, chain)
    after
      0 -> :ok
    end
  end

  defp answered_by(chain) do
    port = LassoWeb.Endpoint.config(:http)[:port]

    request = %{
      jsonrpc: "2.0",
      id: 42,
      method: "eth_getBalance",
      params: ["0x0000000000000000000000000000000000000001", "latest"]
    }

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
      %{"result" => "0x3"} -> "third"
      other -> other
    end
  end
end
