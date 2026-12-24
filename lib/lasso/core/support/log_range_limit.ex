defmodule Lasso.Core.Support.LogRangeLimit do
  @moduledoc """
  Converts `eth_getLogs` range and result limits into one client action.

  Provider wording and local response envelopes vary. An upstream's own limit
  differs between upstreams, so the pipeline tries the remaining candidates first
  and returns this error, whose action is to reduce the block range, only when
  none of them served the request. Lasso's local response cap applies to every
  upstream alike, so it is returned at once.
  """

  alias Lasso.Core.Support.ErrorClassification
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.Providers.AdapterHelpers

  @message "eth_getLogs result exceeds a range or size limit; reduce the block range"
  @provider_categories [:capability_violation, :invalid_params, :client_error]
  @patterns [
    "max block range",
    "maximum block range",
    "block range too large",
    "block range exceeded",
    "range too large",
    "range is too large",
    "ranges over",
    "query returned more than",
    "result set too large",
    "result limit exceeded",
    "too many results",
    "too many logs"
  ]
  @argument_validation_patterns [
    "invalid argument",
    "cannot unmarshal",
    "unable to decode",
    "invalid hex",
    "odd length hex",
    "hex string without 0x prefix",
    "invalid address",
    "wrong number of arguments",
    "missing value for required argument",
    "abi: cannot marshal"
  ]

  @spec translate(String.t(), term(), keyword()) ::
          {:ok, :upstream | :local, JError.t()}
          | :not_range_limit
          | {:capability_refusal, JError.t()}
  def translate(method, reason, opts \\ [])

  def translate("eth_getLogs", reason, opts) do
    error = JError.from(reason, opts)

    local? = local_response_too_large?(error)
    upstream? = not local? and provider_range_limit?(error)

    cond do
      upstream? and within_known_span?(opts) ->
        {:capability_refusal,
         JError.new(
           -32_006,
           "This provider cannot serve eth_getLogs for this block; history may not be retained",
           category: :capability_violation,
           retriable?: true,
           breaker_penalty?: false,
           provider_id: error.provider_id || Keyword.get(opts, :provider_id),
           source: :lasso,
           transport: error.transport || Keyword.get(opts, :transport),
           capacity_lease: error.capacity_lease
         )}

      local? or upstream? ->
        {:ok, if(local?, do: :local, else: :upstream),
         JError.new(-32_005, @message,
           data: range_advice(Keyword.get(opts, :capabilities)),
           category: :log_range_limit,
           retriable?: false,
           breaker_penalty?: false,
           provider_id: error.provider_id || Keyword.get(opts, :provider_id),
           source: error.source,
           transport: error.transport || Keyword.get(opts, :transport)
         )}

      true ->
        :not_range_limit
    end
  end

  def translate(_method, _reason, _opts), do: :not_range_limit

  @doc "The range error for a block range that every candidate's declared cap refuses."
  @spec declared_refusal(non_neg_integer()) :: JError.t()
  def declared_refusal(cap) do
    JError.new(-32_005, @message,
      data: Map.put(range_advice(nil), :max_block_range, cap),
      category: :log_range_limit,
      retriable?: false,
      breaker_penalty?: false,
      source: :lasso
    )
  end

  @doc """
  The retryable answer for a range that only providers due back soon take whole. `retry_after_ms`
  is when one is due, or absent when none gives a time.
  """
  @spec busy(non_neg_integer() | :none) :: JError.t()
  def busy(wait_ms) do
    data = %{reason: :log_range_providers_busy}

    JError.new(-32_005, "The providers that serve this eth_getLogs block range are busy; retry",
      data: if(wait_ms == :none, do: data, else: Map.put(data, :retry_after_ms, wait_ms)),
      category: :local_capacity_rejection,
      retriable?: true,
      breaker_penalty?: false,
      source: :lasso
    )
  end

  @doc """
  A range refusal that names a size that works now, `cap`, when it names none, and when the
  whole range is due back, `full_range_retry_after_ms`.
  """
  @spec works_now(JError.t(), pos_integer() | nil, non_neg_integer() | :none) :: JError.t()
  def works_now(%JError{data: data} = error, cap, wait_ms) do
    data = if is_integer(cap), do: Map.put_new(data, :max_block_range, cap), else: data

    data =
      if wait_ms == :none, do: data, else: Map.put(data, :full_range_retry_after_ms, wait_ms)

    %{error | data: data}
  end

  @doc "Keeps the smallest configured block cap, or uncapped narrowing advice."
  @spec keep_advice(JError.t() | nil, JError.t()) :: JError.t()
  def keep_advice(nil, error), do: error

  def keep_advice(previous, error) do
    case {Map.get(previous.data, :max_block_range), Map.get(error.data, :max_block_range)} do
      {nil, cap} when is_integer(cap) -> error
      {old, cap} when is_integer(cap) and cap < old -> error
      _ -> previous
    end
  end

  # Use the same span calculation as configured provider admission. Error text
  # cannot turn retained history (or another capability) into a request span cap.
  defp within_known_span?(opts) do
    case Keyword.get(opts, :params) do
      [%{"blockHash" => _hash}] ->
        true

      [filter] when is_map(filter) ->
        from = Map.get(filter, "fromBlock", "latest")
        to = Map.get(filter, "toBlock", "latest")
        context = Keyword.get(opts, :context, %{})

        case AdapterHelpers.compute_block_range(from, to, context) do
          {:ok, span} ->
            span == 0

          :error ->
            false
        end

      _ ->
        false
    end
  end

  defp range_advice(%{limits: %{max_block_range: cap}}) when is_integer(cap) and cap > 0,
    do: Map.put(range_advice(nil), :max_block_range, cap)

  defp range_advice(_capabilities),
    do: %{reason: :log_range_too_large, action: :reduce_block_range}

  @doc """
  Whether an upstream plan restriction refuses an eth_getLogs block range.

  The pipeline keeps such a refusal as the upstream's own capability error, so
  a caller that can narrow the range recognizes it here. A plan restriction
  without range wording, such as a method the plan excludes, does not qualify.
  """
  @spec plan_range_refusal?(term()) :: boolean()
  def plan_range_refusal?(%JError{code: code, message: message, data: data})
      when is_binary(message) do
    ErrorClassification.invalid_request_plan_restriction?(code, message, data) and
      message
      |> String.slice(0, 4_096)
      |> String.downcase()
      |> String.contains?(["block range" | @patterns])
  end

  def plan_range_refusal?(_reason), do: false

  defp local_response_too_large?(%JError{category: :local_capacity_rejection, data: data})
       when is_map(data) do
    Map.get(data, :reason) == :response_too_large or
      Map.get(data, "reason") == "response_too_large"
  end

  defp local_response_too_large?(_error), do: false

  defp provider_range_limit?(%JError{category: category, message: message} = error)
       when category in @provider_categories and is_binary(message) do
    bounded_message = message |> String.slice(0, 4_096) |> String.downcase()

    not ErrorClassification.invalid_request_plan_restriction?(error.code, message, error.data) and
      not Enum.any?(@argument_validation_patterns, &String.contains?(bounded_message, &1)) and
      Enum.any?(@patterns, &String.contains?(bounded_message, &1))
  end

  defp provider_range_limit?(_error), do: false
end
