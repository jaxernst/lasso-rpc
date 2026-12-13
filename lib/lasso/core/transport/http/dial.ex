defmodule Lasso.Core.Transport.HTTP.Dial do
  @moduledoc """
  The `gen_tcp` callback module for upstream HTTP connections when
  `:lasso, :custom_origin_resolver` is set.

  Each new connection asks the resolver for the hostname's addresses and dials them in
  order. Mint still connects to the hostname, so it remains the `Host` header, SNI,
  certificate name and pool key. A refused or failed resolution fails the connect with
  `:dial_refused` before anything is sent.

  OTP dials an IP-literal host without this module, so the adapter's send task calls
  `permit_literal/1` before every send to one: the literal is dialed only when the
  resolver's current answer contains its address.

  The resolver runs on the send path, so it must return promptly. One still answering
  when the request's deadline ends is charged as an upstream timeout, for a hostname and
  a literal alike.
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
  @spec literal?(String.t()) :: boolean()
  def literal?(host) when is_binary(host) do
    Application.get_env(:lasso, :custom_origin_resolver) != nil and
      match?({:ok, _address}, :inet.parse_strict_address(String.to_charlist(host)))
  end

  @doc false
  @spec permit_literal(String.t()) :: :ok | {:error, :dial_refused}
  def permit_literal(host) when is_binary(host) do
    {:ok, address} = :inet.parse_strict_address(String.to_charlist(host))

    case getaddrs(String.to_charlist(host), nil) do
      {:ok, addresses} -> if address in addresses, do: :ok, else: {:error, :dial_refused}
      {:error, :dial_refused} = refused -> refused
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
