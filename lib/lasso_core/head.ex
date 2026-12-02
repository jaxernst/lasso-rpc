defmodule LassoCore.Head do
  @moduledoc """
  Head judgement: which requests acquire a recent block, how a fleet publication admits them,
  whether a fetched block is the published one, how old a head may be, which height a retry
  pins, and whether a provider's header is eligible against the request's target and floor.
  Heights are block numbers. Block timestamps are Unix seconds and the
  clock they are judged against is Unix milliseconds, the domain block timestamps use, not a
  request-relative time. Floor storage and its atomic advance stay with the shell.
  """

  alias LassoCore.Facts

  @future_tolerance_ms 15_000
  @default_block_time_ms 12_000

  @type height :: {:some, non_neg_integer()} | :none
  @type reason ::
          :target_mismatch | :head_regression | :head_in_future | :head_too_old

  @typedoc "What an acquiring request asks for: the block number, or the latest block in full or as a header."
  @type acquisition :: :block_number | {:latest_block, :full | :header}

  @typedoc "A fleet publication's grant as the shell read it, carrying the grant it read."
  @type grant(grant) :: {:granted, grant} | {:refused, term()} | :unmanaged

  @typedoc """
  How publication admits a request: continue to ordinary routing, fetch the published block,
  serve the published number or header locally, close for the caller, or refuse with a reason.
  """
  @type admission ::
          :continue
          | :fetch_published
          | {:serve_published, :number | :header}
          | {:close, :caller_abandoned | :deadline_exhausted}
          | {:refuse, term()}

  @doc "What a request acquires: a block number, or the latest block by number."
  @spec acquisition(term(), term()) :: {:some, acquisition()} | :none
  def acquisition("eth_blockNumber", []), do: {:some, :block_number}
  def acquisition("eth_getBlockByNumber", ["latest", true]), do: {:some, {:latest_block, :full}}

  def acquisition("eth_getBlockByNumber", ["latest", false]),
    do: {:some, {:latest_block, :header}}

  def acquisition(_method, _params), do: :none

  @doc "Whether a request acquires the latest block."
  @spec acquisition?(term(), term()) :: boolean()
  def acquisition?(method, params), do: acquires?(acquisition(method, params))

  @doc "What a request acquires under head policy: only client requests acquire."
  @spec protected(:client | :system, term(), term()) :: {:some, acquisition()} | :none
  def protected(:client, method, params), do: acquisition(method, params)
  def protected(_origin, _method, _params), do: :none

  @typedoc "The head policy a request runs under."
  @type mode :: :off | :local | :global

  @typedoc "A chain's configured head policy as the shell read it, carrying the chain it read."
  @type configured(chain) :: {:local | :global, chain} | :off

  @typedoc """
  How a provider's head answer is taken: checked against the publication, refused while a
  publication changes, passed through with no policy, accepted, or rejected with a reason.
  """
  @type acceptance ::
          :check_published
          | {:refuse, :publication_changing}
          | :pass
          | :accept
          | {:reject, term()}

  @typedoc "A local policy's target height, floor and maximum head age."
  @type bounds :: {height(), height(), pos_integer()}

  @doc "The head policy a request runs under: only a protected request reads `:configured`."
  @spec policy({:some, acquisition()} | :none, Facts.t()) :: mode() | {:read, :configured}
  def policy(:none, _facts), do: :off

  def policy({:some, _acquisition}, facts) do
    case Facts.read(facts, :configured) do
      {:ok, {:local, _chain}} -> :local
      {:ok, {:global, _chain}} -> :global
      {:ok, :off} -> :off
      asked -> asked
    end
  end

  @doc "A configured block time, when it is a positive integer of milliseconds."
  @spec block_time(term()) :: {:some, pos_integer()} | :none
  def block_time(block_time_ms) when is_integer(block_time_ms) and block_time_ms > 0,
    do: {:some, block_time_ms}

  def block_time(_block_time_ms), do: :none

  @doc "Whether an acquisition asks for the block's full transactions."
  @spec full?(acquisition()) :: boolean()
  def full?({:latest_block, :full}), do: true
  def full?({:latest_block, :header}), do: false
  def full?(:block_number), do: false

  @doc """
  How a provider's head answer is taken. Global policy checks it against the publication.
  Otherwise a request a publication guards (`:guarded`) is refused while the publication
  changes, and with no policy the answer passes. Local policy reads the clock (`:now_ms`),
  then the decoded header (`:header`, `{:ok, height, timestamp_s, header}` or `:invalid`),
  checks it against the bounds, and only then advances the floor (`:advance`, `:ok` or
  `{:error, reason}`).
  """
  @spec accept(mode(), bounds() | :none, Facts.t()) :: acceptance() | {:read, atom()}
  def accept(:global, _bounds, _facts), do: :check_published

  def accept(mode, bounds, facts) do
    case Facts.read(facts, :guarded) do
      {:ok, true} -> {:refuse, :publication_changing}
      {:ok, false} -> unguarded(mode, bounds, facts)
      asked -> asked
    end
  end

  @doc """
  How a fleet publication admits a protected request. It reads the publication's `:grant`
  first; only an unmanaged publication reads `:policy_mode` (`:global` or `:other`), and a
  request already under global policy is refused until the publication returns. A granted
  request serves the published number or header locally and fetches a full block.
  """
  @spec admit({:some, acquisition()} | :none, Facts.t()) :: admission() | {:read, atom()}
  def admit(:none, _facts), do: :continue

  def admit({:some, acquisition}, facts) do
    case Facts.read(facts, :grant) do
      {:ok, {:granted, _grant}} -> published(acquisition)
      {:ok, {:refused, :caller_abandoned}} -> {:close, :caller_abandoned}
      {:ok, {:refused, :deadline_exhausted}} -> {:close, :deadline_exhausted}
      {:ok, {:refused, reason}} -> {:refuse, reason}
      {:ok, :unmanaged} -> unmanaged(facts)
      asked -> asked
    end
  end

  @doc """
  Whether a fetched block is the published one: the same height, a hash that matches once
  lowercased (`:none` when the block's hash is not a string) and every transaction an object.
  """
  @spec published?(integer(), {:some, String.t()} | :none, term(), term(), term()) :: boolean()
  def published?(height, hash, transactions, published_height, published_hash) do
    same_height?(height, published_height) and same_hash?(hash, published_hash) and
      objects?(transactions)
  end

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

  defp unguarded(:off, _bounds, _facts), do: :pass

  defp unguarded(:local, bounds, facts) do
    case Facts.read(facts, :now_ms) do
      {:ok, now_ms} -> local_header(now_ms, bounds, facts)
      asked -> asked
    end
  end

  defp local_header(now_ms, {target, floor, max_age_ms}, facts) do
    case Facts.read(facts, :header) do
      {:ok, {:ok, height, timestamp_s, _header}} ->
        checked(check(height, timestamp_s, now_ms, target, floor, max_age_ms), facts)

      {:ok, :invalid} ->
        {:reject, :invalid_head_response}

      asked ->
        asked
    end
  end

  defp checked(:ok, facts) do
    case Facts.read(facts, :advance) do
      {:ok, :ok} -> :accept
      {:ok, {:error, reason}} -> {:reject, reason}
      asked -> asked
    end
  end

  defp checked({:error, reason}, _facts), do: {:reject, reason}

  defp acquires?({:some, _acquisition}), do: true
  defp acquires?(:none), do: false

  defp published(:block_number), do: {:serve_published, :number}
  defp published({:latest_block, :header}), do: {:serve_published, :header}
  defp published({:latest_block, :full}), do: :fetch_published

  defp unmanaged(facts) do
    case Facts.read(facts, :policy_mode) do
      {:ok, :global} -> {:refuse, :publication_pending}
      {:ok, :other} -> :continue
      asked -> asked
    end
  end

  # Heights compare by value, so an integer matches an equal float.
  defp same_height?(height, published_height), do: height == published_height

  defp same_hash?({:some, hash}, hash), do: true
  defp same_hash?(_hash, _published_hash), do: false

  defp objects?([]), do: true
  defp objects?([transaction | rest]) when is_map(transaction), do: objects?(rest)
  defp objects?(_transactions), do: false

  defp at_target?(_height, :none), do: true
  defp at_target?(height, {:some, height}), do: true
  defp at_target?(_height, {:some, _target}), do: false

  defp above_floor?(_height, :none), do: true
  defp above_floor?(height, {:some, floor}), do: height >= floor
end
