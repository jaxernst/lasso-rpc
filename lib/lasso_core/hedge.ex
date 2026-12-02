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
  state, logs or transaction family, that did not try the route (`:attempted`), and whose claim
  on the window succeeds (`:claim`).
  """
  @spec claim(:client | :system, atom(), atom(), Facts.t()) :: :start | :skip | {:read, atom()}
  def claim(:client, :replay_safe, family, facts) do
    case hedged?(family) do
      true -> untried(facts)
      false -> :skip
    end
  end

  def claim(_origin, _safety, _family, _facts), do: :skip

  @doc """
  Whether a started hedge keeps its window. A route with a declared request budget
  (`:small_budget`) takes no hedge. Otherwise the hedge needs its route (`:target`), the route's
  support for the method (`:supported`), for a logs read a known span (`:logs_limit`) that holds
  the range from `:logs_from` to `:logs_to`, and valid parameters (`:params_valid`). A hedge
  that passes is sent, and keeps the window only when the send reached an upstream
  (`:dispatched`); every other hedge hands the window back.
  """
  @spec run(:logs | :other, Facts.t()) :: :record | :reopen | {:read, atom()}
  def run(method, facts) do
    case Facts.read(facts, :small_budget) do
      {:ok, true} -> :reopen
      {:ok, false} -> targeted(method, facts)
      asked -> asked
    end
  end

  defp untried(facts) do
    case Facts.read(facts, :attempted) do
      {:ok, true} -> :skip
      {:ok, false} -> claimed(facts)
      asked -> asked
    end
  end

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
