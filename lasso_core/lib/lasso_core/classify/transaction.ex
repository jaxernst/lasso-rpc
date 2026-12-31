defmodule LassoCore.Classify.Transaction do
  @moduledoc """
  Stop or fail over an identical signed transaction. Wording never proves success.

  The stop list covers rejections that another upstream would repeat for the
  same signed bytes. Nonce-too-high stops, and every unlisted rejection fails
  over, regardless of the client's validation order or JSON-RPC code. A hash
  lookup after the final rejection, not this list, decides whether the
  transaction was accepted.
  """

  alias LassoCore.Classify

  # Wording is drawn from execution client sources and captured gateway rewrites.
  @rules [
    # geth, reth, Erigon, Nethermind and Besu.
    {:already_known, :stop, ["already known", "existing txn with same hash"]},
    # Includes the Arbitrum Nitro sequencer and Besu -32001.
    {:nonce_low, :stop, ["nonce too low", "nonce is too low", "nonce has already been used"]},
    {:nonce_high, :stop, ["nonce too high"]},
    # Balance-before-nonce clients still get the evidence lookup.
    {:insufficient_funds, :stop,
     [
       "insufficient funds",
       "insufficient balance for transfer",
       "upfront gas cost exceeds account balance"
     ]},
    # All execution client families.
    {:intrinsic_gas, :stop,
     [
       "intrinsic gas too low",
       "intrinsicgas",
       "intrinsic gas exceeds gas limit",
       "floor data gas",
       "gas below floor data cost"
     ]},
    # Nethermind's enum and Besu's fixed message included.
    {:tip_above_cap, :stop,
     [
       "max priority fee per gas higher than max fee per gas",
       "max priority fee per gas exceeds max fee per gas",
       "invalidmaxpriorityfeepergas"
     ]},
    # Arbitrum Nitro prechecker and sequencer.
    {:fee_cap, :stop,
     ["max fee per gas less than block base fee", "fee cap less than block base fee"]},
    # All execution client families.
    {:invalid_sender, :stop,
     [
       "invalid sender",
       "invalid chain id",
       "tx for different chain",
       "wrong chainid",
       "invalidtxchainid",
       "invalid transaction signature",
       "invalidtxsignature",
       "invalid signature",
       "failed to recover sender",
       "invalid transaction v, r, s values"
     ]},
    # Client RLP errors and gateway rewrites; Besu's misleading block wording is
    # an RLP rejection.
    {:malformed_rlp, :stop,
     [
       "rlp:",
       "typed transaction too short",
       "failed to decode signed transaction",
       "empty transaction data",
       "invalid rlp",
       "short input",
       "trailing bytes",
       "input too short",
       "unmarshal transaction failed",
       "reading transaction object failed",
       "long list prefix used for short list",
       "invalid block param (block not found)"
     ]},
    # Includes unknown-type decoder variants.
    {:unsupported_type, :stop,
     [
       "transaction type not supported",
       "unsupported transaction type",
       "invalid transaction type",
       "unknown transaction type",
       "typed transaction has unknown type",
       "unexpected tx type",
       "fork supporting this transaction type is not activated"
     ]},
    # Includes Besu's -32005 collision.
    {:block_gas_limit, :stop,
     [
       "exceeds block gas limit",
       "gas limit exceeds block gas limit",
       "gas limit is too high",
       "transaction gas limit too high",
       "gas limit too high",
       "transaction gas limit cap exceeded",
       "txgaslimitcapexceeded",
       "gas limit reached"
     ]},
    # Replacement precedes bare underpriced.
    {:replacement_underpriced, :failover,
     ["replacement transaction underpriced", "could not replace existing tx"]},
    {:underpriced, :failover,
     [
       "underpriced",
       "transaction gas price below minimum",
       "priority fee below minimum",
       "gas price below configured minimum gas price",
       "fee too low"
     ]},
    # Account slot, subpool and delegation limits.
    {:pool_capacity, :failover,
     [
       "txpool is full",
       "sub-pool is full",
       "blobs limit in txpool is full",
       "spammer",
       "account limit exceeded",
       "address already reserved",
       "pending transaction type conflict",
       "future transaction tries to replace pending",
       "in-flight transaction limit reached",
       "gapped-nonce tx",
       "gapped-nonce transaction",
       "delegation nonce gap",
       "authority already reserved",
       "delegation authority has pending transaction"
     ]},
    # Managed-provider throughput wording.
    {:capacity, :failover, ["rate limit", "compute units per second", "request rate exceeded"]}
  ]

  @doc """
  The action for a rejection and the rule it matched. A contract's revert is never a capacity
  refusal, whatever its wording or code.
  """
  @spec classify(integer() | nil, binary() | nil, term()) :: {:stop | :failover, atom()}
  def classify(code, message, data \\ nil) do
    message = String.downcase(message || "")

    case rejection(code, message) do
      {:failover, :capacity} = capacity ->
        if Classify.reverted?(code, message, data), do: {:failover, :other}, else: capacity

      rejection ->
        rejection
    end
  end

  defp rejection(code, message) do
    cond do
      Regex.match?(~r/\bknown transaction\b/, message) ->
        {:stop, :already_known}

      rule = matching_rule(message) ->
        {reason, action, _} = rule
        {action, reason}

      Classify.quota_exhausted?(message) ->
        {:failover, :capacity}

      code in [429, -32_005] ->
        {:failover, :capacity}

      true ->
        {:failover, :other}
    end
  end

  @doc "The error category a stop or failover reads as."
  @spec category(:stop | :failover, atom()) :: :deterministic | :quota | :ambiguous
  def category(:stop, _reason), do: :deterministic
  def category(:failover, :capacity), do: :quota
  def category(:failover, _reason), do: :ambiguous

  @doc "A transaction rejection's attempt control properties, without the caller's scope."
  @spec resolution(integer() | nil, binary() | nil, term()) :: map()
  def resolution(code, message, data \\ nil) do
    {action, reason} = classify(code, message, data)
    category = category(action, reason)

    %{
      code: code,
      category: category,
      control_category: category,
      shared_control?: false,
      classification_path: :transaction_outcome,
      baseline_category: category,
      baseline_path: reason,
      retriable?: action == :failover,
      breaker_penalty?: false,
      provider_health_failure?: reason == :capacity
    }
  end

  defp matching_rule(message) do
    case :lists.search(&rule_matches?(message, &1), @rules) do
      {:value, rule} -> rule
      false -> false
    end
  end

  defp rule_matches?(message, {reason, _action, patterns}) do
    :lists.any(&String.contains?(message, &1), patterns) and
      (reason != :insufficient_funds or not provider_account_refusal?(message))
  end

  # A resend of identical signed bytes is safe, so account top-up advice fails
  # over here even though reads keep it terminal.
  defp provider_account_refusal?(message),
    do: Classify.provider_billing?(message) or message =~ ~r/\btop[- ]?up\b/

  @doc "The matched rejection rule, reusing the retained transaction classification."
  @spec reason(map()) :: atom()
  def reason(%{resolution: %{classification_path: :transaction_outcome, baseline_path: reason}}),
    do: reason

  def reason(%{code: code, message: message} = error),
    do: elem(classify(code, message, Map.get(error, :data)), 1)
end
