defmodule LassoCore.LogBloom do
  @moduledoc """
  Whether a block's 2,048-bit logs bloom rules out every log an `eth_getLogs` or `logs`
  subscription filter could match.

  A bloom sets three bits for each address and topic the block logged, so a value with an unset
  bit was not logged. `:no` is therefore certain for a bloom that holds every log, and `:maybe`
  proves nothing: other values may have set the same bits, and a bloom forgets which position a
  topic was logged at and which log it came from. A missing, malformed or all-zero bloom is
  `:unknown`, since a chain may leave the field unfilled. A bloom here is its 256 bytes, never
  their hex.

  `compile/1` finds the filter's bits once, so `match/2` only tests bits for each block. The core
  never hashes: `Lasso.RPC.LogProof.compile_bloom/1` reads a filter with
  `LassoCore.LogProof.bloom_values/1`, hashes its values and calls `compile/1`.
  """

  @typedoc """
  A filter's bits. `shortest` is the number of values in its shortest group of alternatives, the
  address list or one topic position's, or nil when the filter names no value. With `n` values
  there and `b` bits set in a bloom, chance matches it at most about `n * (b / 2048) ** 3` of
  the time.
  """
  @type compiled :: %{groups: [[bits()]], shortest: pos_integer() | nil}
  @typep bits :: {0..2047, 0..2047, 0..2047}

  @zero <<0::2048>>

  @doc """
  The bits of a filter, given the hash of each value in each of its groups of alternatives. A group
  without values names nothing to look for, so it rules nothing out.
  """
  @spec compile([[<<_::256>>]]) :: compiled()
  def compile(groups) do
    groups = :lists.filter(fn group -> group != [] end, groups)

    shortest =
      case groups do
        [] -> nil
        _some -> :lists.min(:lists.map(fn group -> length(group) end, groups))
      end

    %{groups: :lists.map(&group/1, groups), shortest: shortest}
  end

  @doc "Whether a block with this bloom may hold a log the filter matches."
  @spec match(compiled(), term()) :: :maybe | :no | :unknown
  def match(_compiled, @zero), do: :unknown

  def match(%{groups: groups}, <<_::2048>> = bloom) do
    if :lists.all(fn group -> any_set?(group, bloom) end, groups), do: :maybe, else: :no
  end

  def match(_compiled, _bloom), do: :unknown

  @doc "How many of a bloom's bits are set."
  @spec fill(term()) :: 0..2048 | :unknown
  def fill(<<_::2048>> = bloom), do: ones(bloom, 0)
  def fill(_bloom), do: :unknown

  defp group(hashes), do: :lists.map(&bits/1, hashes)

  # Each of a hash's first three 16-bit words names a bit in its low 11 bits, counted from the
  # bloom's last bit. Kept as the number of bits before it.
  defp bits(<<_::5, a::11, _::5, b::11, _::5, c::11, _::binary>>),
    do: {2047 - a, 2047 - b, 2047 - c}

  defp any_set?([{a, b, c} | rest], bloom),
    do: (set?(bloom, a) and set?(bloom, b) and set?(bloom, c)) or any_set?(rest, bloom)

  defp any_set?([], _bloom), do: false

  defp set?(bloom, before) do
    <<_::size(before), bit::1, _::bitstring>> = bloom
    bit == 1
  end

  defp ones(<<bit::1, rest::bitstring>>, count), do: ones(rest, count + bit)
  defp ones(<<>>, count), do: count
end
