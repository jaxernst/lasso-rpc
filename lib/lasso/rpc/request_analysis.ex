defmodule Lasso.RPC.RequestAnalysis do
  @moduledoc """
  Analyzes RPC requests to extract capability requirements.

  Capability analysis runs at selection time for config-based provider
  filtering, keeping parameter parsing out of per-provider adapters. The rules
  are `LassoCore.Analysis`. The historical evidence cutoff is local to request analysis.
  """

  alias LassoCore.Analysis

  @type requirements :: %{
          requires_archival: boolean(),
          historical_resource: Analysis.resource(),
          historical_height: non_neg_integer() | nil,
          block_range: non_neg_integer() | nil,
          address_count: non_neg_integer() | nil
        }

  @doc """
  Analyze request and return capability requirements.

  ## Options

    * `:consensus_height` - Fresh reference height for age calculation. Unknown age
      does not establish an archival requirement for numeric selectors. EIP-1898
      state selectors by hash require an archival provider because their age cannot
      be established before dispatch.
    * `:historical_evidence_cutoff` - Blocks older than this require archival (default: 128)
  """
  @spec analyze(String.t(), list() | map(), keyword()) :: requirements()
  def analyze(method, params, opts \\ []) do
    head =
      case Keyword.get(opts, :consensus_height) do
        nil -> :none
        height -> {:some, height}
      end

    threshold =
      Keyword.get(opts, :historical_evidence_cutoff, 128)

    Analysis.analyze(method, params, head, threshold)
  end
end
