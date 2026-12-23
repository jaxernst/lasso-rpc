defmodule Lasso.Harness.MissingBlockRecoveryTest do
  use ExUnit.Case, async: false
  alias Lasso.BlockSync.{ClientObservation, Registry, Worker}
  alias Lasso.Core.Request.ByteBudget
  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.Core.{ProjectionDispatcher, ProjectionLane}
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Providers.Catalog
  alias Lasso.RPC.{AttemptProjection, PreparedRequest, Response.Success}
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}
  @moduletag :harness
  @moduletag feature: ["core-failover-9"]

  @behind 9_950
  @start 10_000
  @witness 1_000
  @told [:witness, :trailing, :peer, :peer]
  @rounds 10
  @alternate_ms 150

  # The trailing route reported the head the peers start from and makes no block after it, so
  # it answers null for every block they advance to. It is first among the routes a block read
  # can use: the witness ahead of it in priority stays far short of every block read here.
  # Head reads avoid the witness once the opening round has measured it, and the client is
  # told each new head by a read pinned to the first peer.
  test "a block the client was just told about is recovered from the route that told it" do
    world(@told, fn tenant, [witness, first, peer, _other] = fleets, head ->
      deferred!(tenant, fleets, witness)
      # The first route's head was observed no later than this, so its credit grows from here
      # at one block every 20 ms at least.
      observed_by = System.monotonic_time(:millisecond)

      for round <- 1..@rounds do
        credited!(tenant, fleets, first, @start, @start + 2 * round, observed_by)

        with_projection_held(fn ->
          height = advance(tenant, peer, head, 2)
          assert_recovered(tenant, fleets, first, peer, height, round)
        end)
      end
    end)
  end

  test "a held poll at the same millisecond cannot erase the height served to a client" do
    world(@told, fn tenant, [witness, first, peer, _other] = fleets, head ->
      deferred!(tenant, fleets, witness)
      credited!(tenant, fleets, first, @start, @start + 2, System.monotonic_time(:millisecond))
      instance = Catalog.lookup_instance_id(tenant.profile, 31_337, peer.name)

      with_projection_held(fn ->
        height =
          with_poll_held(instance, fn poll ->
            assert poll.height == @start
            height = advance(tenant, peer, head, 2)
            assert {:ok, client} = Registry.get_observation(31_337, instance, :http)
            assert client.height == height
            {height, client.observed_at_ms}
          end)

        assert_recovered(tenant, fleets, first, peer, height, 1)
      end)
    end)
  end

  test "an invalid latest header cannot publish its height before validation" do
    world([:peer], fn tenant, [peer], _head ->
      instance = Catalog.lookup_instance_id(tenant.profile, 31_337, peer.name)
      header = %{"number" => hex(@start + 10), "hash" => "invalid", "timestamp" => "invalid"}
      Fleet.script(peer, "eth_getBlockByNumber", [], {:answer, header})

      with_projection_held(fn ->
        {_reply, sends} =
          Settle.closed(
            fn -> Rpc.call(tenant, "eth_getBlockByNumber", ["latest", false]) end,
            [peer],
            %{method: "eth_getBlockByNumber", params: ["latest", false]}
          )

        assert Enum.map(sends, & &1.fleet) == [peer.name]

        refute match?(
                 {:ok, %{height: height}} when height == @start + 10,
                 Registry.get_observation(31_337, instance, :http)
               )
      end)
    end)
  end

  test "a retired profile cannot publish a client head for an instance it no longer references" do
    world([:peer], fn tenant, [peer], _head ->
      instance = Catalog.lookup_instance_id(tenant.profile, 31_337, peer.name)

      identity = %{
        profile: tenant.profile <> "-retired",
        chain_id: 31_337,
        upstream_instance_id: instance,
        transport: :http
      }

      {:ok, request} =
        PreparedRequest.new(
          %{"method" => "eth_blockNumber", "params" => [], "id" => 1},
          "lasso-gate-test"
        )

      height = @start + 10

      answer =
        {:ok, %Success{id: 1, jsonrpc: "2.0", raw_bytes: Jason.encode!(%{result: hex(height)})},
         1}

      with_projection_held(fn ->
        assert ClientObservation.wrap(fn -> answer end, request, identity, :client).() == answer

        refute match?(
                 {:ok, %{height: ^height}},
                 Registry.get_observation(31_337, instance, :http)
               )
      end)
    end)
  end

  defp with_projection_held(run) do
    {:ok, lane} =
      ProjectionDispatcher.lane(Lasso.ExecutionProjectionDispatcher, :head_observations)

    workers = for {_shard, {pid, _generation}} <- ProjectionLane.workers(lane), do: pid
    Enum.each(workers, &:erlang.suspend_process/1)

    try do
      run.()
    after
      Enum.each(workers, &:erlang.resume_process/1)
    end
  end

  defp with_poll_held(instance, run) do
    observer = self()
    :ok = :meck.new(Registry, [:passthrough, :no_link])

    try do
      :ok =
        :meck.expect(Registry, :put_observation, fn
          %{instance_id: ^instance, transport: :http} = poll ->
            send(observer, {:head_poll_held, self(), poll})

            receive do
              {:release_head_poll, received_at} ->
                result = :meck.passthrough([%{poll | observed_at_ms: received_at}])
                send(observer, {:head_poll_published, self()})
                result
            after
              5_000 -> :meck.passthrough([poll])
            end

          observation ->
            :meck.passthrough([observation])
        end)

      ref = make_ref()

      send(
        Worker.via(31_337, instance) |> GenServer.whereis(),
        {:block_sync_round, observer, ref, 1_200_000}
      )

      assert_receive {:head_poll_held, worker, poll}, 2_000

      try do
        {height, received_at} = run.(poll)
        # Give the held poll the same receipt-time reading as the client answer.
        send(worker, {:release_head_poll, received_at})
        assert_receive {:head_poll_published, ^worker}, 2_000
        height
      after
        send(worker, {:release_head_poll, poll.observed_at_ms})
        Worker.get_status(31_337, instance)
      end
    after
      :meck.unload(Registry)
    end
  end

  defp assert_recovered(tenant, fleets, first, peer, height, round) do
    params = [hex(height), false]

    signals =
      Enum.map(
        [
          [:lasso, :rpc, :null_recovery, :decision],
          [:lasso, :rpc, :missing_block, :original],
          [:lasso, :rpc, :missing_block, :missing],
          [:lasso, :rpc, :missing_block, :final]
        ],
        &Settle.listen/1
      )

    {response, sent} =
      Settle.closed(fn -> block_read(tenant, params) end, fleets, %{
        method: "eth_getBlockByNumber",
        params: params
      })

    actual = {get_in(response.body, ["result", "number"]), Enum.map(sent, & &1.fleet)}
    expected = {hex(height), [first.name, peer.name]}

    for signal <- signals, do: Settle.unlisten(signal)
    events = Enum.flat_map(signals, &drain_events(&1.id, tenant.profile))

    assert {round, actual} == {round, expected},
           "round #{round}: expected #{inspect(expected)}, got #{inspect(actual)}; " <>
             "recovery events: #{inspect(events)}"
  end

  defp drain_events(ref, profile) do
    receive do
      {:surface, ^ref, event, measurements, %{profile: ^profile} = metadata} ->
        [{event, measurements, metadata} | drain_events(ref, profile)]
    after
      0 -> []
    end
  end

  @tag feature: ["core-failover-9"]
  test "a batch item serves the alternate's in-time block after its deadline" do
    assert_alternate_judged(:block, :replaced, :batch)
  end

  @tag feature: ["core-failover-9"]
  test "a batch item serves the held null after its alternate answers in time and writes run late" do
    assert_alternate_judged(:null, :alternate_null, :batch)
  end

  test "an error from the only route that reported the block leaves the laggard's null" do
    world([:peer, :laggard], fn tenant, [peer, laggard] = fleets, head ->
      deferred!(tenant, fleets, laggard)
      decisions = Settle.listen([:lasso, :rpc, :null_recovery, :decision])
      height = advance(tenant, peer, head, 2)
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

      # The only route that reported the block has already been tried, so the null stands.
      assert %{"result" => nil} = response.body
      assert Enum.map(sent, & &1.fleet) == [peer.name, laggard.name]

      Settle.event(
        decisions,
        &(&1.profile == tenant.profile and &1.result == :alternate_unavailable)
      )
    end)
  end

  # The first trailing route and the peer have spent their budgets when the block read starts,
  # so the read passes the first over, takes the second's null and asks the peer, which told
  # the client the block, to recover it. The peer's budget refuses too, and the held null ends
  # the read without booking a send from either budget.
  test "a read holding a null books no send from a budget that refused its recovery" do
    budget = %{"request_budget" => %{"requests_per_second" => 10, "burst" => 20}}

    world(
      [:witness, :trailing, :trailing, :peer],
      fn tenant, [witness, spent, null, peer] = fleets, head ->
        deferred!(tenant, fleets, witness)
        observed_by = System.monotonic_time(:millisecond)
        credited!(tenant, fleets, spent, @start, @start + 2, observed_by)
        height = advance(tenant, peer, head, 2)
        params = [hex(height), false]
        buckets = for fleet <- [spent, peer], do: spent_budget!(tenant, fleet)
        admitted = Enum.map(buckets, &UpstreamAdmission.budget_stats(&1).admitted)

        {response, sent} =
          Settle.closed(fn -> block_read(tenant, params, :batch) end, fleets, %{
            method: "eth_getBlockByNumber",
            params: params
          })

        assert %{"result" => nil} = response.body
        assert Enum.map(sent, & &1.fleet) == [null.name]
        assert Enum.map(buckets, &UpstreamAdmission.budget_stats(&1).admitted) == admitted
      end,
      [nil, budget, nil, budget]
    )
  end

  test "a missing-block decline serves the held null after its writer crosses the deadline" do
    with_declined_null(fn tenant, _fleet ->
      with_decline_writer(tenant, :slow, fn ->
        reply = Rpc.call(tenant, "eth_getBlockByNumber", ["0x2710", false])
        assert_received :decline_writer_entered
        assert %{"result" => nil} = reply.body
      end)
    end)
  end

  test "a closing socket records abandonment and releases the held null once" do
    terminals = Settle.listen([:lasso, :rpc, :request, :terminal])
    stops = Settle.listen([:lasso, :rpc, :request, :stop])

    with_disconnected_decline(:cooperative, fn {request, monitor}, releases, instance, tenant ->
      matches = &(&1.profile == tenant.profile and &1.method == "eth_getBlockByNumber")

      assert {_, %{count: 1}, %{diagnostic: :caller_abandoned}} = Settle.event(terminals, matches)
      assert {_, _, %{result: :error}} = Settle.event(stops, matches)
      assert_receive {:DOWN, ^monitor, :process, ^request, :normal}, 1_000
      assert_held_null_released_once(releases, instance, [:caller_abandoned, :owner_down])

      terminal_ref = terminals.id
      stop_ref = stops.id
      profile = tenant.profile

      refute_received {:surface, ^terminal_ref, _, _,
                       %{profile: ^profile, method: "eth_getBlockByNumber"}}

      refute_received {:surface, ^stop_ref, _, _,
                       %{profile: ^profile, method: "eth_getBlockByNumber"}}
    end)
  end

  test "a closing socket reclaims the held null once when the decline writer stays stuck" do
    with_disconnected_decline(:stuck, fn {request, monitor}, releases, instance, _tenant ->
      refute_receive {:DOWN, ^monitor, :process, ^request, _reason}, 1_300
      assert_receive {:DOWN, ^monitor, :process, ^request, :killed}, 6_000
      assert_held_null_released_once(releases, instance, [:owner_down])
    end)
  end

  defp with_disconnected_decline(mode, check) do
    with_declined_null(fn tenant, fleet ->
      with_decline_writer(tenant, mode, fn ->
        releases = Settle.listen([:lasso, :upstream_admission, :released])
        instance = Catalog.lookup_instance_id(tenant.profile, 31_337, fleet.name)
        %{reservations: reservations, used_bytes: used_bytes} = ByteBudget.stats()

        wire =
          tenant.rpc_url
          |> String.replace("http://", "ws://")
          |> String.replace("/rpc/", "/ws/rpc/")
          |> Rpc.wire!()

        Rpc.send!(wire, "eth_getBlockByNumber", ["0x2710", false])
        assert_receive {:decline_writer_paused, request}, 2_000
        monitor = Process.monitor(request)
        assert %{reservations: active, used_bytes: active_bytes} = ByteBudget.stats()
        assert active == reservations + 1
        assert active_bytes > used_bytes

        Rpc.close!(wire)

        Settle.await("socket releases its item reservation", fn ->
          case ByteBudget.stats() do
            %{reservations: ^reservations, used_bytes: ^used_bytes} -> {:ok, :released}
            other -> other
          end
        end)

        check.({request, monitor}, releases, instance, tenant)
      end)
    end)
  end

  defp assert_held_null_released_once(releases, instance, reasons) do
    assert {_, %{count: 1, bytes: bytes}, %{reason: reason, retained?: true}} =
             Settle.event(
               releases,
               &(&1.upstream_instance_id == instance and &1.tracked_attempt?),
               7_000
             )

    assert reason in reasons
    assert bytes > 0
    ref = releases.id

    refute_receive {:surface, ^ref, _, _,
                    %{upstream_instance_id: ^instance, tracked_attempt?: true}},
                   100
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
        fun.(tenant, fleet)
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
        {observer, profile, mode}
      )
      when mode in [:cooperative, :stuck] do
    monitor = Process.monitor(observer)
    send(observer, {:decline_writer_paused, self()})

    receive do
      {:DOWN, ^monitor, :process, ^observer, _reason} -> :ok
      {:DOWN, _guard, :process, _caller, _reason} when mode == :cooperative -> :ok
    end

    Process.demonitor(monitor, [:flush])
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

  @tag feature: ["core-failover-9"]
  test "recovery ends after its null alternate with a ready route left" do
    assert_recovery_ends(:null, :alternate_null)
  end

  @tag feature: ["core-failover-9"]
  test "recovery ends after its missing_block alternate with a ready route left" do
    assert_recovery_ends(:missing_block, :alternate_failed)
  end

  @tag feature: ["core-failover-9"]
  test "recovery ends after its stale alternate with a ready route left" do
    assert_recovery_ends(:stale, :alternate_unavailable)
  end

  defp assert_recovery_ends(alternate, decision) do
    world(@told, fn tenant, [witness, first, peer, spare] = fleets, head ->
      deferred!(tenant, fleets, witness)
      observed_by = System.monotonic_time(:millisecond)
      credited!(tenant, fleets, first, @start, @start + 2, observed_by)
      height = advance(tenant, peer, head, 2)
      params = [hex(height), false]
      pinned = %{rpc_url: tenant.rpc_url <> "?provider=" <> spare.name}
      block_number = hex(height)
      assert %{"result" => ^block_number} = Rpc.call(pinned, "eth_blockNumber").body

      decisions = Settle.listen([:lasso, :rpc, :null_recovery, :decision])

      with_alternate(tenant, peer, head, alternate, fn expected_sends ->
        {response, sent} =
          Settle.closed(fn -> block_read(tenant, params) end, fleets, %{
            method: "eth_getBlockByNumber",
            params: params
          })

        assert {Enum.map(sent, & &1.fleet), response.body["result"]} ==
                 {[first.name | expected_sends], nil}

        for result <- [:proposed, decision] do
          assert {_, _, %{result: ^result}} =
                   Settle.event(decisions, &(&1.profile == tenant.profile))
        end
      end)
    end)
  end

  # Each ending holds no response after the reply, the alternate's included, on every ingress.
  @tag feature: ["core-failover-10"]
  test "a recovered block over HTTP releases every response it held" do
    assert_alternate_released(:block, :replaced, :single)
  end

  @tag feature: ["core-failover-10"]
  test "a recovered block over a batch item releases every response it held" do
    assert_alternate_released(:block, :replaced, :batch)
  end

  @tag feature: ["core-failover-10"]
  test "a recovered block over a WebSocket releases every response it held" do
    assert_alternate_released(:block, :replaced, :ws)
  end

  @tag feature: ["core-failover-10"]
  test "a null alternate over HTTP releases every response it held" do
    assert_alternate_released(:null, :alternate_null, :single)
  end

  @tag feature: ["core-failover-10"]
  test "a null alternate over a batch item releases every response it held" do
    assert_alternate_released(:null, :alternate_null, :batch)
  end

  @tag feature: ["core-failover-10"]
  test "a null alternate over a WebSocket releases every response it held" do
    assert_alternate_released(:null, :alternate_null, :ws)
  end

  @tag feature: ["core-failover-10"]
  test "an unavailable alternate over HTTP releases every response it held" do
    assert_alternate_released(:stale, :alternate_unavailable, :single)
  end

  @tag feature: ["core-failover-10"]
  test "an unavailable alternate over a batch item releases every response it held" do
    assert_alternate_released(:stale, :alternate_unavailable, :batch)
  end

  @tag feature: ["core-failover-10"]
  test "an unavailable alternate over a WebSocket releases every response it held" do
    assert_alternate_released(:stale, :alternate_unavailable, :ws)
  end

  @tag feature: ["core-failover-10"]
  test "a failed alternate over a WebSocket releases every response it held" do
    assert_alternate_released(:error, :alternate_failed, :ws)
  end

  @tag feature: ["core-failover-10"]
  test "a failed alternate's upstream time counts toward the served null" do
    world(@told, fn tenant, [witness, first, peer, _other] = fleets, head ->
      deferred!(tenant, fleets, witness)
      credited!(tenant, fleets, first, @start, @start + 2, System.monotonic_time(:millisecond))
      params = [hex(advance(tenant, peer, head, 2)), false]
      Fleet.script(peer, "eth_getBlockByNumber", [], {:error, -32_000, "internal error"})
      Fleet.pace(peer, @alternate_ms)
      meta = %{rpc_url: Tenant.credentials(tenant).rpc_url <> "?include_meta=body"}

      {response, sent} =
        Settle.closed(fn -> Rpc.call(meta, "eth_getBlockByNumber", params) end, fleets, %{
          method: "eth_getBlockByNumber",
          params: params
        })

      assert %{"result" => nil, "lasso_meta" => %{"upstream_latency_ms" => upstream}} =
               response.body

      assert Enum.map(sent, & &1.fleet) == [first.name, peer.name]
      assert upstream >= @alternate_ms
    end)
  end

  @tag feature: ["core-failover-10"]
  test "a declined recovery over HTTP serves the null and releases it" do
    assert_decline_released(:single)
  end

  @tag feature: ["core-failover-10"]
  test "a declined recovery over a batch item serves the null and releases it" do
    assert_decline_released(:batch)
  end

  @tag feature: ["core-failover-10"]
  test "a declined recovery over a WebSocket serves the null and releases it" do
    assert_decline_released(:ws)
  end

  @tag feature: ["core-failover-10"]
  test "an HTTP caller that leaves during a decline releases the held null once" do
    assert_decline_abandoned(:single)
  end

  @tag feature: ["core-failover-10"]
  test "a batch caller that leaves during a decline releases the held null once" do
    assert_decline_abandoned(:batch)
  end

  defp assert_decline_released(ingress) do
    with_declined_null(fn tenant, _fleet ->
      decisions = Settle.listen([:lasso, :rpc, :null_recovery, :decision])
      assert %{"result" => nil} = released_read(tenant, ["0x2710", false], ingress).body

      Settle.event(
        decisions,
        &(&1.profile == tenant.profile and &1.result == :no_fresh_evidence)
      )
    end)
  end

  defp assert_decline_abandoned(ingress) do
    with_declined_null(fn tenant, fleet ->
      with_decline_writer(tenant, :cooperative, fn ->
        releases = Settle.listen([:lasso, :upstream_admission, :released])
        instance = Catalog.lookup_instance_id(tenant.profile, 31_337, fleet.name)
        socket = tcp_read(tenant, ["0x2710", false], ingress)
        assert_receive {:decline_writer_paused, _request}, 2_000
        :ok = :gen_tcp.close(socket)
        assert_held_null_released_once(releases, instance, [:caller_abandoned, :owner_down])
      end)
    end)
  end

  defp assert_alternate_released(alternate, decision, ingress) do
    world(@told, fn tenant, [witness, first, peer, _other] = fleets, head ->
      deferred!(tenant, fleets, witness)
      credited!(tenant, fleets, first, @start, @start + 2, System.monotonic_time(:millisecond))
      height = advance(tenant, peer, head, 2)
      params = [hex(height), false]
      decisions = Settle.listen([:lasso, :rpc, :null_recovery, :decision])

      with_alternate(tenant, peer, head, alternate, fn expected_sends ->
        {response, sent} =
          Settle.closed(fn -> released_read(tenant, params, ingress) end, fleets, %{
            method: "eth_getBlockByNumber",
            params: params
          })

        assert {Enum.map(sent, & &1.fleet), number(response.body)} ==
                 {[first.name | expected_sends], if(alternate == :block, do: hex(height))}

        Settle.event(decisions, &(&1.profile == tenant.profile and &1.result == decision))
      end)
    end)
  end

  # Reads over `ingress` and waits, with the client still connected, until no upstream response
  # stays charged.
  defp released_read(tenant, params, ingress) do
    baseline = UpstreamAdmission.stats().response_bytes
    {response, close} = open_read(tenant, params, ingress)

    try do
      Settle.await(
        "response bytes return to baseline",
        fn ->
          actual = UpstreamAdmission.stats().response_bytes

          if actual <= baseline,
            do: {:ok, actual},
            else: {:error, %{baseline: baseline, actual: actual}}
        end,
        1_000
      )

      response
    after
      close.()
    end
  end

  defp open_read(tenant, params, :ws) do
    wire =
      tenant.rpc_url
      |> String.replace("http://", "ws://")
      |> String.replace("/rpc/", "/ws/rpc/")
      |> Rpc.wire!()

    ref = wire.reference
    Rpc.send!(wire, "eth_getBlockByNumber", params)
    assert_receive {:rpc_frame, ^ref, {:text, text}}, 5_000
    {%{status: 200, body: Jason.decode!(text)}, fn -> Rpc.close!(wire) end}
  end

  defp open_read(tenant, params, ingress),
    do: {block_read(tenant, params, ingress), fn -> :ok end}

  defp tcp_read(tenant, params, ingress) do
    uri = URI.parse(tenant.rpc_url)
    item = %{jsonrpc: "2.0", id: 1, method: "eth_getBlockByNumber", params: params}
    body = Jason.encode!(if ingress == :batch, do: [item], else: item)
    path = if uri.query, do: uri.path <> "?" <> uri.query, else: uri.path
    {:ok, socket} = :gen_tcp.connect(String.to_charlist(uri.host), uri.port, active: false)

    :ok =
      :gen_tcp.send(socket, [
        ["POST ", path, " HTTP/1.1\r\nHost: ", uri.host, "\r\n"],
        ["Content-Type: application/json\r\nContent-Length: "],
        [Integer.to_string(byte_size(body)), "\r\n\r\n", body]
      ])

    socket
  end

  defp with_alternate(_tenant, peer, _head, :block, run), do: run.([peer.name])

  defp with_alternate(_tenant, peer, head, :null, run) do
    alternate(peer, head, :null)
    run.([peer.name])
  end

  defp with_alternate(_tenant, peer, _head, :error, run) do
    Fleet.script(peer, "eth_getBlockByNumber", [], {:error, -32_000, "internal error"})
    run.([peer.name])
  end

  defp with_alternate(_tenant, peer, _head, :missing_block, run) do
    Fleet.script(peer, "eth_getBlockByNumber", [], {:error, -32_000, "header not found"})
    run.([peer.name])
  end

  defp with_alternate(tenant, peer, _head, :stale, run) do
    instance = Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, peer.name)
    :ok = :meck.new(CircuitBreaker, [:passthrough, :no_link])

    try do
      :ok =
        :meck.expect(CircuitBreaker, :activate_attempt, fn receipt, owner ->
          if match?({^instance, _}, receipt.breaker_id),
            do: {:error, :stale},
            else: :meck.passthrough([receipt, owner])
        end)

      run.([])
    after
      :meck.unload(CircuitBreaker)
    end
  end

  defp assert_alternate_judged(alternate, decision) do
    assert_alternate_judged(alternate, decision, :single)
  end

  defp assert_alternate_judged(alternate, decision, ingress) do
    world(@told, fn tenant, [witness, first, peer, _other] = fleets, head ->
      deferred!(tenant, fleets, witness)
      observed_by = System.monotonic_time(:millisecond)
      credited!(tenant, fleets, first, @start, @start + 2, observed_by)
      height = advance(tenant, peer, head, 2)
      params = [hex(height), false]

      alternate(peer, head, alternate)

      decisions = Settle.listen([:lasso, :rpc, :null_recovery, :decision])
      slowed = slow_alternate_writer(tenant, peer.name)

      {response, sent} =
        Settle.closed(fn -> block_read(tenant, params, ingress) end, fleets, %{
          method: "eth_getBlockByNumber",
          params: params
        })

      assert_receive {:alternate_writer_slowed, ^slowed}, 200
      assert Enum.map(sent, & &1.fleet) == [first.name, peer.name]

      assert %{"result" => _} = response.body
      assert number(response.body) == if(alternate == :block, do: hex(height))

      Settle.event(decisions, &(&1.profile == tenant.profile and &1.result == decision))
    end)
  end

  defp number(%{"result" => nil}), do: nil
  defp number(%{"result" => %{"number" => number}}), do: number

  defp slow_alternate_writer(tenant, provider) do
    observer = self()
    marker = make_ref()

    install_attempt_writer(tenant, provider, fn ->
      send(observer, {:alternate_writer_slowed, marker})
      Process.sleep(750)
    end)

    marker
  end

  defp install_attempt_writer(tenant, provider, write) do
    timeouts = Application.get_env(:lasso, :method_timeouts, %{})
    put_env(:method_timeouts, Map.put(timeouts, "eth_getBlockByNumber", 600))
    profile = tenant.profile
    :ok = :meck.new(AttemptProjection, [:passthrough, :no_link])
    on_exit(fn -> :meck.unload(AttemptProjection) end)

    :ok =
      :meck.expect(AttemptProjection, :process, fn event, dispatcher, instance_id ->
        if event.method == "eth_getBlockByNumber" and event.provider_id == provider and
             event.fact.identity.profile == profile do
          write.()
        end

        :meck.passthrough([event, dispatcher, instance_id])
      end)
  end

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

  defp spent_budget!(tenant, fleet) do
    instance = Catalog.lookup_instance_id(tenant.profile, tenant.chain_id, fleet.name)
    {:ok, %{request_budget_handle: bucket}} = Catalog.get_instance(instance)

    Stream.repeatedly(fn -> UpstreamAdmission.admit_budget(bucket, :http) end)
    |> Enum.find(&(&1 != :ok))

    bucket
  end

  defp world(roles, action, options \\ []) do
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
          providers:
            Map.new(Enum.with_index(fleets), fn {fleet, i} ->
              {fleet.name,
               Map.merge(%{"background_observations" => true}, Enum.at(options, i) || %{})}
            end)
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

  defp script(fleet, :witness, _head) do
    Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(@witness)})
    Fleet.script(fleet, "eth_getBlockByNumber", [], {:respond, &block(&1, @witness)})
  end

  defp script(fleet, :trailing, _head) do
    Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(@start)})
    Fleet.script(fleet, "eth_getBlockByNumber", [], {:respond, &block(&1, @start)})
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

  # Head reads avoid `avoided` once the opening round has measured every route. The head
  # comparison carries the round's answers forward one block per 20 ms to the head read that
  # checks them, so the reference that read leaves depends on when it lands: 30 to 70 blocks
  # after the round, a laggard 50 behind agrees with the peer it reads. Under the trace
  # differential the read waits 700 ms after the round's verdict, 35 blocks or more, so it
  # lands inside that span in every run.
  defp deferred!(tenant, fleets, avoided) do
    verdict_at =
      Settle.rounds("the round judges every route", tenant, fn ->
        {:ok, System.monotonic_time(:millisecond)}
      end)

    Settle.at("the round keeps head reads off #{avoided.name}", verdict_at + 700, fn ->
      case sends(tenant, fleets, "eth_blockNumber", []) do
        [name] = sent when name != avoided.name -> {:ok, sent}
        other -> other
      end
    end)
  end

  # The peers support block @start at any age. A `route` that reported below it goes first for
  # it only once no round has polled for the credit it needs; one at @start supports it too.
  # The second peer, polled in those rounds alone, is then credited past `height`, so `route`
  # going first for `height` shows its own credit reaches it. No head read lands
  # between the two reads. Under the trace differential the reads come once, 600 ms after its
  # credit reaches `height` even if its head was observed at `observed_by`, so a laggard 50
  # blocks behind is then credited 30 blocks or more past the client's head, outside the
  # 20-block band however long the requests take.
  defp credited!(tenant, fleets, route, reported, height, observed_by) do
    credited_at = observed_by + (height - reported) * 20 + 600

    Settle.at("#{route.name}'s credit reaches block #{height}", credited_at, fn ->
      head_reads = head_reads(fleets)
      supported = sends(tenant, fleets, "eth_getBlockByNumber", [hex(@start), false])
      target = sends(tenant, fleets, "eth_getBlockByNumber", [hex(height), false])

      case {supported, target, head_reads(fleets) - head_reads} do
        {[first | _], [first | _], 0} = routes when first == route.name -> {:ok, routes}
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

  # Advances the upstream head one block at a time and has `teller` tell each new head to the
  # client through Lasso.
  defp advance(tenant, teller, head, blocks) do
    told = %{rpc_url: tenant.rpc_url <> "?provider=" <> teller.name}

    for _ <- 1..blocks, reduce: nil do
      _ ->
        height = :atomics.add_get(head, 1, 1)
        assert %{body: %{"result" => result}} = Rpc.call(told, "eth_blockNumber")

        assert result == hex(height)
        height
    end
  end

  defp block_read(tenant, params, ingress \\ :single)

  defp block_read(tenant, params, :single) do
    response = Rpc.call(Tenant.credentials(tenant), "eth_getBlockByNumber", params)
    assert response.status == 200
    response
  end

  defp block_read(tenant, params, :batch) do
    item = %{jsonrpc: "2.0", id: 1, method: "eth_getBlockByNumber", params: params}

    response =
      Finch.build(
        :post,
        tenant.rpc_url,
        [{"content-type", "application/json"}],
        Jason.encode!([item])
      )
      |> Finch.request!(Lasso.Finch)

    assert response.status == 200
    assert [%{"id" => 1} = body] = Jason.decode!(response.body)
    %{status: 200, body: body}
  end

  defp current(head), do: :atomics.get(head, 1)

  defp hex(n), do: "0x" <> String.downcase(Integer.to_string(n, 16))
end
