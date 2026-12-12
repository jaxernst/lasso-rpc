defmodule Lasso.Core.Transport.HTTP.Dial do
  @moduledoc """
  The `gen_tcp` callback module for upstream HTTP connections when
  `:lasso, :custom_origin_resolver` is set.

  Each new connection asks the resolver for the hostname's addresses and dials them in
  order. Mint still connects to the hostname, so it remains the `Host` header, SNI,
  certificate name and pool key. A refused or failed resolution fails the connect with
  `:dial_refused` before anything is sent.
  """

  alias Lasso.Core.Transport.OriginResolver

  @doc false
  @spec getaddrs(charlist(), term()) :: {:ok, [:inet.ip_address()]} | {:error, :dial_refused}
  def getaddrs(hostname, _timer) do
    resolver =
      Application.get_env(:lasso, :custom_origin_resolver, &OriginResolver.resolve_addresses/1)

    case OriginResolver.resolve(to_string(hostname), resolver) do
      {:ok, addresses} -> {:ok, addresses}
      {:error, _reason} -> {:error, :dial_refused}
    end
  end

  @doc false
  @spec getserv(:inet.port_number()) :: {:ok, :inet.port_number()}
  def getserv(port) when is_integer(port), do: {:ok, port}

  @doc false
  @spec connect(:inet.ip_address(), :inet.port_number(), list(), timeout()) ::
          {:ok, :inet.socket()} | {:error, term()}
  def connect(address, port, options, timeout) when tuple_size(address) == 8,
    do: :inet6_tcp.connect(address, port, options, timeout)

  def connect(address, port, options, timeout),
    do: :inet_tcp.connect(address, port, options, timeout)
end
