defmodule LassoCore.Confirmation do
  @moduledoc """
  What a raw transaction send that ended in an error tells its caller. A send no upstream
  received gets a hint only. Once an earlier send may have broadcast the transaction, the
  error stands only after every route that may hold it answers that it does not; a lookup that
  cannot answer leaves the send indeterminate rather than rejected.
  """

  alias LassoCore.Facts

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
  captured one. A broadcast that reached no upstream through a captured route, an invalid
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
  def path({:error, :provider_error}, _method, :broadcast, :none, :captured), do: :hint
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
    case any_differs?(possible, terminal) do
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
    case distinct_providers(answered ++ broadcasts, []) do
      [] -> :select
      routes -> {:routes, routes}
    end
  end

  @doc """
  Whether a lookup may ask its route: it needs a route, then time left (`:remaining_ms`), then
  a live caller (`:caller_alive`).
  """
  @spec lookup(:some | :none, Facts.t()) :: :ask | :unknown | {:read, atom()}
  def lookup(:none, _facts), do: :unknown

  def lookup(:some, facts) do
    case Facts.read(facts, :remaining_ms) do
      {:ok, remaining_ms} when remaining_ms > 0 -> alive(facts)
      {:ok, _remaining_ms} -> :unknown
      asked -> asked
    end
  end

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
  metadata, none was dispatched and the error is a provider error.
  """
  @spec unavailable?(:some | :none, :none | :some, term()) :: boolean()
  def unavailable?(:some, :none, :provider_error), do: true
  def unavailable?(_metadata, _dispatched, _category), do: false

  @doc "Whether a hinted error may be resent: an unavailable provider always, else when it says so."
  @spec retryable?(boolean(), term()) :: boolean()
  def retryable?(true, _retriable), do: true
  def retryable?(false, retriable), do: retriable == true

  @doc "Whole seconds to wait for a retry delay in milliseconds, rounded up."
  @spec retry_seconds(non_neg_integer()) :: non_neg_integer()
  def retry_seconds(retry_ms), do: div(retry_ms + 999, 1_000)

  defp alive(facts) do
    case Facts.read(facts, :caller_alive) do
      {:ok, true} -> :ask
      {:ok, false} -> :unknown
      asked -> asked
    end
  end

  defp any_differs?([], _terminal), do: false

  defp any_differs?([send | rest], terminal),
    do: differs?(send, terminal) or any_differs?(rest, terminal)

  # Routes compare by value, as base's `!=` did.
  defp differs?(send, terminal), do: send != terminal

  defp distinct_providers([], seen), do: kept(seen, [])

  defp distinct_providers([route | rest], seen) do
    case seen?(provider_key(route), seen) do
      true -> distinct_providers(rest, seen)
      false -> distinct_providers(rest, [{provider_key(route), route} | seen])
    end
  end

  defp kept([], routes), do: routes
  defp kept([{_key, route} | rest], routes), do: kept(rest, [route | routes])

  defp seen?(_key, []), do: false
  defp seen?(key, [{key, _route} | _rest]), do: true
  defp seen?(key, [_entry | rest]), do: seen?(key, rest)

  defp provider_key(route), do: {Map.fetch!(route, :profile), Map.fetch!(route, :provider_id)}
end
