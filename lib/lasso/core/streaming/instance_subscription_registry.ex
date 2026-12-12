defmodule Lasso.Core.Streaming.InstanceSubscriptionRegistry do
  @moduledoc """
  Dispatches upstream WebSocket subscription events to registered recipients.

  Uses Elixir's Registry with `:duplicate` keys to allow multiple consumers
  (e.g., multiple UpstreamSubscriptionPools) per subscription.

  Consumers register for a logical instance; entries are keyed by the physical
  socket serving it, `{socket_id, sub_key}`, so one socket reaches every attached
  instance's consumers. Subscription events and invalidations reach each consumer
  addressed to the instance it registered for. Consumer processes are automatically
  unregistered when they exit.
  """

  alias Lasso.Core.Streaming.Ingress
  alias Lasso.Providers.InstanceSupervisor

  @addressed [:instance_subscription_event, :instance_subscription_invalidated]

  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_opts) do
    Registry.child_spec(
      keys: :duplicate,
      name: __MODULE__,
      partitions: System.schedulers_online()
    )
  end

  @spec register_consumer(String.t(), term()) :: :ok | {:error, term()}
  def register_consumer(instance_id, sub_key) do
    pd_key = {:instance_sub_registered, {instance_id, sub_key}}

    if Process.get(pd_key) do
      :ok
    else
      key = {InstanceSupervisor.ws_socket(instance_id), sub_key}
      signal = :atomics.new(1, signed: false)

      case Registry.register(__MODULE__, key, %{
             instance_id: instance_id,
             subscribed_at: System.monotonic_time(:millisecond),
             refusal_signal: signal
           }) do
        {:ok, _} ->
          Process.put(pd_key, {key, signal})
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @spec unregister_consumer(String.t(), term()) :: :ok
  def unregister_consumer(instance_id, sub_key) do
    key =
      case Process.delete({:instance_sub_registered, {instance_id, sub_key}}) do
        {key, _signal} -> key
        nil -> {InstanceSupervisor.ws_socket(instance_id), sub_key}
      end

    Registry.unregister_match(__MODULE__, key, %{instance_id: instance_id})
  end

  @doc "Lists the instances this process has registered for `sub_key`."
  @spec registered_instances(term()) :: [String.t()]
  def registered_instances(sub_key) do
    for {{:instance_sub_registered, {instance_id, ^sub_key}}, _} <- Process.get(),
        do: instance_id
  end

  @spec dispatch(String.t(), term(), term()) :: :ok | {:error, [{pid(), map()}]}
  def dispatch(socket_id, sub_key, message) do
    refused =
      for {pid, meta} <- Registry.lookup(__MODULE__, {socket_id, sub_key}),
          :refused <- [deliver(pid, meta, address(message, meta.instance_id))],
          do: {pid, meta}

    case refused do
      [] -> :ok
      consumers -> {:error, consumers}
    end
  end

  defp address(message, instance_id)
       when is_tuple(message) and tuple_size(message) > 1 and elem(message, 0) in @addressed,
       do: put_elem(message, 1, instance_id)

  defp address(message, _instance_id), do: message

  defp deliver(pid, meta, {:instance_subscription_event, _, _, _, _} = message) do
    with 0 <- :atomics.get(meta.refusal_signal, 1),
         {:error, _} <- Ingress.send(pid, message),
         :ok <- :atomics.compare_exchange(meta.refusal_signal, 1, 0, 1) do
      :refused
    else
      _ -> :ok
    end
  end

  defp deliver(pid, _meta, message) do
    send(pid, message)
    :ok
  end

  @spec count_consumers(String.t(), term()) :: non_neg_integer()
  def count_consumers(instance_id, sub_key) do
    Registry.lookup(__MODULE__, {InstanceSupervisor.ws_socket(instance_id), sub_key})
    |> Enum.count(fn {_pid, meta} ->
      meta.instance_id == instance_id and :atomics.get(meta.refusal_signal, 1) == 0
    end)
  end

  @spec current_consumer?(String.t(), term(), :atomics.atomics_ref()) :: boolean()
  def current_consumer?(instance_id, sub_key, signal) do
    match?({_key, ^signal}, Process.get({:instance_sub_registered, {instance_id, sub_key}}))
  end

  @spec has_consumers?(String.t(), term()) :: boolean()
  def has_consumers?(instance_id, sub_key) do
    count_consumers(instance_id, sub_key) > 0
  end
end
