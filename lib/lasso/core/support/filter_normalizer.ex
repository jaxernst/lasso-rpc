defmodule Lasso.Core.Support.FilterNormalizer do
  @moduledoc """
  Deterministic canonicalization for log filters used as pooling keys.
  - Lowercase hex and ensure 0x prefix where appropriate
  - Sort addresses and topics
  - Remove nil fields
  - Reduce a topic list containing nil, which matches any topic, to nil when its other topics are
    well formed as given, and otherwise leave them unrepaired
  """

  @spec normalize(map()) :: map()
  def normalize(%{} = filter) do
    filter
    |> prune_nil()
    |> normalize_addresses()
    |> normalize_topics()
    |> normalize_hex_fields(["fromBlock", "toBlock"])
  end

  defp prune_nil(map) do
    for {k, v} <- map, v != nil, into: %{} do
      {k, v}
    end
  end

  defp normalize_addresses(map) do
    case Map.get(map, "address") do
      nil ->
        map

      addr when is_binary(addr) ->
        Map.put(map, "address", normalize_hex(addr))

      list when is_list(list) ->
        Map.put(map, "address", Enum.map(list, &normalize_hex/1) |> Enum.sort())

      other ->
        Map.put(map, "address", other)
    end
  end

  defp normalize_topics(map) do
    case Map.get(map, "topics") do
      nil -> map
      topics when is_list(topics) -> Map.put(map, "topics", Enum.map(topics, &normalize_topic/1))
      other -> Map.put(map, "topics", other)
    end
  end

  defp normalize_topic(nil), do: nil

  defp normalize_topic(topic) when is_binary(topic), do: normalize_hex(topic)

  # Reducing past a malformed topic, or adding its missing 0x, would widen a filter the upstream
  # refuses. go-ethereum stops reading a list at a null, so the nulls go last.
  defp normalize_topic(list) when is_list(list) do
    case Enum.split_with(list, &is_nil/1) do
      {[], topics} ->
        topics |> Enum.map(&normalize_listed_topic/1) |> Enum.sort()

      {nulls, topics} ->
        if Enum.all?(topics, &well_formed_topic?/1), do: nil, else: Enum.sort(topics) ++ nulls
    end
  end

  defp normalize_listed_topic(topic) when is_binary(topic), do: normalize_hex(topic)
  defp normalize_listed_topic(other), do: other

  defp well_formed_topic?(topic),
    do: is_binary(topic) and String.match?(topic, ~r/\A0x[0-9a-fA-F]{64}\z/)

  defp normalize_hex_fields(map, fields) do
    Enum.reduce(fields, map, fn field, acc ->
      case Map.get(acc, field) do
        nil -> acc
        val when is_binary(val) -> Map.put(acc, field, normalize_hex(val))
        other -> Map.put(acc, field, other)
      end
    end)
  end

  defp normalize_hex(<<"0x", rest::binary>>), do: "0x" <> String.downcase(rest)

  defp normalize_hex(str) when is_binary(str) do
    lower = String.downcase(str)
    if String.starts_with?(lower, "0x"), do: lower, else: "0x" <> lower
  end
end
