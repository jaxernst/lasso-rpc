defmodule Lasso.Integration.WebSocketIngressTest do
  use ExUnit.Case, async: false

  alias Lasso.Core.Streaming.{
    ClientSubscriptionRegistry,
    ContinuityBudget,
    Ingress,
    InstanceSubscriptionRegistry,
    StreamCoordinator
  }

  alias Lasso.RPC.Transport.WebSocket.Handler

  @mebibyte String.duplicate("1", 1_024 * 1_024)

  test "operator telemetry reports the combined bounded WebSocket memory envelope" do
    handler_id = "stream-memory-#{System.unique_integer([:positive])}"
    observer = self()

    events = [
      [:lasso, :stream, :continuity_budget, :snapshot],
      [:lasso, :stream, :ingress, :snapshot],
      [:lasso, :stream, :memory, :snapshot]
    ]

    :ok =
      :telemetry.attach_many(
        handler_id,
        events,
        fn event, measurements, _metadata, _config ->
          send(observer, {:stream_measurement, event, measurements})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    budget = ContinuityBudget.stats()
    ingress = Ingress.stats()
    assert :ok = Lasso.Telemetry.measure_continuity_budget()

    assert_receive {:stream_measurement, [:lasso, :stream, :continuity_budget, :snapshot],
                    %{used_bytes: budget_bytes}}

    assert_receive {:stream_measurement, [:lasso, :stream, :ingress, :snapshot],
                    %{used_bytes: ingress_bytes}}

    assert_receive {:stream_measurement, [:lasso, :stream, :memory, :snapshot],
                    %{used_bytes: used_bytes, limit_bytes: limit_bytes}}

    assert budget_bytes == budget.used_bytes
    assert ingress_bytes == ingress.used_bytes
    assert used_bytes == budget_bytes + ingress_bytes
    assert limit_bytes == budget.node_limit + ingress.node_bytes
  end

  test "a stalled upstream connection owner cannot accumulate unbounded frames" do
    test_pid = self()

    owner =
      spawn(fn ->
        receive do
          :drain ->
            receive do
              {:"$gen_call", from, _message} -> GenServer.reply(from, :ok)
            end

            receive do: (:stop -> :ok)
        end
      end)

    on_exit(fn -> stop_owner(owner) end)

    monitor = Process.monitor(owner)
    state = %{parent: owner, connection_generation: make_ref()}
    frame = ~s({"jsonrpc":"2.0","id":1,"result":"0x#{@mebibyte}"})

    reader =
      Task.async(fn ->
        for sent <- 1..100 do
          assert {:ok, ^state} = Handler.handle_frame({:text, frame}, state)
          send(test_pid, {:sent, sent})
        end
      end)

    # A frame that doesn't fit waits for the owner.
    Lasso.Test.Eventually.assert_eventually(fn ->
      {:message_queue_len, queued} = Process.info(owner, :message_queue_len)
      queued > 1 and queued == ingress_messages(owner) + 1
    end)

    held = ingress_messages(owner)
    next = held + 1
    assert held <= div(Ingress.stats().owner_bytes, 1_024 * 1_024)
    assert_receive {:sent, ^held}
    refute_receive {:sent, ^next}, 50

    send(owner, :drain)
    assert_receive {:sent, ^next}
    Task.shutdown(reader, :brutal_kill)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}
    Lasso.Test.Eventually.assert_eventually(fn -> ingress_messages(owner) == 0 end)
  end

  test "instance fanout reports overload instead of filling a stalled consumer mailbox" do
    test_pid = self()
    instance_id = "ingress-#{System.unique_integer([:positive])}"
    key = {:newHeads}

    consumer =
      spawn(fn ->
        :ok = InstanceSubscriptionRegistry.register_consumer(instance_id, key)
        send(test_pid, :registered)
        receive do: (:stop -> :ok)
      end)

    on_exit(fn -> stop_owner(consumer) end)

    unrelated = spawn(fn -> receive do: (:stop -> :ok) end)
    on_exit(fn -> stop_owner(unrelated) end)
    assert :ok = Ingress.send(unrelated, :unrelated_event)

    assert_receive :registered
    payload = %{"number" => "0x1", "extraData" => "0x" <> @mebibyte}
    event = {:instance_subscription_event, instance_id, key, payload, 1}

    assert {held, {:error, [{^consumer, _meta}]}} =
             fill(fn -> InstanceSubscriptionRegistry.dispatch(instance_id, key, event) end)

    assert {:message_queue_len, ^held} = Process.info(consumer, :message_queue_len)
    assert ingress_messages(consumer) == held

    stop_owner(unrelated)

    monitor = Process.monitor(consumer)
    Process.exit(consumer, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^consumer, :killed}
    Lasso.Test.Eventually.assert_eventually(fn -> ingress_messages(consumer) == 0 end)
  end

  test "the public coordinator entrypoint bounds a paused coordinator mailbox" do
    profile = "ingress-#{System.unique_integer([:positive])}"
    key = {:newHeads}

    pid =
      start_supervised!({StreamCoordinator, {profile, 1, key, primary_provider_id: "upstream"}})

    :ok = :sys.suspend(pid)

    on_exit(fn ->
      if Process.alive?(pid), do: :sys.resume(pid)
    end)

    payload = %{"hash" => "0x1", "number" => "0x1", "extraData" => "0x" <> @mebibyte}

    assert {held, {:error, :owner_bytes}} =
             fill(fn ->
               StreamCoordinator.upstream_event(profile, 1, key, "upstream", nil, payload, 1)
             end)

    assert {:message_queue_len, ^held} = Process.info(pid, :message_queue_len)
    assert ingress_messages(pid) == held

    :ok = :sys.resume(pid)
    :sys.get_state(pid)
    assert ingress_messages(pid) == 0
  end

  test "client fanout saturation terminates continuity without advancing the stream marker" do
    profile = "client-ingress-#{System.unique_integer([:positive])}"
    key = {:newHeads}
    registry = start_supervised!({ClientSubscriptionRegistry, {profile, 1}})

    coordinator =
      start_supervised!({StreamCoordinator, {profile, 1, key, primary_provider_id: "upstream"}})

    initial_stream = :sys.get_state(coordinator).state
    :ok = :sys.suspend(registry)
    on_exit(fn -> if Process.alive?(registry), do: :sys.resume(registry) end)
    payload = %{"hash" => "0x1", "number" => "0x1", "extraData" => "0x" <> @mebibyte}

    assert {held, {:error, :owner_bytes}} =
             fill(fn -> ClientSubscriptionRegistry.dispatch(profile, 1, key, payload) end)

    assert :ok = StreamCoordinator.upstream_event(profile, 1, key, "upstream", nil, payload, 1)

    state = :sys.get_state(coordinator)
    assert state.failover_status == :degraded
    assert state.state == initial_stream
    assert ingress_messages(registry) == held

    :ok = :sys.resume(registry)
    :sys.get_state(registry)
    assert ingress_messages(registry) == 0
  end

  # Repeats an admission until it is refused, and returns how many were admitted.
  defp fill(admit, held \\ 0) do
    case admit.() do
      :ok -> fill(admit, held + 1)
      refused -> {held, refused}
    end
  end

  defp ingress_messages(owner) do
    # Releases sent before this call are counted when it returns.
    %{} = Ingress.stats()
    :ets.select_count(:lasso_stream_ingress, [{{{owner, :_}, :_, :_}, [], [true]}])
  end

  defp stop_owner(owner) do
    monitor = Process.monitor(owner)
    if Process.alive?(owner), do: Process.exit(owner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^owner, _}, 5_000
  end
end
