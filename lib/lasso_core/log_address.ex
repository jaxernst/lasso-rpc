defmodule LassoCore.LogAddress do
  @moduledoc """
  Whether an `eth_getLogs` answer contradicts the address filter its request sent.

  The filter comes from the params the attempt sent. Addresses compare as their 20 bytes, so
  hex case never matters. A filter with no address, a null address or an empty list admits
  every contract, and an address the request itself spelled unreadably leaves the answer
  unchecked. One log outside the filter makes the whole answer foreign; a log whose address
  cannot be read leaves an otherwise clean answer unverified.
  """

  @type filter :: :any | :unchecked | {:only, [<<_::160>>]}
  @type log :: :inside | :foreign | :unreadable
  @type verdict :: :clean | :foreign | :unverified

  @doc "The address filter that `params` send for `method`: `:any` for every other method."
  @spec filter(term(), term()) :: filter()
  def filter("eth_getLogs", [criteria | _rest]) when is_map(criteria),
    do: addresses(Map.get(criteria, "address", Map.get(criteria, :address)))

  def filter(_method, _params), do: :any

  defp addresses(nil), do: :any
  defp addresses([]), do: :any
  defp addresses(address) when is_binary(address), do: addresses([address])

  defp addresses(list) when is_list(list) do
    decoded = :lists.map(&bytes/1, list)

    case :lists.member(:error, decoded) do
      true -> :unchecked
      false -> {:only, decoded}
    end
  end

  defp addresses(_other), do: :unchecked

  @doc "Where one log's `address` value stands against the filter."
  @spec log(filter(), term()) :: log()
  def log({:only, allowed}, address) do
    case bytes(address) do
      :error -> :unreadable
      decoded -> if(:lists.member(decoded, allowed), do: :inside, else: :foreign)
    end
  end

  def log(_filter, _address), do: :inside

  @doc """
  Folds one log into the answer's verdict so far. A foreign log decides the answer; an
  unreadable one leaves it unverified unless a foreign log appears.
  """
  @spec fold(verdict(), log()) :: verdict()
  def fold(:foreign, _log), do: :foreign
  def fold(_verdict, :foreign), do: :foreign
  def fold(_verdict, :unreadable), do: :unverified
  def fold(verdict, :inside), do: verdict

  defp bytes(<<prefix::binary-size(2), hex::binary-size(40)>>) when prefix in ["0x", "0X"] do
    case Base.decode16(hex, case: :mixed) do
      {:ok, decoded} -> decoded
      :error -> :error
    end
  end

  defp bytes(_address), do: :error
end
