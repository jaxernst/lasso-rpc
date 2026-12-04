defmodule LassoCore.Leases do
  @moduledoc """
  The capacity leases one request owns and how each leaves it. A lease is an opaque token the
  shell compares only for equality. The request holds a lease from the moment an answer that
  carries it reaches the request, however many of its slots refer to that answer.

  Each lease the request knows has one disposition: held, released, or handed off to the caller
  with the request's answer. A lease leaves once: its first discard releases it with the reason
  of that path, and a lease already released or handed off yields no release. The finish hands
  off the answer's lease and releases nothing; the request's paths dispose of every other lease
  before it. A finished request changes no more.
  """

  @type token :: term()
  @type lease :: {:some, token()} | :none
  @type command :: {:release, token(), atom()}
  @type disposition :: :held | :released | :handed_off

  @type t :: %{leases: %{optional(token()) => disposition()}, finished: boolean()}

  @doc "A request that holds no lease."
  @spec new() :: t()
  def new, do: %{leases: %{}, finished: false}

  @doc """
  Holds a lease that reached the request. A lease it already knows, and any lease once it has
  finished, leaves it as it is.
  """
  @spec hold(t(), lease()) :: t()
  def hold(ledger, :none), do: ledger

  def hold(%{finished: true} = ledger, _lease), do: ledger

  def hold(%{leases: leases} = ledger, {:some, token}) do
    case leases do
      %{^token => _disposition} -> ledger
      _unknown -> %{ledger | leases: Map.put(leases, token, :held)}
    end
  end

  @doc "Discards a lease with the reason of the path that discarded it, releasing it once."
  @spec release(t(), lease(), atom()) :: {t(), [command()]}
  def release(ledger, :none, _reason), do: {ledger, []}

  def release(%{finished: true} = ledger, lease, reason),
    do: {ledger, late(ledger, lease, reason)}

  def release(%{leases: leases} = ledger, {:some, token}, reason) do
    case gone?(leases, token) do
      true ->
        {ledger, []}

      false ->
        {%{ledger | leases: Map.put(leases, token, :released)}, [{:release, token, reason}]}
    end
  end

  @doc """
  Discards a lease another answer replaced, unless the replacing answer carries that same lease.
  """
  @spec replace(t(), lease(), lease(), atom()) :: {t(), [command()]}
  def replace(ledger, lease, lease, _reason), do: {ledger, []}
  def replace(ledger, lease, _answer, reason), do: release(ledger, lease, reason)

  @doc """
  Finishes the request: the answer's lease leaves with the answer. A lease still held stays
  held and unreleased.
  """
  @spec finish(t(), lease()) :: t()
  def finish(%{finished: true} = ledger, _answer), do: ledger
  def finish(ledger, answer), do: %{hand_off(ledger, answer) | finished: true}

  @doc """
  What a finished request does with a lease that reaches it: nothing for a lease it released or
  handed off, one release for any other.
  """
  @spec late(t(), lease(), atom()) :: [command()]
  def late(_ledger, :none, _reason), do: []

  def late(%{leases: leases}, {:some, token}, reason) do
    case gone?(leases, token) do
      true -> []
      false -> [{:release, token, reason}]
    end
  end

  defp hand_off(ledger, :none), do: ledger

  defp hand_off(%{leases: leases} = ledger, {:some, token}) do
    case gone?(leases, token) do
      true -> ledger
      false -> %{ledger | leases: Map.put(leases, token, :handed_off)}
    end
  end

  defp gone?(leases, token), do: Map.get(leases, token, :held) != :held
end
