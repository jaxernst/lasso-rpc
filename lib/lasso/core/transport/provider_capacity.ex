defmodule Lasso.RPC.ProviderCapacity do
  @moduledoc """
  Optional capacity policy for provider work. Callbacks do only local, non-blocking
  work and must never link, trap exits, or send exit signals. Hosts that retain
  leases monitor the supplied owner PID for cleanup after an untrappable kill.
  Each acquire supplies `facts.target` as `{:instance, instance_id, transport}`
  for a known provider instance or `{:endpoint, url, transport}` for an
  unresolved discovery endpoint. Dispatch, connection and subscription facts
  also carry `facts.projection`, the `Lasso.Fleet.Projection` value of the
  publication the acquisition captured, or `nil` without a builder.
  """
  alias Lasso.RPC.HostHook

  @type target :: {:instance | :endpoint, String.t(), :http | :ws}
  @type facts :: %{
          required(:target) => target(),
          required(:owner_pid) => pid(),
          optional(:projection) => term(),
          optional(atom()) => term()
        }

  @callback acquire(atom(), facts()) :: {:ok, term()} | {:deny, pos_integer(), atom()}
  @callback release(term()) :: :ok

  @doc false
  def configured, do: Application.get_env(:lasso, :provider_capacity)

  @doc false
  def acquire(kind, facts), do: acquire(configured(), kind, facts)

  @doc false
  def with_lease(kind, facts, work) do
    with {:ok, lease} <- acquire(kind, facts), do: use_lease(lease, work)
  end

  defp use_lease(lease, work) do
    work.()
  after
    release(lease)
  end

  @doc false
  def acquire(nil, _kind, _facts), do: {:ok, nil}

  def acquire(adapter, kind, facts) do
    run(kind, {:ok, nil}, fn ->
      case adapter.acquire(kind, Map.put(facts.(), :owner_pid, self())) do
        {:ok, nil} ->
          {:ok, nil}

        {:ok, lease} ->
          {:ok, {adapter, lease}}

        {:deny, retry, reason} = denied
        when is_integer(retry) and retry > 0 and is_atom(reason) ->
          denied

        _ ->
          raise ArgumentError, "invalid provider capacity decision"
      end
    end)
  end

  @doc false
  def release(nil), do: :ok
  def release({adapter, lease}), do: run(:release, :ok, fn -> adapter.release(lease) end)

  defp run(operation, fallback, callback),
    do:
      HostHook.run(
        callback,
        [:lasso, :rpc, :provider_capacity],
        %{operation: operation},
        "Provider capacity hook failed",
        fallback
      )
end
