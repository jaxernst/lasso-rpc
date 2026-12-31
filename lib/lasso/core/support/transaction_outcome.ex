defmodule Lasso.Core.Support.TransactionOutcome do
  @moduledoc """
  Signed-transaction errors built from the rejection rules in
  `LassoCore.Classify.Transaction`, the evidence-lookup hash and the retained hints.
  """

  alias Lasso.Core.Support.ErrorResolution
  alias LassoCore.Classify.Transaction

  @spec classify(integer() | nil, binary() | nil) :: {:stop | :failover, atom()}
  defdelegate classify(code, message), to: Transaction

  @doc "Explicit error properties that bypass the generic classifier."
  @spec error_options(integer() | nil, binary() | nil) :: keyword()
  def error_options(code, message) do
    {action, reason} = Transaction.classify(code, message)

    [
      category: Transaction.category(action, reason),
      retriable?: action == :failover,
      breaker_penalty?: false
    ]
  end

  @doc "Project a transaction rejection into canonical attempt control properties."
  @spec resolve(integer() | nil, binary() | nil, keyword()) :: ErrorResolution.t()
  def resolve(code, message, opts) do
    struct!(
      ErrorResolution,
      code
      |> Transaction.resolution(message, opts[:data])
      |> Map.put(:scope, %{
        profile: opts[:profile],
        chain_id: opts[:chain_id],
        provider_id: opts[:provider_id]
      })
    )
  end

  @doc "Normalize a sendRaw transport failure without applying JSON-RPC code fallbacks."
  @spec transport_error(term(), keyword()) :: Lasso.JSONRPC.Error.t()
  def transport_error(%Lasso.JSONRPC.Error{} = error, opts) do
    resolution = resolve(error.code, error.message, Keyword.put(opts, :data, error.data))

    %{
      error
      | category: resolution.category,
        retriable?: resolution.retriable?,
        breaker_penalty?: false,
        resolution: resolution
    }
  end

  def transport_error({:rate_limit, _payload} = reason, opts) do
    error = Lasso.Core.Support.ErrorNormalizer.normalize(reason, opts)

    resolution = %{
      resolve(-32_005, "Rate limited by provider", opts)
      | category: :rate_limit,
        control_category: :rate_limit,
        baseline_category: :rate_limit
    }

    %{
      error
      | category: :rate_limit,
        retriable?: true,
        breaker_penalty?: false,
        resolution: resolution
    }
  end

  def transport_error({:upstream_request_budget_exhausted, _ms} = reason, opts),
    do: Lasso.Core.Support.ErrorNormalizer.normalize(reason, opts)

  def transport_error(reason, opts) do
    {code, message, payload} =
      case reason do
        {:server_error, payload} -> {-32_000, "Upstream server error", payload}
        {:client_error, payload} -> {-32_000, "Upstream rejected request", payload}
        :timeout -> {-32_004, "Upstream timeout", %{}}
        _ -> {-32_004, "Upstream transport failed", %{}}
      end

    payload = if is_map(payload), do: payload, else: %{}
    error = Lasso.Core.Transport.UpstreamResponse.gateway_error(payload[:body])

    {code, message, error_data, classification_message, rejection_body} =
      case error do
        {:ok, c, m, data} -> {c, m, data, m, nil}
        _ -> {code, message, nil, payload[:body] || message, payload[:body]}
      end

    resolution =
      resolve(
        code,
        classification_message,
        Keyword.merge(opts, http_status: payload[:status], data: error_data)
      )

    data = Map.merge(retry_hints(error_data), Map.take(payload, [:status]))

    data =
      case payload[:retry_after_ms] do
        delay when is_integer(delay) ->
          data |> Map.delete("retry_after_ms") |> Map.put(:retry_after_ms, delay)

        _ ->
          data
      end

    Lasso.JSONRPC.Error.new(
      code,
      message,
      [
        data: data,
        provider_id: opts[:provider_id],
        transport: opts[:transport],
        http_status: payload[:status],
        source: :transport,
        resolution: resolution,
        # Retain unknown plaintext only for masked observation. sendRaw's final
        # hint clears raw_response before either ingress can serialize it.
        raw_response: if(resolution.baseline_path == :other, do: rejection_body)
      ] ++
        [
          category: resolution.category,
          retriable?: resolution.retriable?,
          breaker_penalty?: false
        ]
    )
  end

  @doc "The matched table row retained without storing rejection text."
  @spec reason(Lasso.JSONRPC.Error.t()) :: atom()
  defdelegate reason(error), to: Transaction

  @doc "Preserve scalar upstream error data when adding Lasso's hints."
  @spec data_map(term()) :: map()
  def data_map(nil), do: %{}
  def data_map(data) when is_map(data), do: data
  def data_map(data), do: %{upstream_data: data}

  defp retry_hints(%{"retry_after_ms" => delay}) when is_integer(delay),
    do: %{"retry_after_ms" => delay}

  defp retry_hints(_data), do: %{}

  @doc "The retained, bounded Retry-After hint, if present."
  @spec retry_after(Lasso.JSONRPC.Error.t()) :: non_neg_integer() | nil
  def retry_after(%{data: data}) when is_map(data) do
    case data[:retry_after_ms] || data["retry_after_ms"] do
      delay when is_integer(delay) and delay >= 0 -> delay
      _ -> nil
    end
  end

  def retry_after(_), do: nil

  @doc "Hash for evidence lookup only; opaque chain-specific types pass through."
  @spec hash(term()) :: binary() | nil
  def hash(["0x" <> raw]) do
    case Base.decode16(raw, case: :mixed) do
      {:ok, bytes} -> "0x" <> Base.encode16(ExKeccak.hash_256(hash_payload(bytes)), case: :lower)
      :error -> nil
    end
  end

  def hash(_), do: nil

  # Decode only enough RLP to find the first item of an EIP-4844 network
  # wrapper. The signed payload's original bytes are hashed, never reencoded.
  defp hash_payload(<<3, outer::binary>> = bytes) do
    with {:ok, :list, body, <<>>} <- rlp_item(outer),
         {:ok, :list, _payload, rest} <- rlp_item(body) do
      <<3>> <> binary_part(body, 0, byte_size(body) - byte_size(rest))
    else
      _ -> bytes
    end
  end

  defp hash_payload(bytes), do: bytes

  defp rlp_item(<<tag, rest::binary>>) when tag in 0xC0..0xF7,
    do: take_item(:list, rest, tag - 0xC0)

  defp rlp_item(<<tag, rest::binary>>) when tag in 0xF8..0xFF do
    length_size = tag - 0xF7

    with <<length::binary-size(length_size), body::binary>> <- rest,
         do: take_item(:list, body, :binary.decode_unsigned(length))
  end

  defp rlp_item(_), do: :error

  defp take_item(kind, bytes, size) when size <= byte_size(bytes) do
    <<body::binary-size(size), rest::binary>> = bytes
    {:ok, kind, body, rest}
  end

  defp take_item(_, _, _), do: :error
end
