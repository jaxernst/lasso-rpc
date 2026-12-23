defmodule Lasso.Providers.ChainIdentity do
  @moduledoc """
  Observed HTTP chain identity, scoped to a physical endpoint.

  Published catalog generation fences probe writes; rejection survives unrelated
  configuration changes until a matching probe or physical endpoint teardown.

  Unknown identity preserves normal admission. A readable `eth_chainId` answer naming
  another chain rejects admission on both transports until a later matching probe, since
  the HTTP and WebSocket routes share one instance id. A WebSocket route on a separate
  address that serves the right chain is refused too: a refusal is safer than a wrong
  answer. Malformed answers, transport failures and JSON-RPC errors cannot establish or
  clear identity.
  """

  alias Lasso.Providers.Catalog

  @table :lasso_instance_state

  @type observation :: %{
          instance_id: String.t(),
          generation: non_neg_integer(),
          sequence: pos_integer()
        }

  @spec validate(term(), pos_integer()) :: :ok | {:wrong_chain, String.t()} | {:error, String.t()}
  def validate("0x" <> digits, expected_chain_id)
      when is_integer(expected_chain_id) do
    if Regex.match?(~r/\A(?:0|[1-9a-fA-F][0-9a-fA-F]*)\z/, digits) do
      case String.to_integer(digits, 16) do
        ^expected_chain_id -> :ok
        actual -> {:wrong_chain, "wrong chain_id: got #{actual}, expected #{expected_chain_id}"}
      end
    else
      {:error, "invalid chain_id response"}
    end
  end

  def validate(_, _), do: {:error, "invalid chain_id response"}

  @spec capture(String.t(), Catalog.snapshot()) :: observation()
  def capture(instance_id, %{generation: generation}) do
    %{
      instance_id: instance_id,
      generation: generation,
      sequence: System.unique_integer([:positive, :monotonic])
    }
  end

  @spec record(observation(), :verified | :rejected) :: :ok
  def record(%{instance_id: id, generation: generation, sequence: sequence}, status)
      when status in [:verified, :rejected] do
    if Catalog.active_generation() == generation do
      key = {:chain_identity, id, :http}
      row = {key, generation, sequence, status}

      unless :ets.insert_new(@table, row) do
        :ets.select_replace(@table, [
          {{key, :"$1", :"$2", :_},
           [
             {:orelse, {:<, :"$1", generation},
              {:andalso, {:==, :"$1", generation}, {:<, :"$2", sequence}}}
           ], [{:const, row}]}
        ])
      end
    end

    :ok
  end

  @spec check(String.t(), :http | :ws) ::
          :ok | {:error, :chain_identity_rejected}
  def check(instance_id, transport) when transport in [:http, :ws] do
    case :ets.lookup(@table, {:chain_identity, instance_id, :http}) do
      [{_, _, _, :rejected}] -> {:error, :chain_identity_rejected}
      _ -> :ok
    end
  end

  @doc "The sequence of the probe behind the latest HTTP identity verdict, or 0 without one."
  @spec verdict_sequence(String.t()) :: non_neg_integer()
  def verdict_sequence(instance_id) do
    case :ets.lookup(@table, {:chain_identity, instance_id, :http}) do
      [{_key, _generation, sequence, _status}] -> sequence
      [] -> 0
    end
  end
end
