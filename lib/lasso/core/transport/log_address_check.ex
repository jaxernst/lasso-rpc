defmodule Lasso.Core.Transport.LogAddressCheck do
  @moduledoc """
  Checks a successful `eth_getLogs` reply against the address filter its attempt sent, before
  the attempt accepts it.

  One streaming decode of the reply keeps only the `address` readings of each log in the
  top-level `result` array, so a large reply leaves no decoded copy. `LassoCore.LogAddress`
  decides what each address means. A foreign log turns the reply into an invalid response,
  which releases its lease and fails over like any other invalid answer. A reply the pass
  cannot verify is kept and reported through telemetry.
  """

  alias Lasso.RPC.Response
  alias LassoCore.LogAddress

  @event [:lasso, :upstream, :log_address_check]

  @doc """
  Turns a validated success whose logs leave the filter into an invalid response. Any other
  validation passes through unchanged.
  """
  @spec check(term(), LogAddress.filter(), map()) :: term()
  def check({:ok, %Response.Success{} = success} = validation, {:only, _} = filter, metadata) do
    case verdict(success, filter) do
      :clean ->
        validation

      :unverified ->
        emit(:unverified, metadata)
        validation

      :foreign ->
        emit(:foreign, metadata)
        {:invalid, :log_address_mismatch}
    end
  end

  def check({:ok, %Response.Success{}} = validation, :unchecked, metadata) do
    emit(:unverified, metadata)
    validation
  end

  def check(validation, _filter, _metadata), do: validation

  @doc """
  The verdict on the logs of a validated success: `:clean`, `:foreign` or `:unverified`.
  """
  @spec verdict(Response.Success.t(), LogAddress.filter()) :: LogAddress.verdict()
  def verdict(%Response.Success{raw_bytes: bytes}, filter) do
    case :json.decode(bytes, :root, decoders(filter)) do
      {{:root, verdict}, _acc, _rest} -> verdict
      _other -> :unverified
    end
  rescue
    _error -> :unverified
  catch
    _kind, _reason -> :unverified
  end

  defp decoders(filter) do
    %{
      object_start: &object_start/1,
      object_push: &object_push(&1, &2, &3, filter),
      object_finish: &object_finish/2,
      array_start: &array_start/1,
      array_push: &array_push/2,
      array_finish: &array_finish/2,
      string: &Function.identity/1,
      integer: &skip/1,
      float: &skip/1,
      null: nil
    }
  end

  # The root object keeps the verdict on its `result`, each top-level array folds its
  # elements, and each object directly inside one keeps the readings of its `address` keys.
  # Strings stay sub-binaries of the reply and every other value folds to `:skip`.
  defp object_start(:root), do: {:root, :unverified}
  defp object_start({:logs, _verdict}), do: {:log, []}
  defp object_start(_parent), do: :skip

  defp object_push("result", {:logs, verdict}, {:root, _verdict}, _filter), do: {:root, verdict}
  defp object_push("result", _value, {:root, _verdict}, _filter), do: {:root, :unverified}

  defp object_push("address", address, {:log, readings}, filter),
    do: {:log, [LogAddress.log(filter, address) | readings]}

  defp object_push(_key, _value, acc, _filter), do: acc

  defp object_finish({:root, verdict}, old), do: {{:root, verdict}, old}
  defp object_finish({:log, []}, old), do: {{:log, [:unreadable]}, old}
  defp object_finish({:log, readings}, old), do: {{:log, readings}, old}
  defp object_finish(:skip, old), do: {:skip, old}

  defp array_start({:root, _verdict}), do: {:logs, :clean}
  defp array_start(_parent), do: :skip

  defp array_push({:log, readings}, {:logs, verdict}),
    do: {:logs, :lists.foldl(&LogAddress.fold(&2, &1), verdict, readings)}

  defp array_push(_value, {:logs, verdict}), do: {:logs, LogAddress.fold(verdict, :unreadable)}
  defp array_push(_value, acc), do: acc

  defp array_finish({:logs, verdict}, old), do: {{:logs, verdict}, old}
  defp array_finish(:skip, old), do: {:skip, old}

  defp skip(_token), do: :skip

  defp emit(outcome, metadata),
    do: :telemetry.execute(@event, %{count: 1}, Map.put(metadata, :outcome, outcome))
end
