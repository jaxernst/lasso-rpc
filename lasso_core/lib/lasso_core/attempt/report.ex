defmodule LassoCore.Attempt.Report do
  @moduledoc """
  What a transport's report of its attempt means: the terminal it names, the wire reasons
  bounded to the attempt's vocabulary, the observation it becomes, which of two terminals
  stands, and whether a send may start.
  """

  alias LassoCore.Classify

  @fields [
    :certainty,
    :reason,
    :response_kind,
    :error_code,
    :error_category,
    :retry_after_ms,
    :io_duration_us,
    :elapsed_us,
    :censoring_boundary_us
  ]

  @doc """
  The terminal a transport reports, with its fields in the attempt's vocabulary. A transport
  failure that never left is a failure before dispatch; an error response is an application
  error in the canonical category.
  """
  @spec terminal(atom(), map()) :: {atom(), map()}
  def terminal(:transport_failure, %{certainty: :not_dispatched, reason: reason} = fields) do
    {:predispatch_failure,
     %{reason: transport_predispatch_reason(reason), elapsed_us: elapsed(fields)}}
  end

  def terminal(:response, %{response_kind: :error} = fields) do
    fields = Map.put(fields, :response_kind, :application_error)

    case fields do
      %{error_category: category} ->
        {:response, Map.put(fields, :error_category, Classify.application_category(category))}

      _uncategorized ->
        {:response, fields}
    end
  end

  def terminal(:transport_failure, %{reason: reason} = fields),
    do: {:transport_failure, Map.put(fields, :reason, transport_reason(reason))}

  def terminal(kind, fields), do: {kind, fields}

  defp elapsed(%{elapsed_us: elapsed_us}), do: elapsed_us
  defp elapsed(_fields), do: 0

  @doc "The attempt's reason for a failure the transport saw before dispatch."
  @spec predispatch_reason(atom()) :: atom()
  def predispatch_reason(reason)
      when reason in [
             :connect_failure,
             :pool_unavailable,
             :not_connected,
             :invalid_frame,
             :dial_refused
           ],
      do: reason

  def predispatch_reason(:encode_error), do: :encode
  def predispatch_reason(:request_build_error), do: :request_build
  def predispatch_reason(:stale_connection), do: :not_connected
  def predispatch_reason(_reason), do: :local

  defp transport_predispatch_reason(reason)
       when reason in [:network_error, :connection_error, :not_connected, :closed, :tls, :dns],
       do: :not_connected

  defp transport_predispatch_reason(reason) when reason in [:local_capacity, :pool_unavailable],
    do: :pool_unavailable

  defp transport_predispatch_reason(reason), do: predispatch_reason(reason)

  defp transport_reason(reason) when reason in [:timeout, :closed, :tls, :dns, :protocol],
    do: reason

  defp transport_reason(reason) when reason in [:network_error, :connection_error],
    do: :connection

  defp transport_reason(reason) when reason in [:rate_limited, :server_error, :client_error],
    do: :protocol

  defp transport_reason(_reason), do: :unknown

  @doc """
  The observation a transport's terminal becomes, keeping only the fields the attempt reads.
  """
  @spec observation(atom(), integer(), map()) :: map()
  def observation(kind, event_us, fields) do
    fields
    |> kept(@fields, %{})
    |> Map.put(:id, observation_id(kind))
    |> Map.put(:kind, kind)
    |> Map.put(:event_us, event_us)
  end

  defp kept(_fields, [], acc), do: acc

  defp kept(fields, [key | keys], acc) do
    case fields do
      %{^key => value} -> kept(fields, keys, Map.put(acc, key, value))
      _absent -> kept(fields, keys, acc)
    end
  end

  defp observation_id(:predispatch_failure), do: -10
  defp observation_id(:response), do: -11
  defp observation_id(:invalid_response), do: -12
  defp observation_id(:transport_failure), do: -13

  @doc """
  Which terminal an attempt holds after another arrives: the first stands, the same one again
  changes nothing, and a different one marks the first as conflicting.
  """
  @spec pair(:none | {:candidate, map()} | {:conflict, map()}, map()) ::
          {:candidate, map()} | {:conflict, map()}
  def pair(:none, candidate), do: {:candidate, candidate}
  def pair({:candidate, candidate}, candidate), do: {:candidate, candidate}
  def pair({:candidate, first}, _candidate), do: {:conflict, first}
  def pair({:conflict, first}, _candidate), do: {:conflict, first}

  @doc "Whether a send may start: an owner still alive, then a stamp before the cutoff."
  @spec send_start(:alive | :down, integer(), integer()) ::
          :ok | {:error, :owner_down | :deadline_expired}
  def send_start(:down, _event_us, _deadline_us), do: {:error, :owner_down}

  def send_start(:alive, event_us, deadline_us) when event_us >= deadline_us,
    do: {:error, :deadline_expired}

  def send_start(:alive, _event_us, _deadline_us), do: :ok

  @doc """
  The gate signal for a transport failure's certainty: one that may have left is ambiguous.
  """
  @spec signal(LassoCore.Ending.dispatch_certainty()) ::
          :not_dispatched | :ambiguous | :dispatched
  def signal(:not_dispatched), do: :not_dispatched
  def signal(:dispatched), do: :dispatched
  def signal(:indeterminate), do: :ambiguous

  @doc "What a dispatch signal answers once the cutoff has passed: a send start is refused."
  @spec late(:ambiguous | :dispatched | :not_dispatched) :: :ok | {:error, :deadline_expired}
  def late(:ambiguous), do: {:error, :deadline_expired}
  def late(_signal), do: :ok
end
