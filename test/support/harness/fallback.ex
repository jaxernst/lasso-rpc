defmodule Lasso.Test.Harness.Fallback do
  @moduledoc """
  Runs a step in a request's own process just before one of its candidate reads, so the step
  has finished by then however long it takes.
  """
  alias Lasso.Providers.Catalog
  alias Lasso.RPC.Selection.CandidateCursor

  @doc """
  Calls `run`, and runs `step` with the cursor before the tenant's `nth` candidate read for
  `method`. Returns `run`'s result with whether that read found the routes `:current` or
  `:republished`, or `:not_read` if the request never got that far.
  """
  def before_read(%{profile: profile}, method, nth, step, run) do
    owner = self()
    ref = make_ref()
    reads = :atomics.new(1, [])
    :ok = :meck.new(CandidateCursor, [:passthrough])

    try do
      :ok =
        :meck.expect(CandidateCursor, :next_with_evidence, fn cursor ->
          if cursor.plan.profile == profile and cursor.method == method and
               :atomics.add_get(reads, 1, 1) == nth do
            step.(cursor)
            send(owner, {ref, routes(cursor)})
          end

          :meck.passthrough([cursor])
        end)

      result = run.()

      receive do
        {^ref, routes} -> {result, routes}
      after
        0 -> {result, :not_read}
      end
    after
      :meck.unload(CandidateCursor)
    end
  end

  @doc "Waits until the cursor's request is past its deadline."
  def pass_deadline(%{deadline_us: deadline_us}) do
    left_us = deadline_us - System.monotonic_time(:microsecond)
    if left_us > 0, do: Process.sleep(div(left_us, 1_000) + 1)
  end

  defp routes(cursor),
    do: if(Catalog.publication() == cursor.publication, do: :current, else: :republished)
end
