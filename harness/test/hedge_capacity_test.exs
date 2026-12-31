defmodule Lasso.Harness.HedgeCapacityTest do
  use ExUnit.Case, async: false
  import Lasso.Test.Harness.Hedged
  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle}

  @moduletag :harness
  @moduletag feature: ["core-failover-14"]
  @moduletag timeout: 180_000
  @balance "eth_getBalance"
  @reads 3_000
  @width 50

  test "thousands of hedged reads leave no capacity, response or process behind" do
    world(2, [after: 20, record_calls?: false], fn world ->
      [first, second] = world.fleets

      # The first provider hangs, or answers before, around or after the hedge does.
      Fleet.script(
        first,
        @balance,
        [],
        respond(fn -> Enum.random([:hang | Enum.to_list(0..60)]) end)
      )

      Fleet.script(second, @balance, [], respond(fn -> Enum.random(0..20) end))

      # Idle connections stay open, so count from a pool already at its width.
      many(world, 500)
      rest = settled()
      processes = length(Process.list())

      assert many(world, @reads) == %{{:ok, "0x20"} => @reads}
      assert_settled(rest)

      # A process per read, or per hundred, would show; reconnecting pools do not.
      Settle.await("processes return", fn ->
        case length(Process.list()) - processes do
          extra when extra < 30 -> {:ok, extra}
          extra -> {:extra, extra}
        end
      end)
    end)
  end

  test "a first provider and a hedge that answer together give one answer and leave nothing" do
    world(2, [after: 20], fn world ->
      for fleet <- world.fleets, do: Fleet.script(fleet, @balance, [], respond(fn -> :hang end))
      rest = settled()

      for round <- 1..10 do
        reads = Task.async(fn -> many(world, @width) end)
        # Every read is out at both providers before either answers one.
        for fleet <- world.fleets, do: await_calls(fleet, round * @width)
        world.fleets |> Enum.map(&Task.async(fn -> answer_held(&1) end)) |> Task.await_many()
        assert Task.await(reads, 20_000) == %{{:ok, "0x20"} => @width}
      end

      assert_settled(rest)
    end)
  end

  test "a client that leaves with both attempts out frees them and starts no third" do
    {today, hedged} =
      both(3, fn world ->
        [first, second, third] = world.fleets
        behave(world, first, @balance, :hang)
        behave(world, second, @balance, :hang)
        rest = settled()

        clients = for _ <- 1..20, do: send_request(world)
        await_calls(first, 20)
        Process.sleep(600)
        both_out = calls(second)
        Enum.each(clients, &:gen_tcp.close/1)
        assert_settled(rest)
        Process.sleep(500)
        {both_out, calls(third)}
      end)

    assert today == {0, 0}
    assert hedged == {20, 0}
  end

  defp respond(delay) do
    {:respond,
     fn _request ->
       case delay.() do
         :hang -> {:hold, make_ref()}
         ms -> {:after, ms, {:answer, "0x20"}}
       end
     end}
  end

  # A request answered in an earlier round is no longer held, and is left alone.
  defp answer_held(fleet) do
    for %{action: {:hold, token}} <- Fleet.drain(fleet),
        do: Fleet.release(fleet, token, {:answer, "0x20"})
  end

  defp many(world, count) do
    {method, params} = balance()

    1..count
    |> Task.async_stream(
      fn _ ->
        case Rpc.call(world.tenant, method, params).body do
          %{"result" => result} -> {:ok, result}
          %{"error" => error} -> {:error, error}
        end
      end,
      max_concurrency: @width,
      timeout: 20_000
    )
    |> Enum.frequencies_by(fn {:ok, reply} -> reply end)
  end

  defp settled do
    Settle.await("no capacity in use before the test", fn ->
      case held() do
        %{node_inflight: 0} = held -> {:ok, held}
        held -> held
      end
    end)
  end

  defp assert_settled(before) do
    Settle.await("capacity returns", fn ->
      held = held()
      if Enum.all?(held, fn {key, n} -> n <= before[key] end), do: {:ok, held}, else: held
    end)
  end

  defp held, do: Map.take(UpstreamAdmission.stats(), [:node_inflight, :leases, :response_bytes])

  defp send_request(world) do
    {method, params} = balance()
    uri = URI.parse(world.tenant.rpc_url)
    body = Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params})
    {:ok, socket} = :gen_tcp.connect(String.to_charlist(uri.host), uri.port, active: false)

    :ok =
      :gen_tcp.send(socket, [
        ["POST ", uri.path, " HTTP/1.1\r\nHost: ", uri.host, "\r\n"],
        ["Content-Type: application/json\r\nContent-Length: "],
        [Integer.to_string(byte_size(body)), "\r\n\r\n", body]
      ])

    socket
  end

  defp calls(fleet), do: Enum.count(Fleet.drain(fleet), &(&1.request["method"] == @balance))

  defp await_calls(fleet, count) do
    Settle.await("#{count} reads reach #{fleet.name}", fn ->
      case calls(fleet) do
        ^count -> {:ok, count}
        other -> other
      end
    end)
  end
end
