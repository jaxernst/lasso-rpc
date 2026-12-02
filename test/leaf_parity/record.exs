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

attempt_deadline =
  case Regex.run(
         ~r/allocated_deadline_us =\n\s+(if attempt_timeout_ms == .*?else: reserved_at_us \+ attempt_timeout_ms \* 1_000)\n/s,
         source
       ) do
    [_, expression] -> expression
    nil -> "ExecutionEnvelope.attempt_deadline_us(envelope, reserved_at_us, attempt_timeout_ms)"
  end

bridges = """
  def leaf_exhaustion_error(ctx), do: exhaustion_error(ctx)
  def leaf_dispatch_exhaustion_error(ctx), do: dispatch_exhaustion_error(ctx)
  def leaf_possible_broadcast?(ctx, outcome), do: possible_broadcast?(ctx, outcome)
  def leaf_pruned_state_refusal?(ctx, outcome), do: pruned_state_refusal?(ctx, outcome)
  def leaf_owner_error(outcome), do: owner_error(outcome)
  def leaf_owner_terminal_error(outcome, channel), do: owner_terminal_error(outcome, channel)
  def leaf_fact_latency_ms(fact), do: fact_latency_ms(fact)
  def leaf_authoritative_not_dispatched?(fact), do: authoritative_not_dispatched?(fact)
  def leaf_policy_dispatched_error(ctx), do: policy_dispatched_error(ctx)
  def leaf_bounded_error(reason), do: bounded_error(reason)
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
    """
  else
    """
      def leaf_validate_completion(completion), do: validate_completion(completion)
      def leaf_deadline_certainty(gate, late), do: deadline_certainty(gate, late)
      def leaf_terminal_observations(events, gate), do: terminal_observations(events, gate)
      def leaf_protocol_reason(reason), do: bounded_protocol_reason(reason)
      def leaf_exit_reason(reason), do: normalize_exit_reason(reason)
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

Code.require_file("inputs.exs", __DIR__)
Code.require_file("cases.exs", __DIR__)

File.write!(out, :erlang.term_to_binary(LeafParity.Cases.record()))
