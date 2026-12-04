# Records every leaf case's result in this build. Run from the root of the build to record;
# `scripts/leaf-parity` runs it in both builds and compares.
[out] = System.argv()
{:ok, _} = Application.ensure_all_started(:telemetry)
Logger.configure(level: :none)

# The pipeline's private choices are reached through functions appended to its source and
# compiled in place, so each build calls its own.
source = File.read!("lib/lasso/core/request/request_pipeline.ex")

profile_exhaustion =
  case Regex.run(
         ~r/\n  defp finalize_profile_exhaustion\(ctx, %JError\{\} = terminal_error\) do\n.*?\n  end\n/s,
         source
       ) do
    [body] ->
      body
      |> String.replace("defp finalize_profile_exhaustion(", "def leaf_profile_exhaustion(")
      |> String.replace("finalize_error(terminal_error, ctx)", "{terminal_error, ctx}")
  end

mixed =
  if source =~ "defp mixed_method_not_found?(",
    do: "mixed_method_not_found?(ctx, reason)",
    else: "ErrorChoice.mixed_method_not_found?(error_facts(ctx), error_category(reason))"

no_channels_message =
  if source =~ "defp no_candidates_message(" do
    "reason |> ErrorChoice.no_candidates() |> no_candidates_message(ctx, fn -> wait end)"
  else
    """
    (
      {message, data} =
        build_exhaustion_error_message(
          ctx.method,
          if(reason == :no_eligible_providers, do: wait),
          ctx.chain_id
        )

      case reason do
        :archive_required ->
          "No eligible upstream for \#{ctx.method}: the requested block requires archival support, but no remaining provider on the requested transport declares it."

        :transport_unavailable ->
          "No eligible upstream for \#{ctx.method}: no remaining provider supports the requested transport."

        _ ->
          message
      end
      |> then(&{&1, data})
    )
    """
  end

attempt_deadline =
  case Regex.run(
         ~r/allocated_deadline_us =\n\s+(if attempt_timeout_ms == .*?else: reserved_at_us \+ attempt_timeout_ms \* 1_000)\n/s,
         source
       ) do
    [_, expression] ->
      expression

    nil ->
      "Lasso.RPC.ExecutionEnvelope.attempt_deadline_us(envelope, reserved_at_us, attempt_timeout_ms)"
  end

# Where the core decides whether a send may have broadcast and whether a pruned-state answer
# refused, the bridge applies the core's rules to the facts the shell reads.
refusal_rules =
  if source =~ "defp possible_broadcast?(" do
    """
      def leaf_possible_broadcast?(ctx, outcome), do: possible_broadcast?(ctx, outcome)
      def leaf_pruned_state_refusal?(ctx, outcome), do: pruned_state_refusal?(ctx, outcome)
    """
  else
    """
      def leaf_possible_broadcast?(%{method: "eth_sendRawTransaction"}, outcome) do
        ending = ExecutionEnding.from_fact(outcome.fact)

        LassoCore.Ending.rejection_decides?(ending) and
          LassoCore.Ending.unrecognized_rejection?(rejection(outcome))
      end

      def leaf_possible_broadcast?(_ctx, _outcome), do: false

      def leaf_pruned_state_refusal?(ctx, outcome),
        do:
          ctx.request.budget.execution_safety == :replay_safe and historical_state_read?(ctx) and
            Lasso.RPC.ProviderKnowledge.Constraint.pruned_state?(outcome)
    """
  end

bridges = """
  def leaf_exhaustion_error(ctx), do: exhaustion_error(ctx)
  def leaf_dispatch_exhaustion_error(ctx), do: dispatch_exhaustion_error(ctx)
#{refusal_rules}
  def leaf_owner_error(outcome), do: owner_error(outcome)
  def leaf_owner_terminal_error(outcome, channel), do: owner_terminal_error(outcome, channel)
  def leaf_fact_latency_ms(fact), do: fact_latency_ms(fact)
  def leaf_authoritative_not_dispatched?(fact), do: authoritative_not_dispatched?(fact)
  def leaf_policy_dispatched_error(ctx), do: policy_dispatched_error(ctx)
  def leaf_bounded_error(reason), do: bounded_error(reason)
  def leaf_retire_last_error(ctx, reason), do: retire_last_error(ctx, reason)
  def leaf_no_channels_message(ctx, reason, wait), do: #{no_channels_message}
  def leaf_mixed_method_not_found?(ctx, reason), do: #{mixed}
  def leaf_attempt_deadline_us(envelope, reserved_at_us, attempt_timeout_ms),
    do: (#{attempt_deadline})
#{profile_exhaustion}
"""

Code.put_compiler_option(:ignore_module_conflict, true)

source
|> String.trim_trailing()
|> String.replace(~r/end\z/, bridges <> "end\n")
|> Code.compile_string("lib/lasso/core/request/request_pipeline.ex")

# The owner's private choices, reached the same way. Where the core decides them, the bridge
# asks the core with a deadline past every input stamp and maps its answer to base's shape.
owner_source = File.read!("lib/lasso/core/request/request_owner.ex")

owner_bridges =
  if owner_source =~ "Attempt.completion(" do
    """
      def leaf_validate_completion(%AttemptCompletion{} = completion) do
        case Attempt.completion(
               1_000_000_000_000_000_000,
               completion.terminal_candidate,
               completion.completed_at_us,
               Attempt.result_kind(completion.result)
             ) do
          {:commit, terminal} -> {:ok, terminal}
          {:fail, reason} -> {:error, reason}
        end
      end

      def leaf_deadline_certainty(gate, nil), do: Attempt.deadline_certainty(gate, :none)
      def leaf_deadline_certainty(gate, late), do: Attempt.deadline_certainty(gate, {:some, late})
      def leaf_terminal_observations(events, gate), do: Attempt.terminal_observations(events, gate)

      def leaf_protocol_reason(reason) do
        {:commit, {:error, {:attempt_protocol, bounded}}, _} =
          Attempt.ending(1, 0, {:protocol, reason})

        bounded
      end

      def leaf_exit_reason(reason) do
        {:commit, {:error, {:transport_task_exit, bounded}}, _} =
          Attempt.ending(1, 0, {:exit, reason})

        bounded
      end

      def leaf_protocol_past_deadline?(deadline_us, event_us),
        do: Attempt.ending(deadline_us, event_us, {:protocol, :leaf}) == :deadline
    """
  else
    """
      def leaf_validate_completion(completion), do: validate_completion(completion)
      def leaf_deadline_certainty(gate, late), do: deadline_certainty(gate, late)
      def leaf_terminal_observations(events, gate), do: terminal_observations(events, gate)
      def leaf_protocol_reason(reason), do: bounded_protocol_reason(reason)
      def leaf_exit_reason(reason), do: normalize_exit_reason(reason)

      def leaf_protocol_past_deadline?(deadline_us, event_us),
        do: not ExecutionReducer.eligible?(struct(ExecutionReducer, deadline_us: deadline_us), event_us)
    """
  end

owner_source
|> String.trim_trailing()
|> String.replace(~r/end\z/, owner_bridges <> "end\n")
|> Code.compile_string("lib/lasso/core/request/request_owner.ex")

# The Finch adapter's private choices, each run inside an installed attempt context when the
# input is tracked, answering with what it returned and the terminal it reported.
finch_bridges = """
  def leaf_request_outcome(input, tracked, io_duration_us, method_class) do
    context =
      if tracked,
        do: AttemptProtocol.new_context(self(), make_ref(), 1_000_000_000_000_000_000)

    if context, do: AttemptProtocol.install_context(context)

    try do
      result = handle_request_outcome(input, context, :lease, io_duration_us, method_class)
      reported = if context, do: AttemptProtocol.take_terminal_candidate(context), else: :untracked
      {result, reported}
    after
      AttemptProtocol.clear_context()
    end
  end

  def leaf_handle_response(status, body, headers), do: handle_response(status, body, headers)

  def leaf_send_start_error(reason) do
    context = AttemptProtocol.new_context(self(), make_ref(), 1_000_000_000_000_000_000)
    AttemptProtocol.install_context(context)

    try do
      {send_start_error(reason, context), AttemptProtocol.take_terminal_candidate(context)}
    after
      AttemptProtocol.clear_context()
    end
  end
"""

"lib/lasso/core/transport/http/adapters/finch.ex"
|> File.read!()
|> String.trim_trailing()
|> String.replace(~r/end\z/, finch_bridges <> "end\n")
|> Code.compile_string("lib/lasso/core/transport/http/adapters/finch.ex")

# The HTTP transport's private choices about a received or rejected answer, each run inside an
# installed attempt context, answering with what it returned and the terminal it reported.
http_bridges = """
  def leaf_settle(input) do
    context = AttemptProtocol.new_context(self(), make_ref(), 1_000_000_000_000_000_000)
    AttemptProtocol.install_context(context)

    try do
      result = settle_raw_response(Map.put(input, :dispatch_context, context))
      {result, AttemptProtocol.take_terminal_candidate(context)}
    after
      AttemptProtocol.clear_context()
    end
  end

  def leaf_request_deadline(started_at_us, timeout, attempt_deadline_us),
    do: request_deadline_us(started_at_us, timeout, attempt_deadline_us)

  def leaf_commit_rejection(reason, error, method) do
    context = AttemptProtocol.new_context(self(), make_ref(), 1_000_000_000_000_000_000)
    AttemptProtocol.install_context(context)

    error =
      case error do
        :normalized ->
          normalize_transport(reason, %{method: method},
            provider_id: "leaf",
            context: :transport,
            transport: :http
          )

        error ->
          error
      end

    try do
      started = System.monotonic_time(:microsecond) + 1_000_000_000_000
      _ignored = commit_rejection_response(reason, error, %{method: method}, context, started)
      AttemptProtocol.take_terminal_candidate(context)
    after
      AttemptProtocol.clear_context()
    end
  end
"""

"lib/lasso/core/transport/http/http.ex"
|> File.read!()
|> String.trim_trailing()
|> String.replace(~r/end\z/, http_bridges <> "end\n")
|> Code.compile_string("lib/lasso/core/transport/http/http.ex")

# The WebSocket transport's private choices about a send and its reply, each run inside an
# installed attempt context, answering with what it returned and the terminal it reported.
ws_source = File.read!("lib/lasso/core/transport/websocket/websocket.ex")

call_timeout =
  case Regex.run(~r/\n    (case remaining_us\(deadline_us\) do\n.*?\n    end)\n/s, ws_source) do
    [_, expression] -> String.replace(expression, "remaining_us(deadline_us)", "remaining_us")
    nil -> "Websocket.call_timeout_ms(remaining_us)"
  end

ws_bridges = """
  def leaf_call_timeout_ms(remaining_us) do
    #{call_timeout}
  end

  def leaf_settle(validation, raw_bytes, method) do
    leaf_in_context(1_000_000_000_000_000_000, fn context ->
      settle_validated_response(%{
        validation: validation,
        raw_bytes: raw_bytes,
        transport_id: 1,
        client_id: 7,
        context: context,
        provider_id: "leaf",
        classification_context: %{
          profile: "default",
          chain_id: 1,
          provider_capabilities: nil,
          method: method
        },
        response_lease: nil,
        io_duration_us: 3,
        validated_at_us: 5
      })
    end)
  end

  def leaf_send_failure(reason),
    do: leaf_in_context(1_000_000_000_000_000_000, &record_send_failure(&1, reason))

  def leaf_request_deadline(started_at_us, timeout, nil),
    do: request_deadline_us(started_at_us, timeout)

  def leaf_request_deadline(started_at_us, timeout, attempt_deadline_us),
    do: leaf_in_context(attempt_deadline_us, fn _ -> request_deadline_us(started_at_us, timeout) end)

  def leaf_await(messages, certainty, :untracked) do
    token = make_ref()
    Enum.each(messages, &send(self(), leaf_message(&1, token)))
    result = leaf_await_reply(token, certainty, nil)
    leaf_flush(token)
    {result, :untracked}
  end

  def leaf_await(messages, certainty, :tracked) do
    leaf_in_context(1_000_000_000_000_000_000, fn context ->
      token = make_ref()
      Enum.each(messages, &send(self(), leaf_message(&1, token)))
      result = leaf_await_reply(token, certainty, context)
      leaf_flush(token)
      result
    end)
  end

  defp leaf_await_reply(token, certainty, context) do
    await_transport_response(%{
      token: token,
      generation: 1,
      transport_id: 1,
      client_id: 7,
      provider_id: "leaf",
      context: context,
      deadline_us: 10,
      classification_context: %{},
      response_lease: nil,
      started_us: 2,
      connection: :leaf_connection,
      certainty: certainty
    })
  end

  defp leaf_flush(token) do
    receive do
      message when elem(message, 1) == token -> leaf_flush(token)
    after
      0 -> :ok
    end
  end

  defp leaf_message({:accepted, at}, token), do: {:ws_transport_send_accepted, token, 1, at}
  defp leaf_message({:confirmed, at}, token), do: {:ws_transport_send_confirmed, token, 1, at}
  defp leaf_message({:rejected, reason}, token), do: {:ws_transport_send_rejected, token, 1, reason}
  defp leaf_message(:timeout, token), do: {:ws_transport_timeout, token, 1}
  defp leaf_message({:disconnected, reason}, token), do: {:ws_transport_disconnected, token, 1, reason}
  defp leaf_message({:stale, message}, token), do: put_elem(leaf_message(message, token), 2, 0)

  defp leaf_message({:response, validated_at}, token),
    do: {:ws_transport_response, token, 1, :leaf_connection, {:invalid, :invalid_json}, "x", 3, validated_at}

  defp leaf_in_context(deadline_us, fun) do
    context = AttemptProtocol.new_context(self(), make_ref(), deadline_us)
    AttemptProtocol.install_context(context)

    try do
      result = fun.(context)
      {result, AttemptProtocol.take_terminal_candidate(context)}
    after
      AttemptProtocol.clear_context()
    end
  end
"""

ws_source
|> String.trim_trailing()
|> String.replace(~r/end\z/, ws_bridges <> "end\n")
|> Code.compile_string("lib/lasso/core/transport/websocket/websocket.ex")

# The local head checks, reached the same way.
head_source = File.read!("lib/lasso/core/request/head_policy.ex")

head_bridges =
  if head_source =~ "alias LassoCore.Head" do
    """
      def leaf_check(height, timestamp, now, target, minimum, max_age),
        do: Head.check(height, timestamp, now, option(target), option(minimum), max_age)

      def leaf_target(last_error, minimum) do
        attempt = if is_nil(last_error), do: :first, else: :retry
        attempt |> Head.target(option(minimum)) |> value()
      end

      def leaf_reason(reason), do: Head.reason_text(reason)

      def leaf_recovery_gap(recovery, height),
        do: recovery |> recovered() |> Head.recovery_gap(height) |> value()

      def leaf_max_age(block_time_ms), do: Head.max_age_ms(Head.block_time(block_time_ms))
    """
  else
    """
      def leaf_check(height, timestamp, now, target, minimum, max_age) do
        with :ok <- validate_target(height, target),
             :ok <- validate_minimum(height, minimum),
             do: validate_age(timestamp * 1_000, now, max_age)
      end

      def leaf_target(last_error, minimum), do: if(is_nil(last_error), do: nil, else: minimum)
      def leaf_reason(reason), do: bounded_reason(reason)
      def leaf_recovery_gap(recovery, height), do: recovery_gap(recovery, height)

      def leaf_max_age(block_time_ms) do
        block_time =
          if is_integer(block_time_ms) and block_time_ms > 0, do: block_time_ms, else: 12_000

        max(60_000, 4 * block_time)
      end
    """
  end

[_, block_age] = Regex.run(~r/\n\s+block_age_ms: (.*?),\n/, head_source)

head_source
|> String.trim_trailing()
|> String.replace(~r/end\z/, "  def leaf_block_age_ms(now, timestamp), do: #{block_age}\nend")
|> String.replace(~r/end\z/, head_bridges <> "end\n")
|> Code.compile_string("lib/lasso/core/request/head_policy.ex")

# The knowledge effects' batch precedence, reached the same way.
effects_source = File.read!("lib/lasso/core/provider_knowledge/effects.ex")

effects_bridges =
  if effects_source =~ "Rank.precedence(" do
    """
      def leaf_precedence(entries) do
        entries
        |> Enum.map(fn {descriptor, class, learned?} -> {descriptor, class, is_map(learned?)} end)
        |> Rank.precedence()
      end
    """
  else
    """
      def leaf_precedence(entries) do
        applied =
          entries
          |> Enum.sort_by(fn {_descriptor, class, learned?} ->
            {class == 2 or is_map(learned?), class, is_map(learned?)}
          end)
          |> Enum.map(&elem(&1, 0))

        deferred =
          for {descriptor, class, learned?} <- entries,
              class == 2 or is_map(learned?),
              do: descriptor

        head_only = entries |> Enum.sort_by(&elem(&1, 1)) |> Enum.map(&elem(&1, 0))
        {applied, deferred, head_only}
      end
    """
  end

effects_source
|> String.trim_trailing()
|> String.replace(~r/end\z/, effects_bridges <> "end\n")
|> Code.compile_string("lib/lasso/core/provider_knowledge/effects.ex")

# Candidate listing's gates and capability fallback, reached the same way.
listing_source = File.read!("lib/lasso/providers/candidate_listing.ex")

listing_bridges =
  if listing_source =~ "Eligibility.gate(" do
    """
      def leaf_gate(observed, filters, mode), do: Eligibility.gate(observed, eligibility(filters), mode)
      def leaf_capable(pairs), do: Eligibility.capable(pairs)
      def leaf_resolve_gates?(mode, capable, gated), do: Eligibility.resolve_gates?(mode, capable, gated)
    """
  else
    """
      def leaf_gate(observed, filters, mode) do
        protocol = Map.get(filters, :protocol)
        include_half_open = Map.get(filters, :include_half_open, false)

        observed
        |> Enum.map(&filter_routing_gate_transports(&1, filters, mode))
        |> Enum.filter(fn c ->
          transport_available?(c, protocol) and
            candidate_gate_ready?(c, protocol, include_half_open, filters, mode)
        end)
        |> filter_by_archival(Map.get(filters, :requires_archival))
        |> filter_by_subscribe_new_heads(Map.get(filters, :requires_subscribe_new_heads))
        |> filter_excluded(filters)
      end

      def leaf_capable(pairs) do
        capable =
          Enum.flat_map(pairs, fn {candidate, transports} ->
            if transports == [], do: [], else: [%{candidate | transports: transports}]
          end)

        if capable == [], do: Enum.map(pairs, &elem(&1, 0)), else: capable
      end

      def leaf_resolve_gates?(mode, capable, gated), do: mode == :ranked and capable != gated
    """
  end

listing_source
|> String.trim_trailing()
|> String.replace(~r/end\z/, listing_bridges <> "end\n")
|> Code.compile_string("lib/lasso/providers/candidate_listing.ex")

# The breaker's delays and counting, reached the same way. The jitter draw is seeded, so two
# builds agree exactly when they draw from the same bound.
breaker_source = File.read!("lib/lasso/core/support/circuit_breaker.ex")

breaker_bridges =
  if breaker_source =~ "Breaker.reopen_delay(" do
    """
      def leaf_reopen_delay(error, category, opens, timeouts, base, max),
        do: Breaker.reopen_delay(category, retry_hint(error), opens, timeouts, base, max)

      def leaf_counts?(error, shared?), do: counts_against_breaker?(error, %{shared_mode: shared?})
    """
  else
    """
      def leaf_reopen_delay(error, category, opens, timeouts, base, max) do
        state = %{
          consecutive_open_count: opens,
          category_recovery_timeouts: timeouts,
          base_recovery_timeout: base,
          max_recovery_timeout: max
        }

        compute_reopen_delay(state, error, category)
      end

      def leaf_counts?(error, shared?), do: shared_breaker_penalty?(error, %{shared_mode: shared?})
    """
  end

breaker_source
|> String.trim_trailing()
|> String.replace(
  ~r/end\z/,
  breaker_bridges <>
    """
      def leaf_add_jitter(delay_ms, seed) do
        :rand.seed(:exsss, seed)
        add_jitter(delay_ms)
      end
    end
    """
)
|> Code.compile_string("lib/lasso/core/support/circuit_breaker.ex")

# The retry advice an unavailable transaction provider's message gives, from the line that
# writes it.
confirmation_source = File.read!("lib/lasso/core/request/transaction_confirmation.ex")
[retry_line] = Regex.run(~r/retry = if retry_ms, do: .*?, else: ""/, confirmation_source)

confirmation_source
|> String.trim_trailing()
|> String.replace(~r/end\z/, """
  def leaf_retry_text(retry_ms) do
    #{retry_line}
    retry
  end
end
""")
|> Code.compile_string("lib/lasso/core/request/transaction_confirmation.ex")

Code.require_file("inputs.exs", __DIR__)
Code.require_file("cases.exs", __DIR__)

# Every export of the pure core is counted as the cases run, so the comparison can name the
# core functions no case reached. A build without the core counts nothing.

core =
  for module <- Application.spec(:lasso, :modules),
      String.starts_with?(Atom.to_string(module), "Elixir.LassoCore."),
      do: Code.ensure_loaded!(module)

capture = System.get_env("LEAF_CAPTURE")

if capture && core != [] do
  # Records each distinct call of a core export with its result, up to a cap per function, for
  # the core's vector files.
  Code.require_file("capture.exs", __DIR__)
  {recorded, calls} = LeafParity.Capture.run(core, &LeafParity.Cases.record/0)
  File.write!(capture, :erlang.term_to_binary(calls))
  File.write!(out, :erlang.term_to_binary(recorded))
else
  for module <- core, do: :erlang.trace_pattern({module, :_, :_}, true, [:call_count])
  :erlang.trace(:all, true, [:call])
  recorded = LeafParity.Cases.record()
  :erlang.trace(:all, false, [:call])

  reach =
    for module <- core, {name, arity} <- module.__info__(:functions), into: %{} do
      {:call_count, count} = :erlang.trace_info({module, name, arity}, :call_count)
      {{module, name, arity}, count || 0}
    end

  File.write!(out, :erlang.term_to_binary(Map.put(recorded, :core_reach, reach)))
end
