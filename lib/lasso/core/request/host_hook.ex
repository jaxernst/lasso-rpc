defmodule Lasso.RPC.HostHook do
  @moduledoc false
  require Logger

  def run(callback, event, metadata, warning, fallback) do
    started = System.monotonic_time()

    {result, status} =
      try do
        {callback.(), :ok}
      rescue
        _ -> {fallback, fail(event, metadata, warning, :error)}
      catch
        kind, _ -> {fallback, fail(event, metadata, warning, kind)}
      end

    :telemetry.execute(
      event,
      %{duration: System.monotonic_time() - started},
      Map.put(metadata, :result, status)
    )

    result
  end

  defp fail(event, metadata, warning, kind) do
    Logger.warning(warning, error_kind: kind)
    :telemetry.execute(event ++ [:failure], %{count: 1}, Map.put(metadata, :kind, kind))
    :error
  end
end
