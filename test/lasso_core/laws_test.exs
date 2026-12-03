defmodule LassoCore.LawsTest do
  @moduledoc """
  Laws the core keeps over any order of events, checked on generated runs. Each run draws from
  its own seed, so a failure names the seed that reproduces it.
  """
  use ExUnit.Case, async: true

  alias LassoCore.{Attempt, Budget, Leases}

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

  test "each lease the request disposes of has one effective disposal, and the finish releases none" do
    for seed <- 1..@runs do
      {ops, draw} = lease_ops(draws(seed))
      {answer, _draw} = lease(draw)

      {ledger, commands} =
        Enum.reduce(ops, {Leases.new(), []}, fn op, {ledger, commands} ->
          {ledger, emitted} = lease_op(ledger, op)
          {ledger, commands ++ emitted}
        end)

      finished = Leases.finish(ledger, answer)
      {discards, _released} = Enum.flat_map_reduce(ops, %{}, &discard/2)
      discarded = for {:release, token, _reason} <- discards, do: token

      kept =
        for {:hold, {:some, token}} <- ops,
            token not in discarded and {:some, token} != answer,
            uniq: true,
            do: token

      assert commands == discards, "seed #{seed}"
      assert finished.held == kept, "seed #{seed}"
      assert finished.released == Enum.uniq(finished.released), "seed #{seed}"
      assert effective(finished.released, discards) == first_reasons(discards), "seed #{seed}"

      assert MapSet.disjoint?(MapSet.new(finished.released), MapSet.new(finished.handed_off)),
             "seed #{seed}"

      assert Enum.sort(finished.released ++ finished.handed_off ++ finished.held) ==
               Enum.sort(touched(ops, answer)),
             "seed #{seed}"
    end
  end

  test "a finished request changes no more and releases only what it did not hand off" do
    for seed <- 1..@runs do
      {ops, draw} = lease_ops(draws(seed))
      {answer, draw} = lease(draw)
      {later, _draw} = lease_ops(draw)

      {ledger, _commands} =
        Enum.reduce(ops, {Leases.new(), []}, fn op, {ledger, _} -> lease_op(ledger, op) end)

      finished = Leases.finish(ledger, answer)

      for op <- [{:finish, answer} | later] do
        {after_op, emitted} = lease_op(finished, op)
        assert after_op == finished, "seed #{seed}"
        assert emitted == late(finished, op), "seed #{seed}"
      end
    end
  end

  defp lease_op(ledger, {:hold, lease}), do: {Leases.hold(ledger, lease), []}
  defp lease_op(ledger, {:release, lease, reason}), do: Leases.release(ledger, lease, reason)

  defp lease_op(ledger, {:replace, lease, answer, reason}),
    do: Leases.replace(ledger, lease, answer, reason)

  defp lease_op(ledger, {:replace_settled, lease, answer, reason}),
    do: Leases.replace_settled(ledger, lease, answer, reason)

  defp lease_op(ledger, {:finish, answer}), do: {Leases.finish(ledger, answer), []}

  # Each released lease's effective disposal: the reason of the first release naming it.
  defp effective(released, discards) do
    reasons = first_reasons(discards)
    Map.new(released, &{&1, Map.fetch!(reasons, &1)})
  end

  defp first_reasons(discards) do
    Enum.reduce(discards, %{}, fn {:release, token, reason}, reasons ->
      Map.put_new(reasons, token, reason)
    end)
  end

  # What a finished request emits for a later event: one release for a discarded lease it did
  # not hand off, nothing otherwise.
  defp late(%{handed_off: handed_off}, {:release, {:some, token}, reason}),
    do: if(token in handed_off, do: [], else: [{:release, token, reason}])

  defp late(finished, {:replace, lease, lease, _reason}), do: late(finished, :none)

  defp late(finished, {:replace, lease, _answer, reason}),
    do: late(finished, {:release, lease, reason})

  defp late(finished, {:replace_settled, {:some, token} = lease, answer, reason}) do
    if token in finished.settled,
      do: [],
      else: late(finished, {:replace, lease, answer, reason})
  end

  defp late(_finished, _op), do: []

  # Every lease the request held, discarded or answered with. A replacement whose answer carries
  # the replaced lease discards nothing, and the answer a replacement names reaches the request
  # only through its own hold.
  defp touched(ops, answer) do
    tokens =
      for op <- ops, {:some, token} <- [discarded(op)], do: token

    Enum.uniq(tokens ++ for({:some, token} <- [answer], do: token))
  end

  defp discarded({:hold, lease}), do: lease
  defp discarded({:release, lease, _reason}), do: lease

  defp discarded({kind, lease, lease, _reason}) when kind in [:replace, :replace_settled],
    do: :none

  defp discarded({kind, lease, _answer, _reason}) when kind in [:replace, :replace_settled],
    do: lease

  # Each discard yields its release, a repeated one included, except a replacement that leaves
  # a lease a claim audit first released as a local terminal. The model keeps each released
  # lease's first reason.
  defp discard({:replace_settled, {:some, token} = lease, answer, reason}, released) do
    if Map.get(released, token) == :claim_audit_local_terminal,
      do: {[], released},
      else: discard({:replace, lease, answer, reason}, released)
  end

  defp discard({:replace_settled, lease, answer, reason}, released),
    do: discard({:replace, lease, answer, reason}, released)

  defp discard({:release, {:some, token}, reason}, released),
    do: {[{:release, token, reason}], Map.put_new(released, token, reason)}

  defp discard({:replace, lease, lease, _reason}, released), do: {[], released}

  defp discard({:replace, {:some, token}, _answer, reason}, released),
    do: {[{:release, token, reason}], Map.put_new(released, token, reason)}

  defp discard(_op, released), do: {[], released}

  # Up to twenty holds, releases and replacements over six leases, with `:none` among them.
  defp lease_ops(draw) do
    {count, draw} = int(draw, 0..20)

    Enum.map_reduce(1..count//1, draw, fn _step, draw ->
      {kind, draw} = pick(draw, [:hold, :hold, :release, :replace, :replace_settled])
      {lease, draw} = lease(draw)

      {reason, draw} =
        pick(draw, [
          :caller_abandoned,
          :deadline_exhausted,
          :retry_started,
          :claim_audit_local_terminal
        ])

      case kind do
        :hold ->
          {{:hold, lease}, draw}

        :release ->
          {{:release, lease, reason}, draw}

        replace ->
          {answer, draw} = lease(draw)
          {{replace, lease, answer, reason}, draw}
      end
    end)
  end

  defp lease(draw) do
    {token, draw} = int(draw, 0..6)
    {if(token == 0, do: :none, else: {:some, token}), draw}
  end

  defp dispatch_step(:reserve, {instance, transport} = channel, budget, held, draw) do
    case Budget.reserve_dispatch(budget, instance, transport, 0, false) do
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
