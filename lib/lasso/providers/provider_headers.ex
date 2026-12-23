defmodule Lasso.Providers.ProviderHeaders do
  @moduledoc false

  alias Lasso.Providers.HeaderValue

  @forbidden_headers ~w[
    connection content-length host keep-alive proxy-connection te trailer
    transfer-encoding upgrade
    sec-websocket-accept sec-websocket-extensions sec-websocket-key
    sec-websocket-protocol sec-websocket-version
  ]
  @max_headers 32
  @max_header_name_bytes 64
  @max_header_value_bytes 8_192
  @header_name ~r/^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$/

  @doc "Separates percent-decoded Basic credentials from the upstream target."
  @spec split_url(String.t() | nil) :: {String.t() | nil, [{String.t(), String.t()}]}
  def split_url(nil), do: {nil, []}

  def split_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{userinfo: nil} ->
        {url, []}

      %URI{userinfo: userinfo} = uri ->
        credentials =
          case String.split(userinfo, ":", parts: 2) do
            [user, password] -> URI.decode(user) <> ":" <> URI.decode(password)
            [user] -> URI.decode(user) <> ":"
          end

        {URI.to_string(%{uri | userinfo: nil}),
         [{"authorization", "Basic " <> Base.encode64(credentials)}]}
    end
  end

  @spec validate_url_auth(map()) :: :ok | {:error, :conflicting_url_authorization}
  def validate_url_auth(provider) do
    authorization? =
      Enum.any?(identity_headers(provider), fn {name, _} -> name == "authorization" end)

    userinfo? =
      Enum.any?([:url, :ws_url], fn key -> elem(split_url(fetch(provider, key)), 1) != [] end)

    if authorization? and userinfo?, do: {:error, :conflicting_url_authorization}, else: :ok
  end

  @doc "Request headers to carry for a provider, configured values wrapped in `HeaderValue`."
  @spec build(map()) :: [{String.t(), String.t() | HeaderValue.t()}]
  def build(provider) when is_map(provider) do
    defaults = [
      {"content-type", "application/json"},
      {"accept", "application/json"}
    ]

    {_url, auth} = split_url(fetch(provider, :url))

    defaults
    |> merge(HeaderValue.redact(auth))
    |> merge(HeaderValue.redact(identity_headers(provider)))
  end

  @doc "Canonical configured headers defining the upstream learning identity."
  @spec identity_headers(map()) :: [{String.t(), String.t()}]
  def identity_headers(provider) when is_map(provider) do
    api_key_headers =
      case fetch(provider, :api_key) do
        api_key when is_binary(api_key) and byte_size(api_key) > 0 ->
          [{"authorization", "Bearer #{api_key}"}]

        _ ->
          []
      end

    api_key_headers
    |> merge(normalize(fetch(provider, :headers)))
    |> merge(normalize(fetch(provider, :auth_headers)))
    |> Enum.sort()
  end

  @doc "Validates credential and configured HTTP/WebSocket headers before publication."
  @spec validate(map()) ::
          :ok | {:error, :invalid_provider_headers | :conflicting_url_authorization}
  def validate(provider) when is_map(provider) do
    case validation_detail(provider) do
      :ok -> :ok
      {reason, _, _, _} -> {:error, reason}
    end
  end

  @doc false
  @spec validation_detail(map()) :: :ok | {atom(), atom(), String.t(), String.t()}
  def validation_detail(provider) do
    checks = [
      {:url, valid_url?(fetch(provider, :url)), "URL string or null"},
      {:ws_url, valid_url?(fetch(provider, :ws_url)), "URL string or null"},
      {:api_key, valid_api_key?(fetch(provider, :api_key)), "valid header string or null"},
      {:headers, valid_headers?(fetch(provider, :headers)), "valid HTTP header mapping or pairs"},
      {:auth_headers, valid_headers?(fetch(provider, :auth_headers)),
       "valid HTTP header mapping or pairs"},
      {:headers,
       header_count(fetch(provider, :headers)) + header_count(fetch(provider, :auth_headers)) <=
         @max_headers, "at most 32 headers combined"}
    ]

    case Enum.find(checks, fn {_, valid, _} -> not valid end) do
      {field, false, expected} ->
        {:invalid_provider_headers, field, expected,
         "#{value_type(fetch(provider, field))} with invalid type, name, value or count (values withheld)"}

      nil ->
        case validate_url_auth(provider) do
          :ok ->
            :ok

          {:error, reason} ->
            {reason, :auth_headers, "Authorization or URL userinfo, exclusively",
             "both configured (values withheld)"}
        end
    end
  end

  defp value_type(nil), do: "null"
  defp value_type(value) when is_binary(value), do: "string"
  defp value_type(value) when is_map(value), do: "mapping"
  defp value_type(value) when is_list(value), do: "list"
  defp value_type(value) when is_integer(value), do: "integer"
  defp value_type(_value), do: "value"

  defp normalize(headers) when is_map(headers), do: normalize(Map.to_list(headers))

  defp normalize(headers) when is_list(headers) do
    Enum.flat_map(HeaderValue.reveal(headers), fn
      {key, value} when (is_binary(key) or is_atom(key)) and is_binary(value) ->
        key = key |> to_string() |> String.downcase()
        if valid_header_name?(key) and valid_header_value?(value), do: [{key, value}], else: []

      _ ->
        []
    end)
  end

  defp normalize(_headers), do: []

  defp fetch(provider, key) do
    case Map.fetch(provider, key) do
      {:ok, value} -> value
      :error -> Map.get(provider, Atom.to_string(key))
    end
  end

  defp valid_url?(value), do: is_nil(value) or is_binary(value)

  defp valid_api_key?(nil), do: true
  defp valid_api_key?(value) when is_binary(value), do: valid_header_value?(value)
  defp valid_api_key?(_value), do: false

  defp valid_headers?(nil), do: true
  defp valid_headers?(headers) when is_map(headers), do: valid_headers?(Map.to_list(headers))

  defp valid_headers?(headers) when is_list(headers) do
    Enum.all?(HeaderValue.reveal(headers), fn
      {key, value} when (is_binary(key) or is_atom(key)) and is_binary(value) ->
        key = key |> to_string() |> String.downcase()
        valid_header_name?(key) and valid_header_value?(value)

      _ ->
        false
    end)
  end

  defp valid_headers?(_), do: false

  defp header_count(nil), do: 0
  defp header_count(headers) when is_map(headers), do: map_size(headers)
  defp header_count(headers) when is_list(headers), do: length(headers)
  defp header_count(_), do: @max_headers + 1

  defp valid_header_name?(name) do
    byte_size(name) in 1..@max_header_name_bytes and
      Regex.match?(@header_name, name) and
      name not in @forbidden_headers
  end

  defp valid_header_value?(value) do
    byte_size(value) <= @max_header_value_bytes and
      not String.contains?(value, ["\r", "\n", <<0>>])
  end

  defp merge(existing, additions) do
    Enum.reduce(additions, existing, fn {key, value}, headers ->
      key = String.downcase(key)

      [
        {key, value}
        | Enum.reject(headers, fn {current, _} -> String.downcase(current) == key end)
      ]
    end)
    |> Enum.reverse()
  end
end
