defmodule Lasso.Core.Support.ConfiguredValues do
  @moduledoc """
  The configured provider values that error replies, error detail log lines and connect failure
  telemetry carry as `<redacted>`. The catalog and transports list them once; the request pipeline
  replaces them after classification and learning have read the original error.
  """

  alias Lasso.Providers.ProviderHeaders

  @placeholder "<redacted>"
  @plain_word ~r/^[A-Za-z]+(?:[-_.][A-Za-z]+)*$/
  @hex ~r/^0x[0-9a-fA-F]*$/

  @doc """
  Lists `provider`'s values: key, URL password, query and header values of 8 or more
  characters, and path segments of 16 or more that are not a plain word such as a network name.
  """
  @spec of(map()) :: [String.t()]
  def of(provider) when is_map(provider) do
    uris =
      for key <- [:url, :ws_url],
          url <- [Map.get(provider, key)],
          is_binary(url),
          do: URI.parse(url)

    headers =
      for {name, value} <- ProviderHeaders.identity_headers(provider),
          name not in ["accept", "content-type"],
          do: [value, credential(value)]

    password =
      for %URI{userinfo: info} <- uris,
          is_binary(info),
          [_user, value] <- [String.split(info, ":", parts: 2)],
          do: [value, decode(value, &URI.decode/1)]

    query =
      for %URI{query: query} <- uris,
          is_binary(query),
          pair <- String.split(query, "&"),
          [_name, value] <- [String.split(pair, "=", parts: 2)],
          do: [value, decode(value, &URI.decode_www_form/1)]

    path =
      for %URI{path: path} <- uris,
          is_binary(path),
          segment <- String.split(path, "/"),
          do: [segment, decode(segment, &URI.decode/1)]

    (Enum.filter(List.flatten(headers ++ password ++ query), &(String.length(&1) >= 8)) ++
       Enum.filter(List.flatten(path), &(String.length(&1) >= 16 and not (&1 =~ @plain_word))))
    |> Enum.uniq()
  end

  @doc "Replaces `values` in a JSON-RPC error's message and data."
  @spec replace(map(), [String.t()]) :: map()
  def replace(%{code: 3} = error, values), do: %{error | message: mask(error.message, values)}

  def replace(error, values),
    do: %{error | message: mask(error.message, values), data: mask(error.data, values)}

  @doc "Replaces `values` in a string, or in the strings of a map or list."
  @spec mask(term(), [String.t()]) :: term()
  def mask(value, []), do: value
  def mask(value, values), do: text(value, Enum.sort_by(values, &byte_size/1, :desc))

  defp text(value, values) when is_binary(value) do
    if value =~ @hex, do: value, else: String.replace(value, values, @placeholder)
  end

  defp text(map, values) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {key, value} -> {key, text(value, values)} end)

  defp text(list, values) when is_list(list), do: Enum.map(list, &text(&1, values))
  defp text(other, _values), do: other

  defp credential(value) do
    case String.split(value, " ", parts: 2) do
      [_scheme, credential] -> credential
      _ -> value
    end
  end

  defp decode(value, decoder) do
    decoder.(value)
  rescue
    ArgumentError -> value
  end
end
