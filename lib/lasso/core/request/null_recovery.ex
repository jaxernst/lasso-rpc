defmodule Lasso.RPC.NullRecovery do
  @moduledoc """
  One extra send for a client's missing numeric block, authorized only by
  fresh evidence of N on another physical instance in the current phase scope.
  The original answer and provenance survive an unavailable or failed alternate.
  """

  alias Lasso.JSONRPC.Error
  alias Lasso.RPC.{Channel, MissingBlock}
  alias Lasso.RPC.Response.Success
  alias Lasso.RPC.Selection.HeadSuitability
  alias LassoCore.Recovery

  defmodule State do
    @moduledoc "The original missing answer held while its alternate is sent."

    @enforce_keys [:height, :original, :original_channel, :original_fact]
    defstruct @enforce_keys ++ [:caller_guard]

    @type t :: %__MODULE__{
            height: non_neg_integer(),
            original: Success.t() | Error.t(),
            original_channel: Channel.t(),
            original_fact: term(),
            caller_guard: Lasso.Core.Request.ExecutionScope.CallerGuard.t() | nil
          }
  end

  @doc "Assesses the current scope snapshot without projecting a future height."
  @spec assess(map(), Channel.t(), term(), HeadSuitability.t() | nil) ::
          :ordinary | {:declined, atom()} | {:recover, non_neg_integer(), MapSet.t()}
  def assess(ctx, %Channel{} = channel, result, head) do
    case MissingBlock.recovery(&Recovery.assess/1, %{}, ctx, answer(result), head, channel) do
      {:recover, height, routes} -> {:recover, height, MapSet.new(routes)}
      other -> other
    end
  end

  @doc "The method-specific missing-answer predicate."
  @spec missing?(map(), term(), HeadSuitability.t() | nil, Channel.t()) :: boolean()
  def missing?(ctx, result, head, channel),
    do: MissingBlock.recovery(&Recovery.missing/1, %{}, ctx, answer(result), head, channel)

  defp answer(%Success{} = result), do: {:ok, result}
  defp answer(result), do: {:error, result}

  @doc "Whether the held error still owns its response bytes during retry setup."
  @spec holds_original?(map(), term()) :: boolean()
  def holds_original?(%{null_recovery: %State{original: %Error{} = original}}, error),
    do: original == error

  def holds_original?(_ctx, _error), do: false

  @doc "Reports a recovery decision over the original missing answer."
  @spec decision(map(), atom()) :: :ok
  def decision(ctx, result), do: MissingBlock.decision(ctx, result)
end
