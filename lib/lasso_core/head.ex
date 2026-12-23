defmodule LassoCore.Head do
  @moduledoc """
  Head judgement: which requests acquire a recent block, how a fleet publication admits them,
  whether a fetched block is the published one, how old a head may be, which height a retry
  pins, and whether a provider's header is eligible against the request's target and floor.
  Heights are block numbers. Block timestamps are Unix seconds and the
  clock they are judged against is Unix milliseconds, the domain block timestamps use, not a
  request-relative time. Floor storage and its atomic advance stay with the shell.
  """

  @future_tolerance_ms 15_000
  @default_block_time_ms 12_000
  @slot_run 3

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
          | {:close, LassoCore.Ending.stop_reason()}
          | {:refuse, term()}

  @doc "What a request acquires: a block number, or the latest block by number."
  @spec acquisition(term(), term()) :: {:some, acquisition()} | :none
  def acquisition("eth_blockNumber", []), do: {:some, :block_number}
  def acquisition("eth_getBlockByNumber", ["latest", true]), do: {:some, {:latest_block, :full}}

  def acquisition("eth_getBlockByNumber", ["latest", false]),
    do: {:some, {:latest_block, :header}}

  def acquisition(_method, _params), do: :none

  @doc "What a request acquires under head policy: only client requests acquire."
  @spec protected(:client | :system, term(), term()) :: {:some, acquisition()} | :none
  def protected(:client, method, params), do: acquisition(method, params)
  def protected(_origin, _method, _params), do: :none

  @typedoc "The head policy a request runs under."
  @type mode :: :off | :local | :global

  @typedoc """
  How a provider's head answer is taken: checked against the publication, refused while a
  publication changes, passed through with no policy, or checked by its header.
  """
  @type acceptance ::
          :check_published
          | {:refuse, :publication_changing}
          | :pass
          | :check_header

  @type floor_snapshot :: %{
          height: non_neg_integer() | nil,
          epoch: map()
        }
  @type floor_bounds :: {floor_snapshot() | :unavailable, pos_integer(), pos_integer()}

  @typedoc "A local policy's target height, floor and maximum head age."
  @type bounds :: {height(), height() | floor_bounds(), pos_integer()}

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
  Otherwise a request a publication guards is refused while the publication changes, with no
  policy the answer passes, and local policy checks the answer's header with `header/3`.
  """
  @spec accept(mode(), boolean()) :: acceptance()
  def accept(:global, _guarded?), do: :check_published
  def accept(_mode, true), do: {:refuse, :publication_changing}
  def accept(:off, false), do: :pass
  def accept(:local, false), do: :check_header

  @doc """
  Whether local policy takes a decoded header (`{:ok, height, timestamp_s, header}` or
  `:invalid`) at `now_ms` within the bounds. A header that passes advances the floor, and is
  accepted only once the corresponding advance or reseat succeeds.
  """
  @spec header(integer(), {:ok, integer(), integer(), term()} | :invalid, bounds()) ::
          :advance | :reseat | {:reject, term()}
  def header(_now_ms, :invalid, _bounds), do: {:reject, :invalid_head_response}

  def header(now_ms, {:ok, height, timestamp_s, _header}, {target, floor, max_age_ms}) do
    case check(height, timestamp_s, now_ms, target, floor, max_age_ms) do
      {:error, reason} -> {:reject, reason}
      action -> action
    end
  end

  @doc """
  How a fleet publication admits a protected request given the publication's grant. Only an
  unmanaged publication reads the request's policy mode, and a request already under global
  policy is refused until the publication returns. A granted request serves the published
  number or header locally and fetches a full block.
  """
  @spec admit(
          acquisition(),
          {:granted, term()} | {:refused, atom()} | :unmanaged,
          :global | :other
        ) ::
          admission()
  def admit(acquisition, {:granted, _grant}, _policy_mode), do: published(acquisition)
  def admit(_acquisition, {:refused, :caller_abandoned}, _mode), do: {:close, :caller_abandoned}

  def admit(_acquisition, {:refused, :deadline_exhausted}, _mode),
    do: {:close, :deadline_exhausted}

  def admit(_acquisition, {:refused, reason}, _mode), do: {:refuse, reason}
  def admit(_acquisition, :unmanaged, :global), do: {:refuse, :publication_pending}
  def admit(_acquisition, :unmanaged, :other), do: :continue

  @doc """
  Whether a fetched block is the published one: the same height, a hash that matches once
  lowercased (`:none` when the block's hash is not a string) and every transaction an object.
  """
  @spec published?(integer(), {:some, String.t()} | :none, term(), term(), term()) :: boolean()
  def published?(height, hash, transactions, published_height, published_hash) do
    same_height?(height, published_height) and same_hash?(hash, published_hash) and
      is_list(transactions) and
      :lists.all(fn transaction -> is_map(transaction) end, transactions)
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

  @doc "A retry pins the floor only while the floor is still within its lifetime."
  @spec target(:first | :retry, integer(), floor_bounds()) :: height()
  def target(:first, _now_ms, _bounds), do: :none

  def target(:retry, now_ms, {%{height: height, epoch: epoch}, block_time, agreement_window})
      when is_integer(height) do
    if expired?(epoch, now_ms, block_time + agreement_window), do: :none, else: {:some, height}
  end

  def target(:retry, _now_ms, _bounds), do: :none

  defp check(height, timestamp_s, now_ms, target, floor, max_age_ms) do
    timestamp_ms = timestamp_s * 1_000
    action = floor_action(height, timestamp_ms, now_ms, floor)

    cond do
      not at_target?(height, target) -> {:error, :target_mismatch}
      action == :refuse -> {:error, :head_regression}
      timestamp_ms > now_ms + @future_tolerance_ms -> {:error, :head_in_future}
      now_ms - timestamp_ms > max_age_ms -> {:error, :head_too_old}
      true -> action
    end
  end

  defp floor_action(
         height,
         timestamp,
         now,
         {%{height: floor, epoch: epoch}, block_time, agreement}
       )
       when is_integer(floor) and height < floor do
    window = block_time + agreement
    floor_timestamp = Map.get(epoch, :block_timestamp_ms)

    if expired?(epoch, now, window) and
         ((not future_at_install?(epoch) and now - timestamp < window) or
            (is_integer(floor_timestamp) and timestamp > floor_timestamp)),
       do: :reseat,
       else: :refuse
  end

  defp floor_action(height, _timestamp, _now, {:some, floor}) when height < floor, do: :refuse
  defp floor_action(_height, _timestamp, _now, _floor), do: :advance

  defp future_at_install?(%{block_timestamp_ms: timestamp, installed_at_ms: installed})
       when is_integer(timestamp) and is_integer(installed),
       do: timestamp > installed

  defp future_at_install?(_epoch), do: false

  defp expired?(%{block_timestamp_ms: timestamp, installed_at_ms: installed}, now, window)
       when is_integer(timestamp) and timestamp <= installed and timestamp <= now,
       do: now - timestamp > window

  defp expired?(%{installed_at_ms: installed}, now, window) when is_integer(installed),
    do: now - installed > window

  defp expired?(_epoch, _now, _window), do: false

  @doc """
  The slot run a head accepted at `now_ms` with timestamp `timestamp_ms` carries from the floor
  it replaces, as `{spacing_ms, run, lead_ms}`. One block at the floor's spacing extends the run,
  one block at another spacing starts a run, several blocks at exactly that spacing each keep
  it, and anything else clears it. `lead_ms` is the most any head in the run arrived before its
  own timestamp by the host clock.
  """
  @spec slot_run(term(), non_neg_integer(), integer(), integer()) ::
          {integer(), non_neg_integer(), non_neg_integer()}
  def slot_run({floor, floor_ms, {spacing, run, lead}}, height, timestamp_ms, now_ms)
      when is_integer(floor) and is_integer(floor_ms) do
    gap = timestamp_ms - floor_ms
    lead = max(lead, timestamp_ms - now_ms)

    cond do
      height == floor + 1 and gap == spacing -> {spacing, run + 1, lead}
      height == floor + 1 -> {gap, 1, max(0, timestamp_ms - now_ms)}
      height > floor + 1 and gap == (height - floor) * spacing -> {spacing, run, lead}
      true -> {0, 0, 0}
    end
  end

  def slot_run(_floor, _height, _timestamp_ms, _now_ms), do: {0, 0, 0}

  @doc """
  The age of the accepted head when it may answer a block number with no provider call: its
  last three single-block steps share one spacing of a second or more, at least two
  voters of a qualified, fresh majority reported its exact header, it is not below that
  majority's reference, and the clock is past its timestamp and before its next slot less a
  margin (250 ms, or 1 s for 12 s slots) and the run's lead.
  """
  @spec hold(integer(), {non_neg_integer(), integer(), term()}, non_neg_integer(), height()) ::
          height()
  def hold(now_ms, {height, timestamp_ms, {spacing, run, lead}}, voters, {:some, reference})
      when run >= @slot_run and spacing >= 1_000 and voters >= 2 and height >= reference and
             timestamp_ms <= now_ms do
    margin = if spacing >= 12_000, do: 1_000, else: 250

    if now_ms < timestamp_ms + spacing - margin - lead,
      do: {:some, now_ms - timestamp_ms},
      else: :none
  end

  def hold(_now_ms, _head, _voters, _reference), do: :none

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

  defp published(:block_number), do: {:serve_published, :number}
  defp published({:latest_block, :header}), do: {:serve_published, :header}
  defp published({:latest_block, :full}), do: :fetch_published

  # Heights compare by value, so an integer matches an equal float.
  defp same_height?(height, published_height), do: height == published_height

  defp same_hash?({:some, hash}, hash), do: true
  defp same_hash?(_hash, _published_hash), do: false

  defp at_target?(_height, :none), do: true
  defp at_target?(height, {:some, height}), do: true
  defp at_target?(_height, {:some, _target}), do: false
end
