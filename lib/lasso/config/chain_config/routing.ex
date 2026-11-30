defmodule Lasso.Config.ChainConfig.Routing do
  @moduledoc """
  A chain's declared routing: which providers are reserved, and the routes that say who
  serves one kind of request.

  A reserved provider is out of the chain's general pool and serves only the routes that
  name it. A route is keyed by a JSON-RPC method name or by `sends`, and is either `only`
  the listed providers or `prefer` them and then the general pool, tried in the order
  written. One route applies to a request: its method's route if there is one, otherwise
  `sends` when the request carries a signed transaction.
  """

  alias Lasso.RPC.MethodRegistry
  alias Lasso.RPC.Providers.Capabilities

  defstruct reserved: [], routes: %{}

  @type mode :: :only | :prefer
  @type t :: %__MODULE__{
          reserved: [String.t()],
          routes: %{String.t() => {mode(), [String.t()]}}
        }
  @typedoc "The one route a request resolved to."
  @type route :: %{key: String.t(), mode: mode(), providers: [String.t()]}

  @groups ~w(sends)
  @modes %{"only" => :only, "prefer" => :prefer}

  @doc """
  Builds a YAML chain's routing from its `routes` and its providers' `role`, after
  `Lasso.Config.FileSchema` has checked their shape. Errors name the offending path relative
  to the chain. A chain with neither routes nor reserved providers has no routing.
  """
  @spec from_chain(map(), [Lasso.Config.ChainConfig.Provider.t()]) ::
          {:ok, t() | nil} | {:error, String.t(), String.t()}
  def from_chain(chain_data, providers) do
    reserved = for %{"role" => "reserved", "id" => id} <- chain_data["providers"] || [], do: id
    build(reserved, chain_data["routes"] || %{}, providers)
  end

  @doc """
  Builds a runtime chain's routing from its document form, `%{reserved: [...], routes: ...}`
  with routes written as in a profile file, under the same checks as a file. Routing already
  built, as `ConfigStore.get_chain/2` returns it, is checked against the chain's providers.
  """
  @spec from_document(term(), [Lasso.Config.ChainConfig.Provider.t()]) ::
          {:ok, t() | nil} | {:error, String.t(), String.t()}
  def from_document(nil, _providers), do: {:ok, nil}

  def from_document(%__MODULE__{} = routing, providers), do: checked(routing, providers)

  def from_document(document, providers) do
    with {:ok, document} <- Lasso.Config.FileSchema.validate_routing(document),
         do: build(document["reserved"] || [], document["routes"] || %{}, providers)
  end

  @doc "Whether a key names a route: a JSON-RPC method Lasso knows, or `sends`."
  @spec key?(term()) :: boolean()
  def key?(key),
    do:
      key in @groups or key in MethodRegistry.all_methods() or
        key in MethodRegistry.send_methods()

  defp build(reserved, routes, providers) do
    with {:ok, routes} <- routes(routes),
         do: checked(%__MODULE__{reserved: Enum.uniq(reserved), routes: routes}, providers)
  end

  defp checked(routing, providers) do
    routing = nonempty(routing)

    case validate(routing, providers) do
      :ok -> {:ok, routing}
      error -> error
    end
  end

  defp routes(routes) do
    Enum.reduce_while(Enum.sort(routes), {:ok, %{}}, fn {key, entry}, {:ok, acc} ->
      case Map.to_list(entry) do
        [{mode, [_ | _] = ids}] ->
          if Enum.uniq(ids) == ids,
            do: {:cont, {:ok, Map.put(acc, key, {Map.fetch!(@modes, mode), ids})}},
            else: {:halt, {:error, "routes.#{key}.#{mode}", "names a provider twice"}}

        [{mode, []}] ->
          {:halt, {:error, "routes.#{key}.#{mode}", "must name at least one provider"}}

        _ ->
          {:halt, {:error, "routes.#{key}", "must set exactly one of only or prefer"}}
      end
    end)
  end

  @doc """
  Rejects routing the chain's providers contradict: a route naming a provider the chain does
  not have, or one whose declared capabilities refuse the route's requests, and a reserved
  provider no route names, which would serve nothing.
  """
  @spec validate(t() | nil, [Lasso.Config.ChainConfig.Provider.t()]) ::
          :ok | {:error, String.t(), String.t()}
  def validate(nil, _providers), do: :ok

  def validate(%__MODULE__{} = routing, providers) do
    by_id = Map.new(providers, &{&1.id, &1})
    named = routing.routes |> Map.values() |> Enum.flat_map(&elem(&1, 1)) |> MapSet.new()

    route_error =
      Enum.find_value(Enum.sort(routing.routes), fn {key, {mode, ids}} ->
        Enum.find_value(ids, fn id ->
          case route_gap(Map.get(by_id, id), key) do
            nil -> nil
            reason -> {:error, "routes.#{key}.#{mode}", "names #{id}, which #{reason}"}
          end
        end)
      end)

    reserved_error =
      Enum.find_value(routing.reserved, fn id ->
        unless MapSet.member?(named, id),
          do:
            {:error, "providers.#{id}.role",
             "reserves #{id}, but no route names it, so it would serve nothing"}
      end)

    route_error || reserved_error || :ok
  end

  @doc "Whether a provider is reserved."
  @spec reserved?(t() | nil, String.t()) :: boolean()
  def reserved?(nil, _id), do: false
  def reserved?(%__MODULE__{reserved: reserved}, id), do: id in reserved

  @doc """
  The one route that applies to a request: its method's own, otherwise `sends` for a request
  that carries a signed transaction. Those are the registry's send methods and any unknown
  method whose params hold signed bytes (`class` `:raw_transaction_broadcast`), so a send
  route never lets signed bytes reach the general pool.
  """
  @spec route(t() | nil, String.t(), atom() | nil) :: route() | nil
  def route(nil, _method, _class), do: nil

  def route(%__MODULE__{routes: routes}, method, class) do
    key = if Map.has_key?(routes, method), do: method, else: group(method, class)

    case Map.fetch(routes, key) do
      {:ok, {mode, ids}} -> %{key: key, mode: mode, providers: ids}
      :error -> nil
    end
  end

  @doc "The method a route key's requests are checked against for declared refusals."
  @spec representative(String.t()) :: String.t()
  def representative("sends"), do: "eth_sendRawTransaction"
  def representative(method), do: method

  defp route_gap(nil, _key), do: "this chain does not have"

  defp route_gap(provider, key) do
    method = representative(key)

    if Capabilities.supports_method?(method, provider.capabilities) != :ok,
      do: "declares that it refuses #{method}"
  end

  defp group(_method, :raw_transaction_broadcast), do: "sends"

  defp group(method, _class),
    do: if(method in MethodRegistry.send_methods(), do: "sends")

  defp nonempty(%__MODULE__{reserved: [], routes: routes}) when map_size(routes) == 0, do: nil
  defp nonempty(routing), do: routing
end
