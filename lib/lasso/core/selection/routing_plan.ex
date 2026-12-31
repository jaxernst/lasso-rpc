defmodule Lasso.RPC.RoutingPlan do
  @moduledoc false

  @enforce_keys [
    :profile,
    :chain_id,
    :generation,
    :providers,
    :provider_priorities,
    :head_scope
  ]
  defstruct @enforce_keys ++
              [
                scope: :system,
                routing: nil,
                route: nil,
                refused: [],
                retry_null_latest: false,
                verify_logs: "off",
                verify_logs_sample: 1,
                try_hung_providers_last: false
              ]

  alias Lasso.Config.ChainConfig.Routing
  alias Lasso.RPC.Providers.Capabilities
  alias LassoCore.MethodKind

  @type provider :: %{
          required(:id) => String.t(),
          required(:instance_id) => String.t(),
          required(:routing_instance_id) => String.t(),
          required(:config) => map(),
          required(:priority) => non_neg_integer(),
          required(:capabilities) => map() | nil,
          required(:history_from) => Lasso.RPC.HistoryFrom.t(),
          required(:subscribe_new_heads) => boolean(),
          required(:observes_heads?) => boolean(),
          required(:transports) => [:http | :ws],
          required(:head_freshness_ms) => %{http: pos_integer(), ws: pos_integer()}
        }

  @type t :: %__MODULE__{
          profile: String.t(),
          scope: Lasso.Config.ProfileMeta.scope(),
          chain_id: pos_integer(),
          generation: non_neg_integer(),
          providers: [provider()],
          provider_priorities: %{String.t() => non_neg_integer()},
          head_scope: Lasso.Observations.HeadScope.t(),
          routing: Routing.t() | nil,
          route: Routing.route() | nil,
          refused: [provider()],
          retry_null_latest: boolean(),
          verify_logs: String.t(),
          verify_logs_sample: pos_integer(),
          try_hung_providers_last: boolean()
        }

  @doc """
  Narrows a plan to the providers one request may reach, recording the route it resolved
  to. `only` keeps the listed providers in written order; `prefer` puts them first and then
  the general pool; with no route the general pool serves it. A reserved provider appears
  only where a route names it, and a provider whose declared capabilities refuse a routed
  method moves to `refused`. `class` is the request's execution safety, classified from the method
  when not given.
  """
  @spec for_request(t(), String.t(), atom() | nil) :: t()
  def for_request(plan, method, class \\ nil)
  def for_request(%__MODULE__{routing: nil} = plan, _method, _class), do: plan

  def for_request(%__MODULE__{} = plan, method, class) when is_binary(method) do
    class = class || elem(MethodKind.classify(method), 0)

    case Routing.route(plan.routing, method, class) do
      nil ->
        general_pool(plan)

      %{mode: mode, providers: ids} = route ->
        listed = for id <- ids, provider <- plan.providers, provider.id == id, do: provider
        pool = if mode == :prefer, do: Enum.reject(pool(plan), &(&1.id in ids)), else: []

        {providers, refused} =
          Enum.split_with(
            listed ++ pool,
            &(Capabilities.supports_method?(method, &1.capabilities) == :ok)
          )

        %{project(plan, providers) | route: route, refused: refused}
    end
  end

  @doc """
  Whether declared capabilities alone keep the route from serving its method. A listed provider
  the plan doesn't hold may return, so its absence is not a refusal.
  """
  @spec route_refused?(t()) :: boolean()
  def route_refused?(%__MODULE__{providers: [], route: %{providers: ids}, refused: refused}) do
    refused_ids = Enum.map(refused, & &1.id)
    Enum.all?(ids, &(&1 in refused_ids))
  end

  def route_refused?(%__MODULE__{}), do: false

  @doc "The provider the route reaches but its declared capabilities refuse, or nil."
  @spec refused(t(), String.t()) :: provider() | nil
  def refused(%__MODULE__{refused: refused}, id), do: Enum.find(refused, &(&1.id == id))

  @doc "The plan narrowed to the chain's general pool: every provider that is not reserved."
  @spec general_pool(t()) :: t()
  def general_pool(%__MODULE__{routing: nil} = plan), do: plan
  def general_pool(%__MODULE__{} = plan), do: %{project(plan, pool(plan)) | route: nil}

  @doc """
  The plan narrowed to the providers one source may use for every method in `methods`,
  ordered by the first method's route.
  """
  @spec for_requests(t(), [String.t(), ...]) :: t()
  def for_requests(%__MODULE__{} = plan, [method | others]) do
    narrowed = for_request(plan, method)

    reachable =
      Enum.reduce(others, narrowed.providers, fn other, providers ->
        allowed = MapSet.new(for_request(plan, other).providers, & &1.id)
        Enum.filter(providers, &MapSet.member?(allowed, &1.id))
      end)

    project(narrowed, reachable)
  end

  @doc """
  Puts a route's listed items first, in the order written, keeping the given order for the
  rest. With no route the order is unchanged.
  """
  @spec route_first(t(), [item], (item -> String.t())) :: [item] when item: term()
  def route_first(%__MODULE__{route: nil}, items, _id), do: items

  def route_first(%__MODULE__{route: %{providers: ids}}, items, id) do
    positions = ids |> Enum.with_index() |> Map.new()

    items
    |> Enum.map(fn item ->
      case Map.fetch(positions, id.(item)) do
        {:ok, position} -> {item, {:listed, position}}
        :error -> {item, :unlisted}
      end
    end)
    |> LassoCore.Rank.listed_first()
  end

  @doc "The route's metadata for responses and errors: its key, mode and listed providers."
  @spec route_metadata(t()) :: map() | nil
  def route_metadata(%__MODULE__{route: nil}), do: nil

  def route_metadata(%__MODULE__{route: route} = plan) do
    present = MapSet.new(plan.providers, & &1.id)
    metadata = %{key: route.key, mode: Atom.to_string(route.mode), providers: route.providers}

    case Enum.reject(route.providers, &MapSet.member?(present, &1)) do
      [] -> metadata
      unavailable -> Map.put(metadata, :unavailable_providers, unavailable)
    end
  end

  defp pool(plan), do: Enum.reject(plan.providers, &Routing.reserved?(plan.routing, &1.id))

  defp project(plan, providers) do
    %{
      plan
      | providers: providers,
        provider_priorities: Map.take(plan.provider_priorities, Enum.map(providers, & &1.id))
    }
  end
end
