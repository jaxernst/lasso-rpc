defmodule LassoCore.Request.Confirmation do
  @moduledoc """
  What a raw transaction send that ended in an error tells its caller. A send no upstream
  received gets a hint only. Once an earlier send may have broadcast the transaction, the
  error stands only after every route that may hold it answers that it does not; a lookup that
  cannot answer leaves the send indeterminate rather than rejected.
  """

  @typedoc "Whether a finished send is only hinted, confirmed by lookup, or passed through."
  @type path :: :hint | :confirm | :pass

  @typedoc "What the lookups say about the transaction."
  @type evidence :: :found | :absent | :unknown

  @typedoc """
  A lookup's answer: a returned transaction's lowercased hash, a null result, any other
  answer, or no answer.
  """
  @type answer :: {:hash, String.t()} | :null | :other | :failed

  @typedoc "Where lookups go: a selection for the hash, or these routes in order."
  @type lookup_routes(route) :: :select | {:routes, [route]}

  @doc """
  The path a finished request takes. The result is `:ok` or `{:error, category}`, with
  `:untyped` for an error that carries no category; the method is `:send_raw` for
  `eth_sendRawTransaction`; the safety is `:broadcast` for a raw transaction broadcast; the
  dispatch count is `:none` when no send left; and the route is `:captured` when the send
  captured one. A broadcast that found no provider or was refused by a local limit, such as a
  spent request budget, before reaching an upstream through a captured route, an invalid
  `eth_sendRawTransaction` that reached none and an `eth_sendRawTransaction` that reached none
  through a captured route get a hint; any other failed `eth_sendRawTransaction` is confirmed.
  """
  @spec path(
          :ok | {:error, term()},
          :send_raw | :other,
          :broadcast | :other,
          :none | :some,
          :captured | :uncaptured
        ) :: path()
  def path({:error, category}, _method, :broadcast, :none, :captured)
      when category in [:provider_error, :local_capacity_rejection],
      do: :hint

  def path({:error, :invalid_params}, :send_raw, _safety, :none, _route), do: :hint
  def path({:error, _category}, :send_raw, _safety, :none, :captured), do: :hint
  def path({:error, _category}, :send_raw, _safety, _dispatched, _route), do: :confirm
  def path(_result, _method, _safety, _dispatched, _route), do: :pass

  @doc """
  The earlier sends that may have broadcast the transaction: all of them when any differs from
  the send that answered last, else none.
  """
  @spec broadcasts([route], term()) :: [route] when route: term()
  def broadcasts(possible, terminal) do
    # Routes compare by value, as base's `!=` did.
    case :lists.any(fn send -> send != terminal end, possible) do
      true -> possible
      false -> []
    end
  end

  @doc """
  Where lookups go: the route that answered last, then each possible broadcast, one per
  profile and provider in that order, or a selection when there are none.
  """
  @spec lookup_routes([map()], [map()]) :: lookup_routes(map())
  def lookup_routes(answered, broadcasts) do
    case :lists.uniq(&provider_key/1, answered ++ broadcasts) do
      [] -> :select
      routes -> {:routes, routes}
    end
  end

  @doc "Whether a lookup may ask its route: it needs a route, time left and a live caller."
  @spec lookup(:some | :none, integer(), boolean()) :: :ask | :unknown
  def lookup(:some, remaining_ms, true) when remaining_ms > 0, do: :ask
  def lookup(_presence, _remaining_ms, _caller_alive), do: :unknown

  @doc "What a lookup's answer says about the transaction with `hash`."
  @spec evidence(answer(), String.t()) :: evidence()
  def evidence({:hash, hash}, hash), do: :found
  def evidence({:hash, _returned}, _hash), do: :unknown
  def evidence(:null, _hash), do: :absent
  def evidence(:other, _hash), do: :unknown
  def evidence(:failed, _hash), do: :unknown

  @doc "The evidence before any lookup: unknown with no route to ask, else absent so far."
  @spec initial([term()]) :: evidence()
  def initial([]), do: :unknown
  def initial(_routes), do: :absent

  @doc """
  The evidence after one more lookup: a found transaction ends the lookups, an unknown answer
  makes the evidence unknown, and an absent one leaves it as it was.
  """
  @spec combine(evidence(), evidence()) :: {:halt, :found} | {:cont, evidence()}
  def combine(_evidence, :found), do: {:halt, :found}
  def combine(evidence, :absent), do: {:cont, evidence}
  def combine(_evidence, :unknown), do: {:cont, :unknown}

  @doc """
  The send's outcome: a found transaction succeeds, unknown evidence after a possible
  broadcast is indeterminate, and anything else stands as the rejection.
  """
  @spec verdict(evidence(), [term()]) :: :found | :indeterminate | :rejected
  def verdict(:found, _broadcasts), do: :found
  def verdict(:unknown, [_ | _]), do: :indeterminate
  def verdict(_evidence, _broadcasts), do: :rejected

  @doc """
  Whether a hinted error means no transaction provider was available: the send captured route
  metadata, none was dispatched and the error is a provider error or a local capacity refusal,
  such as a spent request budget.
  """
  @spec unavailable?(:some | :none, :none | :some, term()) :: boolean()
  def unavailable?(:some, :none, category)
      when category in [:provider_error, :local_capacity_rejection],
      do: true

  def unavailable?(_metadata, _dispatched, _category), do: false

  @doc "Whether a hinted error may be resent: an unavailable provider always, else when it says so."
  @spec retryable?(boolean(), term()) :: boolean()
  def retryable?(true, _retriable), do: true
  def retryable?(false, retriable), do: retriable == true

  @doc "Whole seconds to wait for a retry delay in milliseconds, rounded up."
  @spec retry_seconds(non_neg_integer()) :: non_neg_integer()
  def retry_seconds(retry_ms), do: div(retry_ms + 999, 1_000)

  defp provider_key(route), do: {Map.fetch!(route, :profile), Map.fetch!(route, :provider_id)}
end
