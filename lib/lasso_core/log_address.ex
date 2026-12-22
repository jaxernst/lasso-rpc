defmodule LassoCore.LogAddress do
  @moduledoc """
  Whether an `eth_getLogs` answer contradicts the address filter its request sent.

  The filter comes from the sent params under an `"address"` or `:address` key, which encode
  alike. Addresses compare as 20 bytes, so hex case never matters. No address, a null address
  or an empty list admits every contract; an unreadable address, both keys with different
  values, or criteria that are not an object leave the answer unchecked. Every other method
  has no filter, `:none`. The answer arrives as its logs' distinct `address` readings and
  whether every log was readable, or `:unreadable` when the result is no array. One address
  outside the filter makes it foreign, anything unreadable leaves an otherwise matching answer
  unverified, and an answer to a request without addresses is unrestricted.
  """

  @type filter :: :none | :any | :unchecked | {:only, %{optional(<<_::160>>) => true}}
  @type logs :: {%{optional(<<_::160>>) => <<_::160>>}, boolean()} | :unreadable
  @type verdict :: :matched | :unrestricted | :foreign | :unverified

  @doc "Whether a case-insensitive client could read this other key as address."
  @spec address_alias?(term()) :: boolean()
  def address_alias?("address"), do: false

  def address_alias?(<<first, _::binary>> = key)
      when first in [?a, ?A] and byte_size(key) in [7, 8, 9],
      do: Regex.match?(~r/\Aaddress\z/iu, key)

  def address_alias?(_key), do: false

  @doc "The address filter that `params` send for `method`."
  @spec filter(term(), term()) :: filter()
  def filter("eth_getLogs", [%{"address" => a, address: b} | _]) when a != b, do: :unchecked

  def filter("eth_getLogs", [criteria | _rest]) when is_map(criteria),
    do: addresses(Map.get(criteria, "address", Map.get(criteria, :address)))

  def filter("eth_getLogs", [_criteria | _rest]), do: :unchecked
  def filter("eth_getLogs", _params), do: :any
  def filter(_method, _params), do: :none

  defp addresses(nil), do: :any
  defp addresses([]), do: :any
  defp addresses(address) when is_binary(address), do: addresses([address])

  defp addresses(list) when is_list(list) do
    allowed = :lists.foldl(fn address, acc -> Map.put(acc, bytes(address), true) end, %{}, list)
    if Map.has_key?(allowed, :error), do: :unchecked, else: {:only, allowed}
  end

  defp addresses(_other), do: :unchecked

  @doc "The verdict on an answer's logs under the filter its request sent."
  @spec verdict(filter(), logs()) :: verdict()
  def verdict(:any, _logs), do: :unrestricted
  def verdict(:unchecked, _logs), do: :unverified
  def verdict({:only, _allowed}, :unreadable), do: :unverified

  def verdict({:only, allowed}, {addresses, readable}) do
    cond do
      :lists.any(&(not Map.has_key?(allowed, &1)), Map.values(addresses)) -> :foreign
      readable -> :matched
      true -> :unverified
    end
  end

  @doc false
  @spec bytes(term()) :: <<_::160>> | :error
  def bytes(<<prefix::binary-size(2), hex::binary-size(40)>>) when prefix in ["0x", "0X"] do
    case Base.decode16(hex, case: :mixed) do
      {:ok, decoded} -> decoded
      :error -> :error
    end
  end

  def bytes(_address), do: :error
end
