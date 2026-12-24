defmodule Lasso.Core.Support.ConfiguredValues do
  @moduledoc """
  The configured provider values an error reply carries as `<redacted>`: the key, URL query
  values, header values and key-like URL path segments.

  The catalog lists each instance's values when it publishes. The request pipeline replaces them
  in the error it returns, after classification and learning have read the original. Revert data
  on code 3 and hex strings are returned as they are.
  """

  alias Lasso.Providers.ProviderHeaders

  @placeholder "<redacted>"
  @plain_word ~r/^[A-Za-z]+(?:[-_.][A-Za-z]+)*$/
  @hex ~r/^0x[0-9a-fA-F]*$/

  @doc """
  Lists `provider`'s values: key, query and header values of 8 or more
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
      for {_name, value} <- ProviderHeaders.identity_headers(provider),
          do: [value, credential(value)]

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

    (Enum.filter(List.flatten(headers ++ query), &(String.length(&1) >= 8)) ++
       Enum.filter(List.flatten(path), &(String.length(&1) >= 16 and not (&1 =~ @plain_word))))
    |> Enum.uniq()
  end

  @doc "Replaces `values` in a JSON-RPC error's message and data."
  @spec replace(map(), [String.t()]) :: map()
  def replace(error, []), do: error

  def replace(%{code: code, message: _, data: _} = error, values) do
    values = Enum.sort_by(values, &byte_size/1, :desc)
    data = if code == 3, do: error.data, else: text(error.data, values)
    %{error | message: text(error.message, values), data: data}
  end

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
