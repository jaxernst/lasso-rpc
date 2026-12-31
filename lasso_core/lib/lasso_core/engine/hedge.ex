defmodule LassoCore.Engine.Hedge do
  @moduledoc """
  Where a request's hedge goes, and what its result leaves its route.

  A target's facts are the shell's view of one untried candidate, in the walk's order. `head` is
  the lowest known head that may answer: the first route's own for a read of the latest block, the
  highest block of a numbered log search or block receipts, `:any` for any other numbered read,
  and `:unknown` when no known head shows that the answer would be right, which no target meets.
  An eth_getLogs target needs a known span that covers the range.
  """

  alias LassoCore.{Budget, Request}
  alias LassoCore.Request.Recovery

  @type facts :: %{
          enabled: boolean(),
          resting: boolean(),
          circuit: atom(),
          serves: boolean(),
          head: non_neg_integer() | nil,
          span: Request.hedge_span()
        }

  @spec target([{candidate, facts()}], non_neg_integer() | :any | :unknown) ::
          {:ok, candidate} | :none
        when candidate: term()
  def target(candidates, head) do
    case :lists.search(fn {_candidate, facts} -> fits?(facts, head) end, candidates) do
      {:value, {candidate, _facts}} -> {:ok, candidate}
      false -> :none
    end
  end

  defp fits?(%{enabled: true, serves: true, resting: false, circuit: :closed} = facts, needed) do
    %{head: head, span: span} = facts
    at_head?(head, needed) and Request.hedge_within_span?(span)
  end

  defp fits?(_facts, _needed), do: false

  defp at_head?(_known, :any), do: true
  defp at_head?(known, needed), do: is_integer(known) and is_integer(needed) and known >= needed

  @doc """
  What becomes of an ended hedge. `:ask_again` drops it and leaves its route an ordinary turn:
  the request never reached it, or it hung, lacked the block or was rate limited and no other
  provider is ready, which `alternative` tells: for a null that head evidence contradicts, no
  other provider that has the block. Otherwise the hedge was its route's turn, and
  `:keep` holds the result for the walk to take.

  A null is never kept, because the route may have the block by its turn. When head evidence
  shows that other routes have it, `{:spent, routes}` drops the null and the turn, and the walk
  asks only those next. Without that evidence the walk would have asked nobody else, so the
  route is asked again.
  """
  @spec ended(term()) :: :ask_again | {:spent, [Budget.endpoint_key()]} | :keep
  def ended({:predispatch, _, _, _}), do: :ask_again
  def ended({:failure, _, _, _, %{budget_effect: :release}}), do: :ask_again

  def ended({:failure, _, category, _, %{alternative: false}})
      when category in [:timeout, :block_not_available, :rate_limit],
      do: :ask_again

  def ended({:missing_block, _, answer, evidence, %{alternative: alternative}}) do
    case Recovery.assess_answer(answer, evidence) do
      {:recover, _height, routes} when alternative -> {:spent, routes}
      :ordinary when answer != {:success, :null} -> :keep
      _asked_again -> :ask_again
    end
  end

  def ended(_result), do: :keep
end
