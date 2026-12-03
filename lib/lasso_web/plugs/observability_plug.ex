defmodule LassoWeb.Plugs.ObservabilityPlug do
  @moduledoc """
  Plug to handle observability metadata opt-in for HTTP requests.

  Parses the `include_meta` option from query params or headers and
  stores the preference in conn.assigns for later injection of metadata
  into the response.

  ## Options

  Query parameter:
  - `include_meta=headers` - Include metadata in X-Lasso-* response headers
  - `include_meta=body` - Include metadata inline in JSON-RPC response body

  Header:
  - `X-Lasso-Include-Meta: headers|body`

  ## Usage

      plug LassoWeb.Plugs.ObservabilityPlug
  """

  import Plug.Conn

  alias Lasso.RPC.RequestContext

  def init(opts), do: opts

  def call(conn, _opts) do
    include_meta_option = parse_include_meta_option(conn)

    conn
    |> assign(:include_meta, include_meta_option)
    |> assign(:observability_enabled, include_meta_option != :none)
  end

  @doc """
  Injects metadata into the response based on include_meta preference.

  Called after the request has been processed and context is complete.
  """
  def inject_metadata(conn, request_context) do
    case conn.assigns[:include_meta] do
      :headers ->
        inject_metadata_headers(conn, request_context)

      :body ->
        # Body injection happens in the controller/response serialization
        # We just store the context for later access
        assign(conn, :lasso_meta, build_metadata(request_context))

      _ ->
        conn
    end
  end

  @doc """
  Lists each batch entry's metadata in response order when headers were requested, with `nil`
  for an entry Lasso answered without a request context, such as an invalid entry.
  """
  def inject_batch_metadata(%{assigns: %{include_meta: :headers}} = conn, contexts) do
    case for %RequestContext{request_id: id} <- contexts, do: id do
      [] ->
        conn

      request_ids ->
        put_metadata_headers(conn, request_ids, Enum.map(contexts, &batch_entry_metadata/1))
    end
  end

  def inject_batch_metadata(conn, _contexts), do: conn

  @doc """
  Enriches a JSON-RPC response map with lasso_meta field.

  Used when include_meta=body is requested.
  """
  def enrich_response_body(response_map, nil), do: response_map

  def enrich_response_body(response_map, %RequestContext{} = request_context) do
    metadata = build_metadata(request_context)
    Map.put(response_map, "lasso_meta", metadata)
  end

  @doc """
  Adds `lasso_meta` to an encoded JSON-RPC response object without decoding it, so
  an upstream's result keeps its bytes and is never expanded on the heap. Bytes that
  already mention `lasso_meta`, such as an upstream that is itself a Lasso endpoint,
  are decoded so the member is replaced rather than repeated.
  """
  def enrich_response_bytes(bytes, nil), do: bytes

  def enrich_response_bytes(bytes, %RequestContext{} = request_context) do
    case :binary.match(bytes, ~s("lasso_meta")) do
      :nomatch ->
        append_metadata(bytes, request_context)

      _found ->
        bytes
        |> Jason.decode!()
        |> enrich_response_body(request_context)
        |> Jason.encode!()
    end
  end

  # Private helpers

  defp append_metadata(bytes, request_context) do
    object = String.trim_trailing(bytes)
    body = binary_part(object, 0, byte_size(object) - 1)
    separator = if String.trim_trailing(body) == "{", do: "", else: ","

    IO.iodata_to_binary([
      body,
      separator,
      ~s("lasso_meta":),
      Jason.encode_to_iodata!(build_metadata(request_context)),
      "}"
    ])
  end

  defp parse_include_meta_option(conn) do
    # Check query parameter first
    query_option = conn.query_params["include_meta"]

    # Fall back to header
    header_option =
      case get_req_header(conn, "x-lasso-include-meta") do
        [value | _] -> value
        _ -> nil
      end

    option = query_option || header_option

    case option do
      "headers" -> :headers
      "body" -> :body
      "none" -> :none
      nil -> :none
      _ -> :none
    end
  end

  defp inject_metadata_headers(conn, request_context),
    do: put_metadata_headers(conn, [request_context.request_id], build_metadata(request_context))

  # The request ID header survives metadata too large to encode.
  defp put_metadata_headers(conn, request_ids, metadata) do
    conn = put_resp_header(conn, "x-lasso-request-id", Enum.join(request_ids, ", "))

    case Lasso.RPC.Observability.encode_metadata_for_header(metadata) do
      {:ok, encoded} -> put_resp_header(conn, "x-lasso-meta", encoded)
      {:error, :too_large} -> conn
    end
  end

  defp batch_entry_metadata(%RequestContext{} = context), do: build_metadata(context)
  defp batch_entry_metadata(nil), do: nil

  defp build_metadata(request_context) do
    Lasso.RPC.Observability.build_client_metadata(request_context)
  end
end
