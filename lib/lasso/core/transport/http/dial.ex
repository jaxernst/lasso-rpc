defmodule Lasso.Core.Transport.HTTP.Dial do
  @moduledoc """
  Sends an upstream HTTP request to the address the configured origin resolver returns.

  The hostname stays the admission key, `Host` header, SNI, certificate name and pool tag;
  only the dialed address changes.

  Each hostname and address pair has its own Finch pool, and Finch never retires an empty
  lazy pool. The processes here, partitioned by origin, keep the pool of the address each
  origin currently uses and stop an older one once no sender holds it.
  """

  use GenServer

  alias Lasso.Core.Transport.OriginResolver

  @doc "Finch pool options for upstream HTTP."
  @spec pool_options() :: keyword()
  def pool_options do
    config = Application.fetch_env!(:lasso, :http_pool)
    size = positive_pool_value!(config, :size)
    count = positive_pool_value!(config, :count)

    [
      protocols: [:http1],
      size: size,
      count: count,
      pool_max_idle_time: :timer.seconds(60),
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

  @doc """
  `Finch.stream_while/5` that dials a routed request's address. The calling process holds
  the address's pool until it exits, so call it from a process that sends once.
  """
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
    origin = {finch_name, request.scheme, request.host, request.port}
    pool = GenServer.call(server(origin), {:hold, origin, addresses}, :infinity)
    request = %{request | host: pool.host, pool_tag: pool.tag}

    # A pool Finch started itself would use the address as the hostname.
    Finch.stream_while(request, finch_name, acc, fun, [start_pool?: false] ++ options)
  end

  def stream_while(request, finch_name, acc, fun, options),
    do: Finch.stream_while(request, finch_name, acc, fun, options)

  @doc false
  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok)

  @impl true
  def init(:ok), do: {:ok, %{origins: %{}, holders: %{}}}

  @impl true
  def handle_call({:hold, origin, addresses}, {holder, _tag}, state) do
    {current, pools} = Map.get(state.origins, origin, {nil, %{}})
    # A resolver may rotate the order of one answer, so a listed address stays current.
    address = if current in addresses, do: current, else: hd(addresses)
    {pool, held} = Map.get(pools, address, {nil, 0})
    pool = ensure_pool(origin, address, pool)
    pools = Map.put(pools, address, {pool, held + 1})
    holders = Map.put(state.holders, Process.monitor(holder), {origin, address})

    {:reply, pool, retire(%{state | holders: holders}, origin, address, pools)}
  end

  @impl true
  def handle_info({:DOWN, monitor, :process, _holder, _reason}, state) do
    {{origin, address}, holders} = Map.pop!(state.holders, monitor)
    {current, pools} = Map.fetch!(state.origins, origin)
    pools = Map.update!(pools, address, fn {pool, held} -> {pool, held - 1} end)

    {:noreply, retire(%{state | holders: holders}, origin, current, pools)}
  end

  defp retire(state, {finch_name, _, _, _} = origin, current, pools) do
    {idle, kept} =
      Map.split_with(pools, fn {address, {_pool, held}} -> held == 0 and address != current end)

    Enum.each(idle, fn {_address, {pool, 0}} -> Finch.stop_pool(finch_name, pool) end)
    %{state | origins: Map.put(state.origins, origin, {current, kept})}
  end

  defp ensure_pool(origin, address, nil), do: start_pool(origin, address)

  defp ensure_pool({finch_name, _, _, _} = origin, address, pool) do
    case Finch.find_pool(finch_name, pool) do
      {:ok, _pid} -> pool
      :error -> start_pool(origin, address)
    end
  end

  # Each start has its own tag, so a stopped pool's lingering registration is never found.
  defp start_pool({finch_name, scheme, hostname, port}, address) do
    pool = %Finch.Pool{
      scheme: scheme,
      host: address |> :inet.ntoa() |> to_string(),
      port: port,
      tag: {:origin, hostname, System.unique_integer()}
    }

    options =
      Keyword.update!(pool_options(), :conn_opts, fn conn_opts ->
        conn_opts
        |> Keyword.put(:hostname, hostname)
        |> Keyword.update!(:transport_opts, &Keyword.put(&1, :inet6, tuple_size(address) == 8))
      end)

    :ok = Finch.start_pool(finch_name, pool, options)
    pool
  end

  defp server(origin), do: {:via, PartitionSupervisor, {__MODULE__, origin}}

  defp positive_pool_value!(config, key) do
    case Keyword.fetch(config, key) do
      {:ok, value} when is_integer(value) and value > 0 -> value
      _other -> raise ArgumentError, "http pool #{key} must be a positive integer"
    end
  end
end
