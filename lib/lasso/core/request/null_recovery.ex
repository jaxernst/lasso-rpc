defmodule Lasso.RPC.NullRecovery do
  @moduledoc """
  One extra send for a client's missing numeric block, authorized only by
  fresh evidence of N on another physical instance in the current phase scope.
  The original answer and provenance survive an unavailable or failed alternate.
  """

  alias Lasso.RPC.{Channel, MissingBlock}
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
end
