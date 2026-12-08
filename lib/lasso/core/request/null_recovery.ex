defmodule Lasso.RPC.NullRecovery do
  @moduledoc """
  One extra send for a client's missing numeric block, authorized only by
  fresh evidence of N on another physical instance in the current phase scope.
  The original answer and provenance survive an unavailable or failed alternate.
  """

  alias Lasso.RPC.{Channel, MissingBlock}
  alias Lasso.RPC.RequestPipeline, as: Shell
  alias Lasso.RPC.Response.Success

  defmodule State do
    @moduledoc "The original missing answer held while its alternate is sent."

    @enforce_keys [:original, :original_channel, :original_fact]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            original: Success.t(),
            original_channel: Channel.t(),
            original_fact: term()
          }
  end

  @doc "Reports a recovery decision over the original missing answer."
  @spec decision(map(), atom()) :: :ok
  def decision(ctx, result), do: MissingBlock.decision(ctx, result)

  @doc "Serves the held original after its alternate, unless the caller has left."
  def restore(:caller_gone, walk), do: abandon(walk)

  def restore(result, walk) do
    :ok = decision(walk.ctx, result)
    walk = Shell.effect({:retire_error, :null_recovery_discarded}, walk)
    if caller_gone?(walk), do: abandon(walk), else: Shell.finish(:serve_original, walk)
  end

  @doc "Writes a declined recovery, then serves the answer only if its caller outlived the write."
  def decline(result, walk) do
    :ok = decision(walk.ctx, result)

    if caller_gone?(walk) do
      walk = Shell.effect({:release_answer, :qualified, :caller_abandoned}, walk)
      Shell.finish({:stop, :caller_abandoned}, walk)
    else
      Shell.finish(:serve_success, walk)
    end
  end

  defp caller_gone?(walk),
    do: Shell.caller_and_deadline(walk.ctx, walk.guard) == :caller_abandoned

  defp abandon(walk) do
    walk = Shell.effect({:release_answer, :held, :caller_abandoned}, walk)
    Shell.finish({:stop, :caller_abandoned}, walk)
  end
end
