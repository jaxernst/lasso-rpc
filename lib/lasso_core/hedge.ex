defmodule LassoCore.Hedge do
  @moduledoc """
  The stale hedge's two machines. On the client path, a finished read decides whether it claims
  a hedge window for the stale route its ranking left. Detached, the hedge decides whether its
  route takes it, then whether its send keeps the window or hands it back. Each asks for its
  facts as `LassoCore.Facts` describes, in this order and only as the decision reaches them.
  """

  alias LassoCore.Facts

  @doc """
  Whether a finished read claims the hedge window: a client read, replay safe, in the basic,
  state, logs or transaction family, that did not try the route (`:attempted`), whose route
  declares no request budget (`:small_budget`), whose logs range can be bounded (`:range_ends`,
  each end a block number, `:latest` or `:unbounded`), and whose claim on the window succeeds
  (`:claim`). A read its own params or route rule out leaves the window untouched.
  """
  @spec claim(:client | :system, atom(), atom(), :logs | :other, Facts.t()) ::
          :start | :skip | {:read, atom()}
  def claim(:client, :replay_safe, family, method, facts) do
    case hedged?(family) do
      true -> untried(method, facts)
      false -> :skip
    end
  end

  def claim(_origin, _safety, _family, _method, _facts), do: :skip

  @doc """
  Whether a started hedge keeps its window. The hedge needs its route (`:target`), the route's
  support for the method (`:supported`), for a logs read a known span (`:logs_limit`) that holds
  the range from `:logs_from` to `:logs_to`, and valid parameters (`:params_valid`). A hedge
  that passes is sent, and keeps the window only when the send reached an upstream
  (`:dispatched`); every other hedge hands the window back.
  """
  @spec run(:logs | :other, Facts.t()) :: :record | :reopen | {:read, atom()}
  def run(method, facts), do: targeted(method, facts)

  defp untried(method, facts) do
    case Facts.read(facts, :attempted) do
      {:ok, true} -> :skip
      {:ok, false} -> budgeted(method, facts)
      asked -> asked
    end
  end

  defp budgeted(method, facts) do
    case Facts.read(facts, :small_budget) do
      {:ok, true} -> :skip
      {:ok, false} -> bounded(method, facts)
      asked -> asked
    end
  end

  defp bounded(:other, facts), do: claimed(facts)

  defp bounded(:logs, facts) do
    case Facts.read(facts, :range_ends) do
      {:ok, {from, to}} -> claimed_if(bounded_range?(from, to), facts)
      asked -> asked
    end
  end

  defp claimed_if(true, facts), do: claimed(facts)
  defp claimed_if(false, _facts), do: :skip

  # `latest` is resolved against the head once the hedge runs; a range of two block numbers
  # must run forward.
  defp bounded_range?(:unbounded, _to), do: false
  defp bounded_range?(_from, :unbounded), do: false
  defp bounded_range?(:latest, _to), do: true
  defp bounded_range?(_from, :latest), do: true
  defp bounded_range?(from, to), do: to >= from

  defp claimed(facts) do
    case Facts.read(facts, :claim) do
      {:ok, true} -> :start
      {:ok, false} -> :skip
      asked -> asked
    end
  end

  defp targeted(method, facts) do
    case Facts.read(facts, :target) do
      {:ok, {:found, _route}} -> supported(method, facts)
      {:ok, :none} -> :reopen
      asked -> asked
    end
  end

  defp supported(method, facts) do
    case Facts.read(facts, :supported) do
      {:ok, true} -> spanned(method, facts)
      {:ok, false} -> :reopen
      asked -> asked
    end
  end

  defp spanned(:other, facts), do: valid(facts)

  defp spanned(:logs, facts) do
    case Facts.read(facts, :logs_limit) do
      {:ok, {:some, limit}} -> from(limit, facts)
      {:ok, :none} -> :reopen
      asked -> asked
    end
  end

  defp from(limit, facts) do
    case Facts.read(facts, :logs_from) do
      {:ok, {:ok, from}} -> to(from, limit, facts)
      {:ok, :error} -> :reopen
      asked -> asked
    end
  end

  defp to(from, limit, facts) do
    case Facts.read(facts, :logs_to) do
      {:ok, {:ok, to}} -> within(within_span?(from, to, limit), facts)
      {:ok, :error} -> :reopen
      asked -> asked
    end
  end

  defp within(true, facts), do: valid(facts)
  defp within(false, _facts), do: :reopen

  defp valid(facts) do
    case Facts.read(facts, :params_valid) do
      {:ok, true} -> sent(facts)
      {:ok, false} -> :reopen
      asked -> asked
    end
  end

  defp sent(facts) do
    case Facts.read(facts, :dispatched) do
      {:ok, true} -> :record
      {:ok, false} -> :reopen
      asked -> asked
    end
  end

  # A range is held when it runs forward and spans at most the limit.
  defp within_span?(from, to, limit), do: to >= from and limit >= to - from

  defp hedged?(:basic), do: true
  defp hedged?(:state), do: true
  defp hedged?(:logs), do: true
  defp hedged?(:transaction), do: true
  defp hedged?(_family), do: false
end
