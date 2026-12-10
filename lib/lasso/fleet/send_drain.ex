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

  @spec await(list(), non_neg_integer()) :: :ok | {:error, :send_drain_timeout}
  def await(removals, timeout_ms) do
    keys =
      Enum.map(removals, fn {{profile, chain, provider}, {instance, _generation}} ->
        {profile, chain, provider, instance}
      end)

    await_keys(keys, System.monotonic_time(:millisecond) + timeout_ms)
  end

  defp await_keys(keys, deadline) do
    pending =
      Enum.filter(keys, fn key ->
        Enum.any?(Registry.lookup(__MODULE__, key), fn {pid, _} -> Process.alive?(pid) end)
      end)

    cond do
      pending == [] ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        {:error, :send_drain_timeout}

      true ->
        Process.sleep(5)
        await_keys(pending, deadline)
    end
  end
end
