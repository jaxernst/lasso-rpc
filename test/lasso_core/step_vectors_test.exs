defmodule LassoCore.StepVectorsTest do
  @moduledoc """
  Exact transitions of the request machine: from a fresh request, each sequence of
  observations returns exactly these commands, in this order, at the boundaries where a wrong
  machine would still look plausible.
  """
  use ExUnit.Case, async: true

  alias LassoCore.{Budget, Request}

  @timeout_ms 1_000
  @deadline_us @timeout_ms * 1_000

  @prepared [
    {{:method, :allowed, "eth_getBalance"}, [:initialize_head]},
    {:head_initialized, [:capture_route]},
    {{:route_captured, :ok}, [:prepare_payload]},
    {{:payload, :ok, :ok}, [:check_override]},
    {{:override, :ok, :unpinned}, [:check_declared]},
    {{:declared, :serves}, [:check_local]},
    {{:local, :continue, :ok}, [:select]}
  ]

  @to_admission @prepared ++
                  [
                    {{:selected, :some, :ok}, [:start_upstream]},
                    {{:next, :ok}, [:pop]},
                    {{:popped, :listed}, [:check_refusal]},
                    {{:refused, false}, [:admit_candidate]}
                  ]

  defp request,
    do: Request.new(Budget.new(@timeout_ms, {:replay_safe, :registry}, :none, "nonce"))

  # Steps through every observation and returns the request and the commands of each step.
  defp walk(request \\ request(), vector) do
    Enum.map_reduce(vector, request, fn {observation, _expected}, request ->
      {request, commands} = Request.step(request, observation)
      {{observation, commands}, request}
    end)
  end

  defp assert_vector(vector) do
    {steps, request} = walk(vector)
    assert steps == vector
    request
  end

  test "a candidate is admitted before the deadline and refused at it" do
    assert_vector(@to_admission ++ [{{:admission_clock, @deadline_us - 1}, [:validate_params]}])

    request =
      assert_vector(
        @to_admission ++ [{{:admission_clock, @deadline_us}, [{:bounded, :deadline_exhausted}]}]
      )

    assert request.terminal_reason == nil and Request.ended?(request)

    assert_vector(
      @to_admission ++ [{{:admission_clock, @deadline_us + 1}, [{:bounded, :deadline_exhausted}]}]
    )
  end

  test "the walk admits at most the candidate budget" do
    admitted =
      for _n <- 1..Budget.max_candidate_admissions() do
        [
          {{:admission_clock, 0}, [:validate_params]},
          {{:params, {:rejected, :observed}}, [:pass_over]},
          {{:next, :ok}, [:pop]},
          {{:popped, :cursor}, [:admit_candidate]}
        ]
      end

    request =
      assert_vector(
        @to_admission ++
          List.flatten(admitted) ++
          [{{:admission_clock, 0}, [{:bounded, :candidate_budget_exhausted}]}]
      )

    assert Request.ended?(request) and request.recovering == false
  end

  test "preparation refuses or closes before any candidate" do
    for {vector, ending} <- [
          {[{{:method, :disallowed}, [:refuse_method]}], :refuse_method},
          {Enum.take(@prepared, 3) ++ [{{:payload, :invalid}, [:refuse_payload]}],
           :refuse_payload},
          {Enum.take(@prepared, 2) ++
             [{{:route_captured, :caller_abandoned}, [{:close, :caller_abandoned}]}], :closed},
          {Enum.take(@prepared, 2) ++
             [{{:route_captured, :deadline_exhausted}, [{:bounded, :deadline_exhausted}]}],
           :bounded},
          {Enum.take(@prepared, 3) ++
             [{{:payload, :ok, :deadline_exhausted}, [{:bounded, :deadline_exhausted}]}],
           :bounded},
          {Enum.take(@prepared, 6) ++ [{{:local, :served, :ok}, [:serve_local]}], :served},
          {Enum.take(@prepared, 6) ++ [{{:local, :error}, [:return_local_error]}], :local_error},
          {Enum.take(@prepared, 6) ++
             [{{:local, :closed, :caller_abandoned}, [{:close, :caller_abandoned}]}], :closed},
          {Enum.take(@prepared, 6) ++
             [{{:local, :served, :deadline_exhausted}, [{:bounded, :deadline_exhausted}]}],
           :bounded},
          {Enum.take(@prepared, 6) ++
             [{{:local, :continue, :caller_abandoned}, [{:close, :caller_abandoned}]}], :closed}
        ] do
      request = assert_vector(vector)
      assert Request.ended?(request), inspect(ending)
      assert request.recovering == false
    end
  end

  test "a pinned provider the captured route cannot reach is refused with its reason" do
    for {scope, refusal} <- [
          {{:only_route, :outside}, :outside_route},
          {{:only_route, :member}, :not_found},
          {{:shared_route, :reserved}, :reserved},
          {{:shared_route, :open}, :not_found},
          {:uncaptured, :not_found}
        ] do
      request =
        assert_vector(
          Enum.take(@prepared, 4) ++ [{{:override, :missing, scope}, [{:refuse_pin, refusal}]}]
        )

      assert Request.ended?(request)
    end

    request =
      assert_vector(Enum.take(@prepared, 4) ++ [{{:override, :ok, :pinned}, [:check_declared]}])

    assert request.pin == :pinned
  end

  test "an empty or closed selection ends the walk" do
    for {selected, commands} <- [
          {{:selected, :none, :ok}, [:no_channels]},
          {{:selected, :some, :caller_abandoned}, [{:close, :caller_abandoned}]},
          {{:selected, :none, :caller_abandoned}, [{:close, :caller_abandoned}]},
          {{:selected, :some, :deadline_exhausted}, [{:selection_bounded, :some}]},
          {{:selected, :none, :deadline_exhausted}, [{:selection_bounded, :none}]}
        ] do
      assert Request.ended?(assert_vector(@prepared ++ [{selected, commands}]))
    end
  end

  test "a selection the routing change made stale ends for that reason" do
    for {openness, commands} <- [
          {:ok, [:no_channels]},
          {:caller_abandoned, [{:close, :caller_abandoned}]},
          {:deadline_exhausted, [{:selection_bounded, :none}]}
        ] do
      request = assert_vector(@prepared ++ [{{:selected, :stale, openness}, commands}])
      assert request.terminal_reason == :routing_configuration_changed
    end
  end

  test "an observation that answers another command is refused with what was awaited" do
    {_steps, request} = walk(@prepared)

    for observation <- [{:admission_clock, 0}, {:local, :continue, :ok}, {:original_held, true}] do
      assert catch_error(Request.step(request, observation)) ==
               {:unanswered, :select, observation}
    end

    {_steps, request} = walk(Enum.take(@prepared, 1))

    assert catch_error(Request.step(request, {:original_held, true})) ==
             {:unanswered, :initialize_head, {:original_held, true}}
  end

  test "a clock read is answered only by a clock read for its purpose" do
    waiting = %{request() | awaiting: {:read_clock, :claim}}

    for observation <- [{:clock, :recovery, 5}, {:params, :ok}, {:admission_clock, 5}] do
      assert catch_error(Request.step(waiting, observation)) ==
               {:unanswered, {:read_clock, :claim}, observation}
    end
  end

  test "a request has ended once its last command waits on nothing" do
    refute Request.ended?(request())
    refute Request.ended?(%{request() | awaiting: {:read_clock, :recovery}})
    refute Request.ended?(%{request() | awaiting: {:fallback, :exhaust}})
    assert Request.ended?(%{request() | awaiting: :refuse_method})
    assert Request.ended?(%{request() | awaiting: {:bounded, :deadline_exhausted}})
  end
end
