defmodule Lasso.Fleet.SendDrain do
  @moduledoc false

  alias Lasso.Providers.Catalog

  # Register before checking the catalog. After the pointer swap, an old
  # attachment either has an observable sender or fails that sender's check.
  @spec request(Lasso.RPC.Channel.t(), (-> term())) :: term()
  def request(%{instance_id: nil}, send_request), do: send_request.()

  def request(channel, send_request) do
    %{profile: profile, chain_id: chain, provider_id: provider, instance_id: instance} = channel
    key = {profile, chain, provider, instance}
    {:ok, _} = Registry.register(__MODULE__, key, nil)

    try do
      if Catalog.lookup_instance_id(profile, chain, provider) == instance do
        send_request.()
      else
        {:error, :provider_not_found, 0}
      end
    after
      Registry.unregister(__MODULE__, key)
    end
  end

  @spec await([{String.t(), pos_integer(), String.t(), String.t()}], integer()) ::
          :ok | {:error, :timeout}
  def await(keys, deadline) do
    monitors =
      for key <- keys, {pid, _} <- Registry.lookup(__MODULE__, key), uniq: true do
        pid
      end
      |> Enum.map(&Process.monitor/1)

    try do
      Enum.reduce_while(monitors, :ok, fn ref, :ok ->
        receive do
          {:DOWN, ^ref, :process, _, _} -> {:cont, :ok}
        after
          max(deadline - System.monotonic_time(:millisecond), 0) -> {:halt, {:error, :timeout}}
        end
      end)
    after
      Enum.each(monitors, &Process.demonitor(&1, [:flush]))
    end
  end
end
