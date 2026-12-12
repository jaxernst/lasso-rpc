defmodule Lasso.Core.Transport.HTTP.Dial do
  @moduledoc """
  Sends an upstream HTTP request to the address the configured origin resolver returns.

  The hostname stays the admission key, `Host` header, SNI, certificate name and pool tag;
  only the dialed address changes.

  Each hostname and address pair has its own Finch pool, and Finch never retires an empty
  lazy pool. This supervisor therefore starts each of them under a
  `Lasso.Core.Transport.HTTP.Dial.Pool`, which stops the pool once it is idle.
  """

  use Supervisor

  alias Lasso.Core.Transport.HTTP.Dial.Pool
  alias Lasso.Core.Transport.OriginResolver

  @registry __MODULE__.Registry
  @pools __MODULE__.Pools

  @doc "Finch pool options for upstream HTTP."
  @spec pool_options() :: keyword()
  def pool_options do
    config =
      :lasso
      |> Application.fetch_env!(:http_pool)
      |> Keyword.put_new(:max_idle_time, :timer.seconds(60))

    [
      protocols: [:http1],
      size: positive_pool_value!(config, :size),
      count: positive_pool_value!(config, :count),
      pool_max_idle_time: positive_pool_value!(config, :max_idle_time),
      conn_opts: [
        idle_timeout: 60_000,
        transport_opts: [
          timeout: 5_000,
          reuse_sessions: true
        ]
      ]
    ]
  end

  @doc "Resolves the request's hostname and keeps the answer on the request for the send."
  @spec route(Finch.Request.t(), OriginResolver.resolver()) ::
          Finch.Request.t() | {:error, :dial_refused}
  def route(%Finch.Request{host: host} = request, resolver) do
    hostname = host |> String.downcase() |> String.trim_trailing(".")

    case OriginResolver.resolve(hostname, resolver) do
      {:ok, addresses} ->
        Finch.Request.put_private(%{request | host: hostname}, :lasso_dial, addresses)

      {:error, _reason} ->
        {:error, :dial_refused}
    end
  end

  @doc "`Finch.stream_while/5` that dials a routed request's address."
  @spec stream_while(Finch.Request.t(), Finch.name(), acc, Finch.stream_while(acc), keyword()) ::
          {:ok, acc} | {:error, Exception.t(), acc}
        when acc: term()
  def stream_while(
        %Finch.Request{private: %{lasso_dial: addresses}} = request,
        finch_name,
        acc,
        fun,
        options
      ) do
    pool = running_or_new_pool(finch_name, request, addresses)
    request = %{request | host: pool.host, pool_tag: pool.tag}

    # A pool Finch started itself would use the address as the hostname.
    Finch.stream_while(request, finch_name, acc, fun, [start_pool?: false] ++ options)
  end

  def stream_while(request, finch_name, acc, fun, options),
    do: Finch.stream_while(request, finch_name, acc, fun, options)

  @doc false
  @spec start_link(term()) :: Supervisor.on_start()
  def start_link(_opts), do: Supervisor.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok) do
    children = [
      {Registry, keys: :unique, name: @registry},
      {DynamicSupervisor, name: @pools}
    ]

    # Sends find pools through the registry, so neither outlives the other.
    Supervisor.init(children, strategy: :one_for_all)
  end

  # A resolver may rotate the order of one answer, so an address with a running pool wins.
  defp running_or_new_pool(finch_name, request, [first | _] = addresses) do
    Enum.find_value(addresses, fn address ->
      pool = pool(request, address)
      if Pool.use_running(@registry, finch_name, pool), do: pool
    end) || start_pool(finch_name, request, first)
  end

  # Concurrent first sends queue on the supervisor, so the pool is up when this returns.
  # A start that fails leaves the send with no pool, which Finch reports before dispatch.
  defp start_pool(finch_name, %Finch.Request{host: hostname} = request, address) do
    options = pool_options()
    pool = pool(request, address)

    args = %{
      finch_name: finch_name,
      pool: pool,
      options: address_options(options, hostname, address),
      max_idle_time: Keyword.fetch!(options, :pool_max_idle_time),
      sender: self()
    }

    _ = DynamicSupervisor.start_child(@pools, {Pool, {@registry, args}})
    pool
  end

  defp pool(%Finch.Request{scheme: scheme, host: hostname, port: port}, address) do
    %Finch.Pool{
      scheme: scheme,
      host: address |> :inet.ntoa() |> to_string(),
      port: port,
      tag: {:origin, hostname}
    }
  end

  # `Dial.Pool` retires these pools, and reads their in-use count to do it.
  defp address_options(options, hostname, address) do
    options
    |> Keyword.merge(pool_max_idle_time: :infinity, start_pool_metrics?: true)
    |> Keyword.update!(:conn_opts, fn conn_opts ->
      conn_opts
      |> Keyword.put(:hostname, hostname)
      |> Keyword.update!(:transport_opts, &Keyword.put(&1, :inet6, tuple_size(address) == 8))
    end)
  end

  defp positive_pool_value!(config, key) do
    case Keyword.fetch(config, key) do
      {:ok, value} when is_integer(value) and value > 0 -> value
      _other -> raise ArgumentError, "http pool #{key} must be a positive integer"
    end
  end
end
