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

Code.require_file("inputs.exs", __DIR__)
Code.require_file("cases.exs", __DIR__)

File.write!(out, :erlang.term_to_binary(LeafParity.Cases.record()))
