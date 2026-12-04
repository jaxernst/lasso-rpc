defmodule LassoCore.Hedge do
  @moduledoc """
  The stale hedge's two decisions. On the client path, a finished read decides whether it may
  claim a hedge window for the stale route its ranking left. Detached, a hedge whose route is
  found decides whether that route takes the send; a hedge that is not sent, or whose send never
  reaches an upstream, hands the window back.
  """

  @typedoc "A logs read's range ends, each a block number, `:latest` or `:unbounded`; `:any` for other reads."
  @type range :: {term(), term()} | :any

  @typedoc """
  A logs hedge's span on its route: the route's span limit and each end of the range resolved
  against its head; `:any` for other reads.
  """
  @type span ::
          {{:some, non_neg_integer()} | :none, {:ok, integer()} | :error,
           {:ok, integer()} | :error}
          | :any

  @doc """
  Whether a finished read may claim the hedge window: a client read, replay safe, in the basic,
  state, logs or transaction family, that did not try the route, whose route declares no request
  budget, and whose logs range can be bounded. The claim itself is the shell's to take.
  """
  @spec claim?(:client | :system, atom(), atom(), boolean(), boolean(), range()) :: boolean()
  def claim?(:client, :replay_safe, family, false, false, range),
    do: hedged?(family) and bounded_range?(range)

  def claim?(_origin, _safety, _family, _attempted, _small_budget, _range), do: false

  @doc """
  Whether a hedge's found route takes the send: the route supports the method, a logs read's
  range runs forward within a known span, and the parameters are valid.
  """
  @spec send?(boolean(), span(), boolean()) :: boolean()
  def send?(true, :any, params_valid), do: params_valid

  def send?(true, {{:some, limit}, {:ok, from}, {:ok, to}}, params_valid),
    do: to >= from and limit >= to - from and params_valid

  def send?(_supported, _span, _params_valid), do: false

  # `latest` is resolved against the head once the hedge runs; a range of two block numbers
  # must run forward.
  defp bounded_range?(:any), do: true
  defp bounded_range?({:unbounded, _to}), do: false
  defp bounded_range?({_from, :unbounded}), do: false
  defp bounded_range?({:latest, _to}), do: true
  defp bounded_range?({_from, :latest}), do: true
  defp bounded_range?({from, to}), do: to >= from

  defp hedged?(:basic), do: true
  defp hedged?(:state), do: true
  defp hedged?(:logs), do: true
  defp hedged?(:transaction), do: true
  defp hedged?(_family), do: false
end
