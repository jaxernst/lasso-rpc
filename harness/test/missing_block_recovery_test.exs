defmodule Lasso.Harness.MissingBlockRecoveryTest do
  use ExUnit.Case, async: false
  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}
  @moduletag :harness
  @moduletag feature: ["core-failover-9"]

  @behind 9_950
  @start 10_000
  @rounds 10
  @census [:lasso, :rpc, :claim_audit, :census]

  # On a 20 ms chain the band is 20 blocks, so the round keeps the laggard 50 blocks behind
  # out of head reads. Age credit lifts its observation past the blocks the client reads,
  # so it keeps its strategy position for them and answers null for blocks it lacks.
  test "a block the client was just told about is recovered from the route that told it" do
    world([:laggard, :peer, :peer], fn tenant, [laggard, peer, _other] = fleets, head ->
      deferred!(tenant, fleets, laggard)
      # The laggard's head was observed no later than this, so its credit grows from here at
      # one block every 20 ms at least.
      observed_by = System.monotonic_time(:millisecond)

      for round <- 1..@rounds do
        credited!(tenant, fleets, laggard, @start + 2 * round, observed_by)
        # A client polls the head faster than once per 250 ms, then reads the block it saw.
        height = advance(tenant, head, 2)
        params = [hex(height), false]

        {response, sent} =
          Settle.closed(fn -> block_read(tenant, params) end, fleets, %{
            method: "eth_getBlockByNumber",
            params: params
          })

        assert {round, get_in(response.body, ["result", "number"])} == {round, hex(height)}
        assert {round, Enum.map(sent, & &1.fleet)} == {round, [laggard.name, peer.name]}
      end
    end)
  end

  test "an error from the only route that reported the block leaves the laggard's null" do
    world([:peer, :laggard], fn tenant, [peer, laggard] = fleets, head ->
      deferred!(tenant, fleets, laggard)
      decisions = Settle.listen([:lasso, :rpc, :null_recovery, :decision])
      height = advance(tenant, head, 2)
      params = [hex(height), false]

      Fleet.script(
        peer,
        "eth_getBlockByNumber",
        [{:status, 503, [], "unavailable"}],
        blocks(head)
      )

      {response, sent} =
        Settle.closed(fn -> block_read(tenant, params) end, fleets, %{
          method: "eth_getBlockByNumber",
          params: params
        })

      # The error failover leaves the extra send unspent, but the one route that reported
      # the block was already tried and is not sent the read again, so the null stands.
      assert %{"result" => nil} = response.body
      assert Enum.map(sent, & &1.fleet) == [peer.name, laggard.name]

      Settle.event(
        decisions,
        &(&1.profile == tenant.profile and &1.result == :alternate_unavailable)
      )
    end)
  end

  test "a missing-block decline serves the held null after its writer crosses the deadline" do
    with_declined_null(fn tenant ->
      with_decline_writer(tenant, :slow, fn ->
        reply = Rpc.call(tenant, "eth_getBlockByNumber", ["0x2710", false])
        assert_received :decline_writer_entered
        assert %{"result" => nil} = reply.body
      end)
    end)
  end

  test "a caller that closes during the decline writer releases the held null once" do
    with_declined_null(fn tenant ->
      with_decline_writer(tenant, :pause, fn ->
        terminals = Settle.listen([:lasso, :rpc, :request, :terminal])

        wire =
          tenant.rpc_url
          |> String.replace("http://", "ws://")
          |> String.replace("/rpc/", "/ws/rpc/")
          |> Rpc.wire!()

        Rpc.send!(wire, "eth_getBlockByNumber", ["0x2710", false])
        assert_receive {:decline_writer_paused, request}, 2_000

        session = :trace.session_create(:decline_release, self(), [])

        try do
          Code.ensure_loaded!(UpstreamAdmission)
          1 = :trace.function(session, {UpstreamAdmission, :release, 2}, true, [])
          1 = :trace.process(session, request, true, [:call])

          Rpc.close!(wire)
          Process.sleep(100)
          send(request, :resume_decline)

          {_, _, terminal} = Settle.event(terminals, &(&1.profile == tenant.profile))
          assert terminal.diagnostic == :caller_abandoned

          ref = :erlang.trace_delivered(request)
          assert_receive {:trace_delivered, ^request, ^ref}, 1_000

          assert_received {:trace, ^request, :call,
                           {UpstreamAdmission, :release,
                            [%UpstreamAdmission.Lease{}, :caller_abandoned]}}

          refute_received {:trace, ^request, :call, {UpstreamAdmission, :release, _}}
        after
          :trace.session_destroy(session)
          Settle.unlisten(terminals)
        end
      end)
    end)
  end

  defp with_declined_null(fun) do
    method = "eth_getBlockByNumber"

    put_env(
      :method_timeouts,
      Map.put(Application.fetch_env!(:lasso, :method_timeouts), method, 600)
    )

    fleet = Fleet.start!(self(), "missing-block-declined")

    try do
      tenant = Tenant.open!([fleet], chain: %{"head_policy" => "off"})

      try do
        Fleet.script(fleet, method, [], {:answer, nil})
        fun.(tenant)
      after
        Tenant.close!(tenant)
      end
    after
      Fleet.stop(fleet)
    end
  end

  defp with_decline_writer(tenant, mode, fun) do
    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:lasso, :rpc, :null_recovery, :decision],
        &__MODULE__.decline_writer/4,
        {self(), tenant.profile, mode}
      )

    try do
      fun.()
    after
      :telemetry.detach(handler)
    end
  end

  @doc false
  def decline_writer(
        _,
        _,
        %{profile: profile, result: :no_fresh_evidence},
        {observer, profile, :slow}
      ) do
    send(observer, :decline_writer_entered)
    Process.sleep(750)
  end

  def decline_writer(
        _,
        _,
        %{profile: profile, result: :no_fresh_evidence},
        {observer, profile, :pause}
      ) do
    send(observer, {:decline_writer_paused, self()})

    receive do
      :resume_decline -> :ok
    after
      2_000 -> :ok
    end
  end

  def decline_writer(_, _, _, _), do: :ok

  # An alternate's answer that arrives in time is judged as any other, however long the writes
  # after it take: a block replaces the held null, and a null leaves it.
  test "an alternate's block is judged though the writes after it cross the deadline" do
    assert_alternate_judged(:block, :replaced)
  end

  test "an alternate's null is judged though the writes after it cross the deadline" do
    assert_alternate_judged(:null, :alternate_null)
  end

  defp assert_alternate_judged(alternate, decision) do
    world([:laggard, :peer, :peer], fn tenant, [laggard, peer, _other] = fleets, head ->
      deferred!(tenant, fleets, laggard)
      observed_by = System.monotonic_time(:millisecond)
      credited!(tenant, fleets, laggard, @start + 2, observed_by)
      height = advance(tenant, head, 2)
      params = [hex(height), false]

      alternate(peer, head, alternate)

      decisions = Settle.listen([:lasso, :rpc, :null_recovery, :decision])
      slowed = slow_second_census(tenant)

      {response, sent} =
        Settle.closed(fn -> block_read(tenant, params) end, fleets, %{
          method: "eth_getBlockByNumber",
          params: params
        })

      assert_receive {:census_slowed, ^slowed}, 200
      assert Enum.map(sent, & &1.fleet) == [laggard.name, peer.name]

      assert number(response.body) == if(alternate == :block, do: hex(height))

      Settle.event(decisions, &(&1.profile == tenant.profile and &1.result == decision))
    end)
  end

  defp number(%{"result" => nil}), do: nil
  defp number(%{"result" => %{"number" => number}}), do: number

  defp slow_second_census(tenant) do
    put_env(:claim_audit_mode, :on)
    timeouts = Application.get_env(:lasso, :method_timeouts, %{})
    put_env(:method_timeouts, Map.put(timeouts, "eth_getBlockByNumber", 600))
    handler = make_ref()
    config = {self(), handler, tenant.profile, :counters.new(1, [])}
    :ok = :telemetry.attach(handler, @census, &__MODULE__.census/4, config)
    on_exit(fn -> :telemetry.detach(handler) end)
    handler
  end

  @doc false
  def census(
        _event,
        _measurements,
        %{profile: profile, method: "eth_getBlockByNumber"},
        {observer, handler, profile, seen}
      ) do
    :counters.add(seen, 1, 1)

    if :counters.get(seen, 1) == 2 do
      send(observer, {:census_slowed, handler})
      Process.sleep(750)
    end
  end

  def census(_event, _measurements, _metadata, _config), do: :ok

  defp put_env(key, value) do
    previous = Application.fetch_env(:lasso, key)
    Application.put_env(:lasso, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:lasso, key, old)
        :error -> Application.delete_env(:lasso, key)
      end
    end)
  end

  defp world(roles, action) do
    head = :atomics.new(1, signed: false)
    :atomics.put(head, 1, @start)

    fleets =
      for {role, i} <- Enum.with_index(roles) do
        fleet = Fleet.start!(self(), "missing-block-#{role}-#{i}")
        script(fleet, role, head)
        fleet
      end

    try do
      tenant =
        Tenant.open!(fleets,
          chain: %{
            "block_time_ms" => 20,
            "monitoring" => %{
              "probe_interval_ms" => 600_000,
              "http_heads_interval_ms" => 600_000
            }
          },
          providers: Map.new(fleets, &{&1.name, %{"background_observations" => true}})
        )

      try do
        Settle.identified(fleets)
        action.(tenant, fleets, head)
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp script(fleet, :laggard, _head) do
    Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(@behind)})
    Fleet.script(fleet, "eth_getBlockByNumber", [], {:respond, &block(&1, @behind)})
  end

  defp script(fleet, :peer, head) do
    Fleet.script(
      fleet,
      "eth_blockNumber",
      [],
      {:respond, fn _ -> {:answer, hex(current(head))} end}
    )

    Fleet.script(fleet, "eth_getBlockByNumber", [], blocks(head))
  end

  defp alternate(_peer, _head, :block), do: :ok

  defp alternate(peer, head, :null),
    do: Fleet.script(peer, "eth_getBlockByNumber", [{:answer, nil}], blocks(head))

  defp blocks(head), do: {:respond, &block(&1, current(head))}

  # An upstream at `have` answers a numeric block above it with null.
  defp block(%{"params" => [selector | _]}, have) do
    wanted =
      if selector == "latest",
        do: have,
        else: String.to_integer(String.trim_leading(selector, "0x"), 16)

    {:answer,
     if(wanted <= have,
       do: %{
         "number" => hex(wanted),
         "hash" => "0x" <> String.pad_leading(Integer.to_string(wanted, 16), 64, "0"),
         "timestamp" => Fleet.block_timestamp(),
         "transactions" => []
       }
     )}
  end

  # The head comparison carries the round's answers forward one block per 20 ms to the head read
  # that checks them, so the reference that read leaves depends on when it lands: 30 to 70
  # blocks after the round, the laggard 50 behind agrees with the peer it reads. Under the trace
  # differential the read waits 700 ms after the round's verdict, 35 blocks or more, so it lands
  # inside that span in every run.
  defp deferred!(tenant, fleets, laggard) do
    verdict_at =
      Settle.rounds("the round judges every route", tenant, fn ->
        {:ok, System.monotonic_time(:millisecond)}
      end)

    Settle.at("the round keeps head reads off the laggard", verdict_at + 700, fn ->
      case sends(tenant, fleets, "eth_blockNumber", []) do
        [name] = sent when name != laggard.name -> {:ok, sent}
        other -> other
      end
    end)
  end

  # The peers support block @start at any age, so the laggard goes first for it only once
  # no round has polled for the 50 blocks of credit it needs. The second peer, polled in
  # those rounds alone, is then credited past `height` too, so the laggard going first for
  # `height` shows its own credit reaches it. No head read lands between the two reads. Under
  # the trace differential the reads come once, 600 ms after the laggard's credit reaches
  # `height` even if its head was observed at `observed_by`. The laggard's credited head is
  # then 30 blocks or more past the client's, outside the 20-block band however long the
  # requests take, so whether the head comparison counts it in agreement never varies.
  defp credited!(tenant, fleets, laggard, height, observed_by) do
    credited_at = observed_by + (height - @behind) * 20 + 600

    Settle.at("the laggard's credit reaches block #{height}", credited_at, fn ->
      head_reads = head_reads(fleets)
      supported = sends(tenant, fleets, "eth_getBlockByNumber", [hex(@start), false])
      target = sends(tenant, fleets, "eth_getBlockByNumber", [hex(height), false])

      case {supported, target, head_reads(fleets) - head_reads} do
        {[first | _], [first | _], 0} = routes when first == laggard.name -> {:ok, routes}
        other -> other
      end
    end)
  end

  defp head_reads(fleets),
    do:
      fleets
      |> Enum.flat_map(&Fleet.drain/1)
      |> Enum.count(&(&1.request["method"] == "eth_blockNumber"))

  defp sends(tenant, fleets, method, params) do
    {response, reports} =
      Settle.closed(
        fn -> Rpc.call(Tenant.credentials(tenant), method, params) end,
        fleets,
        %{method: method, params: params}
      )

    assert response.status == 200
    Enum.map(reports, & &1.fleet)
  end

  # Advances the upstream head one block at a time and reads each new head through Lasso.
  defp advance(tenant, head, blocks) do
    for _ <- 1..blocks, reduce: nil do
      _ ->
        height = :atomics.add_get(head, 1, 1)

        assert %{body: %{"result" => result}} =
                 Rpc.call(Tenant.credentials(tenant), "eth_blockNumber")

        assert result == hex(height)
        height
    end
  end

  defp block_read(tenant, params) do
    response = Rpc.call(Tenant.credentials(tenant), "eth_getBlockByNumber", params)
    assert response.status == 200
    response
  end

  defp current(head), do: :atomics.get(head, 1)

  defp hex(n), do: "0x" <> String.downcase(Integer.to_string(n, 16))
end
