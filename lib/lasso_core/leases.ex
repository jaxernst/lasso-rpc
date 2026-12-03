defmodule LassoCore.Leases do
  @moduledoc """
  The capacity leases one request owns and how each leaves it. A lease is an opaque token the
  shell compares only for equality. The request holds a lease from the moment an answer that
  carries it reaches the request, however many of its slots refer to that answer.

  What is exact is each lease's one effective disposal: released with the reason of the path
  that first discarded it, or handed off to the caller with the request's answer. The commands
  are base's: every discard of a lease the request did not hand off yields a release, so a path
  that discards a lease already released repeats its release, which the lease table ignores,
  except a replacement made through `replace_settled/4` of a lease a claim audit settled as a
  local terminal.
  The finish hands off the answer's lease and releases nothing; the request's paths dispose of
  every other lease before it. A finished request changes no more.
  """

  @type token :: term()
  @type lease :: {:some, token()} | :none
  @type command :: {:release, token(), atom()}

  @type t :: %{
          held: [token()],
          released: [token()],
          settled: [token()],
          handed_off: [token()],
          finished: boolean()
        }

  @doc "A request that holds no lease."
  @spec new() :: t()
  def new, do: %{held: [], released: [], settled: [], handed_off: [], finished: false}

  @doc """
  Holds a lease that reached the request. A lease it already knows, and any lease once it has
  finished, leaves it as it is.
  """
  @spec hold(t(), lease()) :: t()
  def hold(ledger, :none), do: ledger

  def hold(%{finished: true} = ledger, _lease), do: ledger

  def hold(%{held: held} = ledger, {:some, token}) do
    case known?(ledger, token) do
      true -> ledger
      false -> %{ledger | held: held ++ [token]}
    end
  end

  @doc """
  Discards a lease with the reason of the path that discarded it, yielding one release. Only
  the first release of a lease takes it out of the ledger.
  """
  @spec release(t(), lease(), atom()) :: {t(), [command()]}
  def release(ledger, :none, _reason), do: {ledger, []}

  def release(%{finished: true} = ledger, lease, reason),
    do: {ledger, late(ledger, lease, reason)}

  def release(%{held: held, released: released} = ledger, {:some, token}, reason) do
    ledger =
      case :lists.member(token, released) do
        true ->
          ledger

        false ->
          settle(
            %{ledger | held: List.delete(held, token), released: [token | released]},
            token,
            reason
          )
      end

    {ledger, [{:release, token, reason}]}
  end

  @doc """
  Discards a lease another answer replaced, unless the replacing answer carries that same lease.
  """
  @spec replace(t(), lease(), lease(), atom()) :: {t(), [command()]}
  def replace(ledger, lease, lease, _reason), do: {ledger, []}
  def replace(ledger, lease, _answer, reason), do: release(ledger, lease, reason)

  @doc """
  Discards a lease another answer replaced as `replace/4` does, unless a claim audit first
  released it as a local terminal, which then leaves the request with nothing to do.
  """
  @spec replace_settled(t(), lease(), lease(), atom()) :: {t(), [command()]}
  def replace_settled(%{settled: settled} = ledger, {:some, token} = lease, answer, reason) do
    case :lists.member(token, settled) do
      true -> {ledger, []}
      false -> replace(ledger, lease, answer, reason)
    end
  end

  def replace_settled(ledger, lease, answer, reason), do: replace(ledger, lease, answer, reason)

  defp settle(%{settled: settled} = ledger, token, :claim_audit_local_terminal),
    do: %{ledger | settled: [token | settled]}

  defp settle(ledger, _token, _reason), do: ledger

  @doc """
  Finishes the request: the answer's lease leaves with the answer. A lease still held stays
  held and unreleased.
  """
  @spec finish(t(), lease()) :: t()
  def finish(%{finished: true} = ledger, _answer), do: ledger
  def finish(ledger, answer), do: %{hand_off(ledger, answer) | finished: true}

  @doc """
  What a finished request does with a lease that reaches it: nothing for the lease it handed
  off, one release for any other.
  """
  @spec late(t(), lease(), atom()) :: [command()]
  def late(_ledger, :none, _reason), do: []

  def late(%{handed_off: handed_off}, {:some, token}, reason) do
    case :lists.member(token, handed_off) do
      true -> []
      false -> [{:release, token, reason}]
    end
  end

  defp hand_off(ledger, :none), do: ledger

  defp hand_off(%{held: held, handed_off: handed_off} = ledger, {:some, token}) do
    case gone?(ledger, token) do
      true -> ledger
      false -> %{ledger | held: List.delete(held, token), handed_off: [token | handed_off]}
    end
  end

  defp known?(%{held: held} = ledger, token),
    do: :lists.member(token, held) or gone?(ledger, token)

  defp gone?(%{released: released, handed_off: handed_off}, token),
    do: :lists.member(token, released) or :lists.member(token, handed_off)
end
