defmodule LassoCore.LawsTest do
  @moduledoc """
  Laws the core keeps over any order of events, checked on generated runs. Each run draws from
  its own seed, so a failure names the seed that reproduces it.
  """
  use ExUnit.Case, async: true

  alias LassoCore.{Attempt, Budget, Request}

  @runs 500
  @deadline_us 100

  @decision [:terminal, :terminal_at_us, :terminal_event, :dispatch_certainty, :committed]

  test "an attempt's decision ignores every event after it finishes" do
    for seed <- 1..@runs do
      draw = draws(seed)
      {before, draw} = observations(draw, 0)
      {after_finish, _draw} = observations(draw, 100)

      finished = Attempt.new(0, @deadline_us) |> Attempt.observe(before) |> finish()
      later = Attempt.observe(finished, after_finish)

      assert Map.take(later, @decision) == Map.take(finished, @decision), "seed #{seed}"
    end
  end

  test "an event stamped at or past the deadline never changes an attempt's decision" do
    for seed <- 1..@runs do
      draw = draws(seed)
      {before, draw} = observations(draw, 0)
      {late, _draw} = observations(draw, 100)

      late =
        for {observation, key} <- late,
            do: {%{observation | event_us: late_stamp(observation)}, key}

      open = Attempt.observe(Attempt.new(0, @deadline_us), before)
      later = Attempt.observe(open, late)

      assert Map.take(later, @decision) == Map.take(open, @decision), "seed #{seed}"
    end
  end

  test "every reserved dispatch is released at most once and the count follows the channels" do
    for seed <- 1..@runs do
      {budget, held, _draw} =
        Enum.reduce(1..40, {budget(seed), [], draws(seed)}, fn _step, {budget, held, draw} ->
          {step, draw} = pick(draw, [:reserve, :reserve, :release, :release_again])
          {channel, draw} = channel(draw)
          dispatch_step(step, channel, budget, held, draw)
        end)

      assert budget.dispatch_count == length(budget.dispatched_channels), "seed #{seed}"
      assert Enum.sort(budget.dispatched_channels) == Enum.sort(held), "seed #{seed}"
    end
  end

  test "the core's retirements and settlements release each lease at most once" do
    for seed <- 1..@runs do
      draw = draws(seed)
      {route, draw} = pick(draw, [:captured, :uncaptured])
      {safety, draw} = pick(draw, [:broadcast, :other])
      {events, draw} = lease_events(draw)
      {settlement, _draw} = pick(draw, [:served, :local_terminal, :inconclusive])

      run =
        Enum.reduce(events, %{last: nil, original: nil, released: [], next: 1}, fn event, run ->
          lease_event(event, run, route, safety)
        end)

      {run, answer} = settle(run, settlement)

      assert run.released == Enum.uniq(run.released), "seed #{seed}"
      refute answer != nil and answer in run.released, "seed #{seed}"
    end
  end

  # An attempt starting retires the last error as the core decides; a failed attempt's error
  # becomes the last; an audit holds the last typed error as its original.
  defp lease_event({:fail, typed}, run, route, safety) do
    run = retire(run, route, safety, :retry_started)
    %{run | last: %{token: run.next, typed: typed}, next: run.next + 1}
  end

  defp lease_event(
         :audit,
         %{original: nil, last: %{typed: :typed} = last} = run,
         _route,
         _safety
       ),
       do: %{run | original: last}

  defp lease_event({:retire, reason}, run, route, safety), do: retire(run, route, safety, reason)
  defp lease_event(_event, run, _route, _safety), do: run

  defp retire(%{last: nil} = run, _route, _safety, _reason), do: run

  defp retire(%{last: last} = run, route, safety, reason) do
    case Request.retirement(route, safety, last.typed, reason, last == run.original) do
      :keep -> run
      :summarize -> %{run | last: %{last | token: nil}}
      :discard -> %{release(run, last) | last: %{last | token: nil}}
    end
  end

  # The finish: an audit settles first, releasing its original and the last error's hold on it;
  # then the answer replaces the last error, which leaves unless the answer carries its lease.
  defp settle(%{original: nil} = run, _settlement), do: replace(run, nil)

  defp settle(%{original: original} = run, :inconclusive),
    do: replace(%{run | original: nil}, original.token)

  defp settle(%{original: original} = run, settlement) do
    run = %{release(run, original) | original: nil}
    run = if run.last == original, do: %{run | last: %{original | token: nil}}, else: run

    case settlement do
      :served -> {run, run.next}
      :local_terminal -> replace(run, nil)
    end
  end

  defp replace(%{last: %{token: token}} = run, token), do: {run, token}
  defp replace(%{last: nil} = run, answer), do: {run, answer}
  defp replace(%{last: last} = run, answer), do: {release(run, last), answer}

  defp release(run, %{token: nil}), do: run
  defp release(run, %{token: token}), do: %{run | released: [token | run.released]}

  defp lease_events(draw) do
    {count, draw} = int(draw, 0..12)

    Enum.map_reduce(1..count//1, draw, fn _step, draw ->
      {kind, draw} = pick(draw, [:fail, :fail, :audit, :retire])

      case kind do
        :fail ->
          {typed, draw} = pick(draw, [:typed, :typed, :untyped])
          {{:fail, typed}, draw}

        :audit ->
          {:audit, draw}

        :retire ->
          {reason, draw} = pick(draw, [:retry_dispatched, :null_recovery_discarded])
          {{:retire, reason}, draw}
      end
    end)
  end

  defp dispatch_step(:reserve, {instance, transport} = channel, budget, held, draw) do
    case Budget.reserve_dispatch(budget, instance, transport, 0, :no_fallback) do
      {:ok, budget, _timeout_ms} -> {budget, [channel | held], draw}
      {:error, _reason} -> {budget, held, draw}
    end
  end

  defp dispatch_step(:release, {instance, transport} = channel, budget, held, draw) do
    {Budget.release_dispatch(budget, instance, transport), List.delete(held, channel), draw}
  end

  defp dispatch_step(:release_again, {instance, transport} = channel, budget, held, draw) do
    released = Budget.release_dispatch(budget, instance, transport)
    assert Budget.release_dispatch(released, instance, transport) == released
    {released, List.delete(held, channel), draw}
  end

  defp budget(seed) do
    safety = Enum.at([:replay_safe, :raw_transaction_broadcast, :unknown], rem(seed, 3))
    budget = Budget.new(1_000, {safety, :registry}, :none, <<seed::32>>)
    %{budget | dispatch_limit: Budget.max_candidate_admissions()}
  end

  defp finish(%{terminal: nil} = attempt), do: Attempt.close_deadline(attempt)
  defp finish(attempt), do: Attempt.commit(attempt)

  defp late_stamp(%{event_us: event_us}), do: @deadline_us + rem(event_us, 7)

  # A batch of up to eight observations with ids unique from `first_id`, stamped across the
  # attempt's window and a little past its deadline.
  defp observations(draw, first_id) do
    {count, draw} = int(draw, 0..8)

    Enum.map_reduce(first_id..(first_id + count - 1)//1, draw, fn id, draw ->
      {kind, draw} =
        pick(draw, [
          :send_started,
          :send_confirmed,
          :not_dispatched,
          :predispatch_failure,
          :task_exit,
          :transport_failure,
          :cancelled,
          :invalid_response,
          :response
        ])

      {event_us, draw} = int(draw, 0..(@deadline_us + 5))
      {fields, draw} = fields(kind, draw)
      {key, draw} = int(draw, 0..255)
      {{Map.merge(fields, %{id: id, kind: kind, event_us: event_us}), <<key, id::16>>}, draw}
    end)
  end

  # Each kind with the metadata the shell admits for it.
  defp fields(:transport_failure, draw) do
    {certainty, draw} = pick(draw, [:indeterminate, :dispatched])
    {%{certainty: certainty, reason: :timeout}, draw}
  end

  defp fields(:cancelled, draw) do
    {certainty, draw} = pick(draw, [:not_dispatched, :indeterminate, :dispatched])
    {%{certainty: certainty, reason: :caller_abandoned, censoring_boundary_us: 0}, draw}
  end

  defp fields(:response, draw) do
    {response_kind, draw} = pick(draw, [:success, :application_error])
    {%{response_kind: response_kind, io_duration_us: 1}, draw}
  end

  defp fields(:invalid_response, draw), do: {%{reason: :invalid_json, io_duration_us: 1}, draw}
  defp fields(:predispatch_failure, draw), do: {%{reason: :local, elapsed_us: 0}, draw}
  defp fields(_kind, draw), do: {%{}, draw}

  defp channel(draw) do
    {instance, draw} = pick(draw, ["a", "b", "c", "d"])
    {transport, draw} = pick(draw, [:http, :ws])
    {{instance, transport}, draw}
  end

  defp draws(seed), do: :rand.seed_s(:exsss, {seed, seed * 7, seed * 13})

  defp int(draw, first..last//1) do
    {value, draw} = :rand.uniform_s(last - first + 1, draw)
    {first + value - 1, draw}
  end

  defp pick(draw, options) do
    {index, draw} = :rand.uniform_s(length(options), draw)
    {Enum.at(options, index - 1), draw}
  end
end
