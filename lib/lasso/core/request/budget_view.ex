defmodule Lasso.RPC.BudgetView do
  @moduledoc """
  Converts between an `ExecutionEnvelope`, which keeps absolute monotonic times and its
  dispatched channels as a `MapSet`, and the `LassoCore.Budget` it holds, which counts times
  from the request's start and keeps the channels as a list.
  """

  alias Lasso.RPC.ExecutionEnvelope
  alias LassoCore.Budget

  @doc "The budget the envelope holds, counted from its start."
  @spec budget(ExecutionEnvelope.t()) :: Budget.t()
  def budget(%ExecutionEnvelope{started_at_us: started_at_us} = envelope) do
    envelope
    |> Map.from_struct()
    |> Map.drop([:request_id, :started_at_us])
    |> Map.update!(:deadline_us, &(&1 - started_at_us))
    |> Map.update!(:dispatched_channels, &MapSet.to_list/1)
  end

  @doc "The envelope for request `request_id`'s budget, counted from `started_at_us`."
  @spec envelope(String.t(), integer(), Budget.t()) :: ExecutionEnvelope.t()
  def envelope(request_id, started_at_us, budget),
    do: struct!(ExecutionEnvelope, absolute(budget, request_id, started_at_us))

  @doc "The envelope with `budget` in place of the one it holds."
  @spec put_budget(ExecutionEnvelope.t(), Budget.t()) :: ExecutionEnvelope.t()
  def put_budget(%ExecutionEnvelope{} = envelope, budget),
    do: struct!(envelope, absolute(budget, envelope.request_id, envelope.started_at_us))

  defp absolute(budget, request_id, started_at_us) do
    Map.merge(budget, %{
      request_id: request_id,
      started_at_us: started_at_us,
      deadline_us: started_at_us + budget.deadline_us,
      dispatched_channels: MapSet.new(budget.dispatched_channels)
    })
  end
end
