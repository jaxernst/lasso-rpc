defmodule Lasso.Test.Harness.Settle do
  @moduledoc "Named surface deadlines and operation-scoped fleet accounting."
  import ExUnit.Assertions
  alias Lasso.Test.Differential.Recorder

  def listen(event) do
    owner = self()
    ref = make_ref()

    :ok =
      :telemetry.attach(
        ref,
        event,
        &__MODULE__.forward/4,
        {owner, ref}
      )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(ref) end)
    %{id: ref, event: event}
  end

  @doc false
  def forward(event, measurements, metadata, {owner, ref}) do
    send(owner, {:surface, ref, event, measurements, metadata})
  end

  def unlisten(%{id: ref}), do: :telemetry.detach(ref)

  def await(name, predicate, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    check(name, predicate, deadline)
  end

  defp check(name, predicate, deadline) do
    case predicate.() do
      {:ok, result} ->
        result

      other ->
        remaining = deadline - System.monotonic_time(:millisecond)
        assert remaining > 0, "settle deadline: #{name}; last surface: #{inspect(other)}"
        # A bounded wait between surface requests; never reads private state.
        receive do
          {:settle_wakeup, ^name} -> :ok
        after
          min(10, remaining) -> :ok
        end

        check(name, predicate, deadline)
    end
  end

  @doc """
  Waits until each fleet has received the chain-identity probe its upstream gets on joining a
  chain. The probe scheduler visits one upstream per tick, so a test that ends before every
  visit would otherwise record a probe in some runs and not others.
  """
  def identified(fleets) do
    for fleet <- fleets do
      await("#{fleet.name} identity probe", fn ->
        if Enum.any?(
             Lasso.Test.Harness.Fleet.drain(fleet),
             &(&1.request["method"] == "eth_chainId")
           ),
           do: {:ok, :probed},
           else: :unprobed
      end)
    end

    :ok
  end

  @doc """
  Like `await/3` for a condition a head round decides. Under the trace differential each check
  first waits for one more round verdict on the tenant's profile, so the checks follow the
  rounds rather than the clock.
  """
  def rounds(name, tenant, predicate, timeout \\ 5_000) do
    if Recorder.attached?(),
      do: check_rounds(name, tenant.profile, predicate, deadline(timeout), 1),
      else: await(name, predicate, timeout)
  end

  @doc """
  Like `rounds/4`, but the first check waits for the profile's next verdict rather than its
  first, so rounds already judged before the caller changed the world are not counted.
  """
  def next_rounds(name, tenant, predicate, timeout \\ 5_000) do
    if Recorder.attached?(),
      do:
        check_rounds(
          name,
          tenant.profile,
          predicate,
          deadline(timeout),
          Recorder.verdict_count(tenant.profile) + 1
        ),
      else: await(name, predicate, timeout)
  end

  defp check_rounds(name, profile, predicate, deadline, round) do
    :ok = Recorder.verdicts(profile, round, max(deadline - now(), 0))

    case predicate.() do
      {:ok, result} ->
        result

      other ->
        assert now() < deadline, "settle deadline: #{name}; last surface: #{inspect(other)}"
        check_rounds(name, profile, predicate, deadline, round + 1)
    end
  end

  @doc """
  Under the trace differential, waits for the tenant's next head-round verdict and then half
  of `interval_ms`, so what the caller does next lands midway between two rounds in every run.
  Otherwise returns at once.
  """
  def between_rounds(tenant, interval_ms) do
    if Recorder.attached?() do
      :ok = Recorder.verdicts(tenant.profile, Recorder.verdict_count(tenant.profile) + 1, 5_000)
      Process.sleep(div(interval_ms, 2))
    end

    :ok
  end

  @doc """
  Like `await/3` for a condition a clock decides. Under the trace differential it checks once,
  at monotonic time `at_ms`, which the caller places well clear of the moment the condition
  turns, so the number of checks does not follow the scheduler.
  """
  def at(name, at_ms, predicate, timeout \\ 5_000) do
    if Recorder.attached?() do
      Process.sleep(max(at_ms - now(), 0))

      case predicate.() do
        {:ok, result} -> result
        other -> flunk("settle at #{at_ms}: #{name}; surface: #{inspect(other)}")
      end
    else
      await(name, predicate, timeout)
    end
  end

  @doc """
  Runs `fun` again and again for `window_ms`. Under the trace differential it runs every
  `step_ms`, a fixed number of times, so how often it ran does not follow the scheduler.
  """
  def window(window_ms, fun, step_ms \\ 100) do
    started = now()

    if Recorder.attached?() do
      for step <- 0..(div(window_ms, step_ms) - 1) do
        Process.sleep(max(started + step * step_ms - now(), 0))
        fun.()
      end
    else
      Stream.repeatedly(fun)
      |> Stream.take_while(fn _ -> now() < started + window_ms end)
      |> Stream.run()
    end

    :ok
  end

  defp deadline(timeout), do: now() + timeout
  defp now, do: System.monotonic_time(:millisecond)

  def event(%{id: ref, event: signal}, match, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    receive_event(ref, signal, match, deadline)
  end

  defp receive_event(ref, signal, match, deadline) do
    receive do
      {:surface, ^ref, event, measurements, metadata} ->
        if match.(metadata),
          do: {event, measurements, metadata},
          else: receive_event(ref, signal, match, deadline)
    after
      max(0, deadline - System.monotonic_time(:millisecond)) ->
        flunk("settle deadline: telemetry #{inspect(signal)}")
    end
  end

  @doc """
  Counts scoped sends between fleet cursors around a completed operation.

  The callback must return only after its correlated closing marker. Callers own
  the fleets and quiesce other matching producers. This does not cover future
  background traffic, other nodes, or response delivery by held handlers.
  """
  def closed(marker, fleets, scope) do
    # The router rewrites wire IDs. A test owns these fleets, has one operation
    # in flight, and accounts for every matching wire request between cursors.
    cursors = Enum.map(fleets, &length(Lasso.Test.Harness.Fleet.drain(&1)))
    result = marker.()

    reports =
      Enum.zip(fleets, cursors)
      |> Enum.flat_map(fn {fleet, cursor} ->
        fleet |> Lasso.Test.Harness.Fleet.drain() |> Enum.drop(cursor)
      end)

    reports =
      Enum.filter(reports, fn report ->
        report.request["method"] == scope.method and report.request["params"] == scope.params
      end)

    {result, reports}
  end
end
