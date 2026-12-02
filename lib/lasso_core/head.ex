defmodule LassoCore.Head do
  @moduledoc """
  Local head judgement: which requests acquire a recent block, how old a head may be, which
  height a retry pins, and whether a provider's header is eligible against the request's
  target and floor. Heights are block numbers. Block timestamps are Unix seconds and the
  clock they are judged against is Unix milliseconds, the domain block timestamps use, not a
  request-relative time. Floor storage and its atomic advance stay with the shell.
  """

  @future_tolerance_ms 15_000
  @default_block_time_ms 12_000

  @type height :: {:some, non_neg_integer()} | :none
  @type reason ::
          :target_mismatch | :head_regression | :head_in_future | :head_too_old

  @doc "Whether a request acquires the latest block: a block number, or the latest block by number."
  @spec acquisition?(term(), term()) :: boolean()
  def acquisition?("eth_blockNumber", []), do: true
  def acquisition?("eth_getBlockByNumber", ["latest", true]), do: true
  def acquisition?("eth_getBlockByNumber", ["latest", false]), do: true
  def acquisition?(_method, _params), do: false

  @doc """
  The oldest head the chain accepts: four block times, at least a minute. A chain without a
  configured block time is taken to produce a block every twelve seconds.
  """
  @spec max_age_ms({:some, pos_integer()} | :none) :: pos_integer()
  def max_age_ms({:some, block_time_ms}), do: max(60_000, 4 * block_time_ms)
  def max_age_ms(:none), do: max_age_ms({:some, @default_block_time_ms})

  @doc """
  The height selection prefers: a recovered height above the floor, or above nothing when no
  floor is held. A recovered height never changes admission.
  """
  @spec preferred_height(height(), height()) :: height()
  def preferred_height({:some, recovered}, :none), do: {:some, recovered}

  def preferred_height({:some, recovered}, {:some, floor}) when recovered > floor,
    do: {:some, recovered}

  def preferred_height(_recovered, _floor), do: :none

  @doc "The height an attempt asks for: none on the first, the floor on a retry."
  @spec target(:first | :retry, height()) :: height()
  def target(:first, _floor), do: :none
  def target(:retry, floor), do: floor

  @doc """
  Whether a header is eligible, checked in order: it is at the target height, not below the
  floor, not more than fifteen seconds ahead of the clock, and no older than the maximum age.
  """
  @spec check(non_neg_integer(), non_neg_integer(), integer(), height(), height(), pos_integer()) ::
          :ok | {:error, reason()}
  def check(height, timestamp_s, now_ms, target, floor, max_age_ms) do
    timestamp_ms = timestamp_s * 1_000

    cond do
      not at_target?(height, target) -> {:error, :target_mismatch}
      not above_floor?(height, floor) -> {:error, :head_regression}
      timestamp_ms > now_ms + @future_tolerance_ms -> {:error, :head_in_future}
      now_ms - timestamp_ms > max_age_ms -> {:error, :head_too_old}
      true -> :ok
    end
  end

  @doc "How old an accepted head is, and zero for one stamped ahead of the clock."
  @spec age_ms(integer(), non_neg_integer()) :: non_neg_integer()
  def age_ms(now_ms, timestamp_s), do: max(0, now_ms - timestamp_s * 1_000)

  @doc "How many blocks an accepted head trails the recovered height by, when one is known."
  @spec recovery_gap(height(), non_neg_integer()) :: height()
  def recovery_gap(:none, _height), do: :none
  def recovery_gap({:some, recovered}, height), do: {:some, max(0, recovered - height)}

  @doc "The reason a refusal reports: its own name when it is a head refusal, else an invalid response."
  @spec reason_text(term()) :: String.t()
  def reason_text(:target_mismatch), do: "target_mismatch"
  def reason_text(:head_too_old), do: "head_too_old"
  def reason_text(:head_in_future), do: "head_in_future"
  def reason_text(:head_regression), do: "head_regression"
  def reason_text(:block_hash_changed), do: "block_hash_changed"
  def reason_text(:floor_unavailable), do: "floor_unavailable"
  def reason_text(_reason), do: "invalid_head_response"

  defp at_target?(_height, :none), do: true
  defp at_target?(height, {:some, height}), do: true
  defp at_target?(_height, {:some, _target}), do: false

  defp above_floor?(_height, :none), do: true
  defp above_floor?(height, {:some, floor}), do: height >= floor
end
