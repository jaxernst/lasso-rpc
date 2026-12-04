defmodule Lasso.RPC.NullRecovery do
  @moduledoc """
  One extra send for a client's missing numeric block, authorized only by
  fresh evidence of N on another physical instance in the current phase scope.
  The original answer and provenance survive an unavailable or failed alternate.
  """

  alias Lasso.JSONRPC.Error
  alias Lasso.RPC.{Channel, MissingBlock}
  alias Lasso.RPC.Response.Success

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

  @doc "Whether the held error still owns its response bytes during retry setup."
  @spec holds_original?(map(), term()) :: boolean()
  def holds_original?(%{null_recovery: %State{original: %Error{} = original}}, error),
    do: original == error

  def holds_original?(_ctx, _error), do: false

  @doc "Reports a recovery decision over the original missing answer."
  @spec decision(map(), atom()) :: :ok
  def decision(ctx, result), do: MissingBlock.decision(ctx, result)
end
