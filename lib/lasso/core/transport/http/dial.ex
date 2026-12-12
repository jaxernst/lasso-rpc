defmodule Lasso.Core.Transport.HTTP.Dial do
  @moduledoc """
  Points an upstream HTTP request at the address the configured origin resolver returns.

  The logical origin (scheme, hostname, port) stays the admission key, `Host` header, SNI,
  certificate name and pool identity; only the dialed address changes. Each origin and
  address pair has its own pool, so hostnames that share an address never share
  connections. Without a configured resolver the request is unchanged.
  """

  alias Lasso.Core.Transport.OriginResolver

  @type origin :: {:http | :https, String.t(), :inet.port_number()}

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

  @spec route(Finch.Request.t(), Finch.name(), keyword()) ::
          {:ok, origin(), Finch.Request.t(), keyword()} | {:error, :dial_refused}
  def route(%Finch.Request{scheme: scheme, host: host, port: port} = request, finch_name, opts) do
    case Application.get_env(:lasso, :custom_origin_resolver) do
      nil ->
        {:ok, {scheme, String.downcase(host), port}, request, opts}

      resolver ->
        hostname = host |> String.downcase() |> String.trim_trailing(".")

        case OriginResolver.resolve(hostname, resolver) do
          {:ok, [address | _]} ->
            # A pool Finch started itself would use the address as the hostname.
            {:ok, {scheme, hostname, port}, pin(request, hostname, address, finch_name),
             Keyword.put(opts, :start_pool?, false)}

          {:error, _reason} ->
            {:error, :dial_refused}
        end
    end
  end

  defp pin(request, hostname, address, finch_name) do
    pool = %Finch.Pool{
      scheme: request.scheme,
      host: address |> :inet.ntoa() |> to_string(),
      port: request.port,
      tag: {:origin, hostname}
    }

    :ok = ensure_pool(finch_name, pool, hostname, address)
    %{request | host: pool.host, pool_tag: pool.tag}
  end

  defp ensure_pool(finch_name, pool, hostname, address) do
    case Finch.find_pool(finch_name, pool) do
      {:ok, _pid} ->
        :ok

      :error ->
        :ok = Finch.start_pool(finch_name, pool, pool_options(hostname, address))
        # `start_pool/3` can return while another caller is still starting the pool.
        # The pool supervisor answers this call only once its workers are registered.
        _ = Finch.get_pool_count(finch_name, pool)
        :ok
    end
  end

  defp pool_options(hostname, address) do
    Keyword.update!(pool_options(), :conn_opts, fn conn_opts ->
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
