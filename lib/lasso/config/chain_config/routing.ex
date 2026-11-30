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
  Builds a chain's routing from its `routes` and its providers' `role`, written as in a
  profile file, after `Lasso.Config.FileSchema` has checked their shape. Errors name the offending path relative
  to the chain. A chain with neither routes nor reserved providers has no routing.
  """
  @spec from_chain(map(), [Lasso.Config.ChainConfig.Provider.t()]) ::
          {:ok, t() | nil} | {:error, String.t(), String.t()}
  def from_chain(chain_data, providers) do
    reserved = for %{"role" => "reserved", "id" => id} <- chain_data["providers"] || [], do: id
    build(reserved, chain_data["routes"] || %{}, providers)
  end

  @doc "Why a key cannot name a route, or nil when it is a JSON-RPC method Lasso knows or `sends`."
  @spec key_error(term()) :: String.t() | nil
  def key_error(key) do
    unless key in @groups or key in MethodRegistry.all_methods() or
             key in MethodRegistry.send_methods(),
           do:
             "is not a route key: use a JSON-RPC method name Lasso knows, or sends for transaction submission"
  end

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
        [{mode, ids}] ->
          {:cont, {:ok, Map.put(acc, key, {Map.fetch!(@modes, mode), ids})}}

        _ ->
          {:halt, {:error, "routes.#{key}", "must set exactly one of only or prefer"}}
      end
    end)
  end

  @doc """
  Rejects routing that is malformed or that the chain's providers contradict. A route must be
  keyed by a JSON-RPC method or `sends` and be `only` or `prefer` a nonempty list of distinct
  provider IDs, and `reserved` a list of provider IDs. A route must not name a provider the
  chain does not have or one whose declared capabilities refuse the route's requests, and a
  reserved provider must have a route, or it would serve nothing. Every built routing is
  checked here before it is published, whether it came from a file, a runtime chain or a
  profile update.
  """
  @spec validate(t() | nil, [Lasso.Config.ChainConfig.Provider.t()]) ::
          :ok | {:error, String.t(), String.t()}
  def validate(nil, _providers), do: :ok

  def validate(%__MODULE__{} = routing, providers) do
    with :ok <- structure(routing), do: contradiction(routing, providers)
  end

  def validate(_routing, _providers),
    do: {:error, "routing", "expected a built routing or nil"}

  defp structure(%__MODULE__{reserved: reserved, routes: routes}) do
    cond do
      not ids?(reserved) ->
        {:error, "reserved", "expected a list of provider IDs"}

      not is_map(routes) ->
        {:error, "routes", "expected a mapping of route keys to routes"}

      true ->
        Enum.find_value(Enum.sort(routes), :ok, fn {key, route} -> route_error(key, route) end)
    end
  end

  defp route_error(key, route) do
    case {key_error(key), route} do
      {nil, {mode, ids}} when mode in [:only, :prefer] ->
        ids_error("routes.#{key}.#{mode}", ids)

      {nil, _route} ->
        {:error, "routes.#{key}", "must set exactly one of only or prefer"}

      {reason, _route} ->
        {:error, "routes." <> if(is_binary(key), do: key, else: inspect(key)), reason}
    end
  end

  defp ids_error(path, ids) do
    cond do
      not ids?(ids) -> {:error, path, "expected a list of provider IDs"}
      ids == [] -> {:error, path, "must name at least one provider"}
      Enum.uniq(ids) != ids -> {:error, path, "names a provider twice"}
      true -> nil
    end
  end

  defp ids?(ids), do: is_list(ids) and Enum.all?(ids, &(is_binary(&1) and &1 != ""))

  defp contradiction(routing, providers) do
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
