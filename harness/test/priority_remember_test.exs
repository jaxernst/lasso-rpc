defmodule Lasso.Harness.PriorityRememberTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}
  @moduletag :harness

  @state "eth_getBalance"
  @state_params ["0x" <> String.duplicate("11", 20), "latest"]
  @basic "eth_gasPrice"

  @tag timeout: 120_000
  test "three timeouts in a row move the first provider behind the next for about 30 s" do
    with_fleets(fn [first, second] = fleets, tenant ->
      Fleet.script(first, @state, [], hung())

      for _ <- 1..3 do
        {response, sends} = call(tenant, fleets)
        assert sends == [first.name, second.name]
        assert response.body["result"] == "0x10"
      end

      moved_at = await_moved(tenant, fleets, second)
      Fleet.script(first, @state, [])

      back_at =
        Settle.await(
          "the first provider takes its place again",
          fn ->
            case call(tenant, fleets) do
              {_response, [name]} when name == first.name ->
                {:ok, now()}

              other ->
                Process.sleep(250)
                other
            end
          end,
          45_000
        )

      IO.puts("priority remember: moved for #{back_at - moved_at} ms")
      assert (back_at - moved_at) in 25_000..32_000
    end)
  end

  test "three caller errors in a row leave the first provider in place" do
    with_fleets(fn [first, _second] = fleets, tenant ->
      Fleet.script(first, @state, [], {:error, -32_602, "invalid params"})

      for _ <- 1..3 do
        {response, sends} = call(tenant, fleets)
        assert sends == [first.name]
        assert response.body["error"]["code"] == -32_602
      end

      Fleet.script(first, @state, [])
      Process.sleep(1_000)

      for _ <- 1..3 do
        {response, sends} = call(tenant, fleets)
        assert sends == [first.name]
        assert response.body["result"] == "0x10"
      end
    end)
  end

  @tag timeout: 60_000
  test "a provider moved for one kind of read keeps its place for the others" do
    with_fleets(fn [first, second] = fleets, tenant ->
      Fleet.script(first, @state, [], hung())
      for _ <- 1..3, do: call(tenant, fleets)
      await_moved(tenant, fleets, second)

      {response, sends} = call(tenant, fleets, @basic, [])
      assert sends == [first.name]
      assert response.body["result"] == "0x10"

      assert {_response, [name]} = call(tenant, fleets)
      assert name == second.name
    end)
  end

  @tag timeout: 60_000
  test "when every provider is failing the configured order holds" do
    with_fleets(fn [first, second] = fleets, tenant ->
      Fleet.script(first, @state, [], hung())
      Fleet.script(second, @state, [], hung())

      for _ <- 1..3 do
        {_response, sends} = call(tenant, fleets)
        assert Enum.uniq(sends) == [first.name, second.name]
      end

      Fleet.script(first, @state, [])
      Fleet.script(second, @state, [])

      {response, sends} = call(tenant, fleets)
      assert sends == [first.name]
      assert response.body["result"] == "0x10"
    end)
  end

  if System.get_env("LASSO_PRIORITY_BLIP") == "1" do
    @tag :blip
    @tag timeout: 900_000
    test "a three-read blip costs the first provider about 30 s of ten minutes" do
      with_fleets(fn [first, _second] = fleets, tenant ->
        Fleet.script(first, @state, [hung(), hung(), hung()])
        started = now()

        reads =
          for k <- 0..1_199 do
            Process.sleep(max(started + k * 500 - now(), 0))
            {_response, sends} = call(tenant, fleets)
            {now() - started, first.name in sends}
          end

        missed = for {at, false} <- reads, do: at
        share = Enum.count(reads, &elem(&1, 1)) / length(reads)
        lost_ms = if missed == [], do: 0, else: List.last(missed) - hd(missed) + 500

        IO.puts(
          "priority blip: reads #{length(reads)}, first provider share " <>
            "#{Float.round(share, 4)}, reads without it #{length(missed)}, from " <>
            "#{inspect(List.first(missed))} ms to #{inspect(List.last(missed))} ms, " <>
            "lost #{lost_ms} ms of #{now() - started} ms"
        )

        assert lost_ms <= 35_000
      end)
    end
  end

  defp hung, do: {:respond, fn _ -> {:hold, make_ref()} end}

  defp await_moved(tenant, fleets, second) do
    Settle.await("the failing first provider is moved behind the next", fn ->
      case call(tenant, fleets) do
        {_response, [name]} when name == second.name -> {:ok, now()}
        other -> other
      end
    end)
  end

  defp call(tenant, fleets, method \\ @state, params \\ @state_params) do
    {response, sends} =
      Settle.closed(
        fn -> Rpc.call(Tenant.credentials(tenant), method, params) end,
        fleets,
        %{method: method, params: params}
      )

    {response, Enum.map(sends, & &1.fleet)}
  end

  defp with_fleets(fun) do
    unique = Lasso.Test.Harness.Unique.integer()
    fleets = Enum.map(["a-first", "b-second"], &Fleet.start!(self(), "#{&1}-#{unique}"))

    try do
      tenant = Tenant.open!(fleets)

      try do
        fun.(fleets, tenant)
      after
        for fleet <- fleets,
            %{action: {:hold, token}} <- Fleet.drain(fleet),
            do: Fleet.release(fleet, token, {:answer, "0x0"})

        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
