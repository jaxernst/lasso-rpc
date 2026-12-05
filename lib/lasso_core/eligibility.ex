defmodule LassoCore.Eligibility do
  @moduledoc """
  Which listed providers a selection may consider: the requested transport,
  ready circuit and rate-limit gates, archival and newHeads support, the request's exclusions,
  and the method capability fallback.

  A candidate is a map with `:id`, `:transports`, `:config` (with `:archival` and
  `:subscribe_new_heads`) and per-transport `:circuit_state` and `:rate_limited` maps. A full
  listing reads every gate; a routing listing keeps only the transports whose gates are ready;
  a ranked listing defers the gates to admission.
  """

  @type transport_filter :: LassoCore.Budget.transport() | :both | :any
  @type mode :: :full | :routing | :ranked

  @type filters :: %{
          transport: transport_filter(),
          include_half_open: boolean(),
          exclude_rate_limited: boolean(),
          requires_archival: boolean(),
          requires_subscribe_new_heads: boolean(),
          exclude: :none | {:some, [term()]}
        }

  @doc "The candidates the filters admit, in their order."
  @spec gate([map()], filters(), mode()) :: [map()]
  def gate(candidates, filters, mode),
    do: candidates |> narrow(filters, mode) |> admit(filters, mode)

  @doc """
  Each candidate with only the transports that support the method, dropping candidates with
  none. When no candidate supports it, each with the transports only a probe observation
  refuses, as their last resort; a declared refusal is never kept. Each entry is a candidate,
  its supporting transports and its transports only an observation refuses.
  """
  @spec capable([{map(), [LassoCore.Budget.transport()], [LassoCore.Budget.transport()]}]) :: [
          map()
        ]
  def capable(listed) do
    case :lists.flatmap(
           fn {candidate, supported, _observed} -> with_capable({candidate, supported}) end,
           listed
         ) do
      [] ->
        :lists.flatmap(
          fn {candidate, _supported, observed} -> with_capable({candidate, observed}) end,
          listed
        )

      capable ->
        capable
    end
  end

  @doc """
  Whether a ranked listing must read the deferred gates: when the method capability changed
  the candidate set, an open sibling transport could otherwise mask the fallback.
  """
  @spec resolve_gates?(mode(), [map()], [map()]) :: boolean()
  def resolve_gates?(:ranked, capable, gated), do: capable != gated
  def resolve_gates?(_mode, _capable, _gated), do: false

  defp with_capable({_candidate, []}), do: []
  defp with_capable({candidate, transports}), do: [%{candidate | transports: transports}]

  defp narrow(candidates, filters, :routing),
    do: :lists.map(fn candidate -> ready_transports(candidate, filters) end, candidates)

  defp narrow(candidates, _filters, _mode), do: candidates

  defp ready_transports(%{transports: transports} = candidate, filters) do
    ready = :lists.filter(fn transport -> ready?(candidate, transport, filters) end, transports)
    %{candidate | transports: ready}
  end

  defp ready?(
         %{circuit_state: circuits, rate_limited: limited},
         transport,
         %{include_half_open: half_open, exclude_rate_limited: exclude_limited}
       ) do
    circuit_ready?(Map.fetch!(circuits, transport), half_open) and
      (not exclude_limited or not Map.fetch!(limited, transport))
  end

  # Each rule filters what the one before it kept, so a malformed candidate fails on the
  # first rule that reads it.
  defp admit(candidates, %{exclude: exclude} = filters, mode) do
    offered = :lists.filter(fn candidate -> offered?(candidate, filters, mode) end, candidates)
    archival = :lists.filter(fn candidate -> archival?(candidate, filters) end, offered)
    subscribed = :lists.filter(fn candidate -> subscribes?(candidate, filters) end, archival)
    :lists.filter(fn candidate -> not excluded?(candidate, exclude) end, subscribed)
  end

  defp offered?(%{transports: transports} = candidate, %{transport: transport} = filters, mode),
    do: offers?(transports, transport) and gates_ready?(candidate, filters, mode)

  defp offers?(transports, :http), do: :lists.member(:http, transports)
  defp offers?(transports, :ws), do: :lists.member(:ws, transports)
  defp offers?(transports, :both), do: transports != []
  defp offers?(transports, :any), do: transports != []

  defp gates_ready?(%{rate_limited: limited} = candidate, filters, :full),
    do: circuits_ready?(candidate, filters) and limits_ok?(limited, filters)

  defp gates_ready?(_candidate, _filters, _mode), do: true

  defp circuits_ready?(%{circuit_state: circuits}, %{
         transport: :http,
         include_half_open: half_open
       }),
       do: circuit_ready?(Map.fetch!(circuits, :http), half_open)

  defp circuits_ready?(%{circuit_state: circuits}, %{transport: :ws, include_half_open: half_open}),
       do: circuit_ready?(Map.fetch!(circuits, :ws), half_open)

  defp circuits_ready?(%{circuit_state: circuits, transports: transports}, filters),
    do:
      ready_on?(:http, transports, circuits, filters) or
        ready_on?(:ws, transports, circuits, filters)

  defp ready_on?(transport, transports, circuits, %{include_half_open: half_open}),
    do:
      :lists.member(transport, transports) and
        circuit_ready?(Map.fetch!(circuits, transport), half_open)

  defp circuit_ready?(:closed, _half_open), do: true
  defp circuit_ready?(:half_open, half_open), do: half_open
  defp circuit_ready?(_state, _half_open), do: false

  defp limits_ok?(_limited, %{exclude_rate_limited: false}), do: true
  defp limits_ok?(limited, %{transport: :http}), do: not Map.fetch!(limited, :http)
  defp limits_ok?(limited, %{transport: :ws}), do: not Map.fetch!(limited, :ws)

  defp limits_ok?(limited, %{transport: :both}),
    do: not Map.fetch!(limited, :http) and not Map.fetch!(limited, :ws)

  defp limits_ok?(limited, %{transport: :any}),
    do: not Map.fetch!(limited, :http) or not Map.fetch!(limited, :ws)

  defp archival?(_candidate, %{requires_archival: false}), do: true
  defp archival?(%{config: config}, _filters), do: Map.fetch!(config, :archival) != false

  defp subscribes?(_candidate, %{requires_subscribe_new_heads: false}), do: true

  defp subscribes?(%{config: config}, _filters),
    do: Map.fetch!(config, :subscribe_new_heads) == true

  defp excluded?(_candidate, :none), do: false
  defp excluded?(%{id: id}, {:some, ids}), do: :lists.member(id, ids)
end
