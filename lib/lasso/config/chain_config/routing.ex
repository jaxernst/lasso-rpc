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
  @shape "must be {only: [...]} or {prefer: [...]}"

  @doc """
  Builds a YAML chain's routing from its `routes` and its providers' `role`, rejecting what
  is malformed and what contradicts the chain's providers. Errors name the offending path
  relative to the chain. A chain with neither routes nor reserved providers has no routing.
  """
  @spec from_chain(map(), [Lasso.Config.ChainConfig.Provider.t()]) ::
          {:ok, t() | nil} | {:error, String.t(), String.t()}
  def from_chain(chain_data, providers) do
    reserved = for %{"role" => "reserved", "id" => id} <- chain_data["providers"] || [], do: id

    with {:ok, routes} <- routes(Map.get(chain_data, "routes", %{})) do
      routing = nonempty(%__MODULE__{reserved: reserved, routes: routes})

      case validate(routing, providers) do
        :ok -> {:ok, routing}
        error -> error
      end
    end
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

  defp routes(routes) when is_map(routes) do
    routes
    |> Enum.sort()
    |> Enum.reduce_while({:ok, %{}}, fn {key, value}, {:ok, acc} ->
      case route_entry(to_string(key), value) do
        {:ok, route} -> {:cont, {:ok, Map.put(acc, to_string(key), route)}}
        error -> {:halt, error}
      end
    end)
  end

  defp routes(_), do: {:error, "routes", "must be a mapping keyed by method name or sends"}

  defp route_entry(key, value) do
    path = "routes." <> key

    cond do
      not route_key?(key) ->
        {:error, path,
         "is not a route key: use a JSON-RPC method name Lasso knows, or sends for transaction submission"}

      not is_map(value) ->
        {:error, path, @shape}

      true ->
        case Map.new(value, fn {mode, ids} -> {to_string(mode), ids} end) do
          %{"only" => _, "prefer" => _} ->
            {:error, path, "sets both only and prefer; a route is one or the other"}

          %{} = entry when map_size(entry) == 1 ->
            [{mode, ids}] = Map.to_list(entry)

            with {:ok, mode} <- mode(mode, path),
                 {:ok, ids} <- names(ids, "#{path}.#{mode}") do
              {:ok, {mode, ids}}
            end

          _ ->
            {:error, path, @shape}
        end
    end
  end

  defp route_key?(key),
    do:
      key in @groups or key in MethodRegistry.all_methods() or
        key in MethodRegistry.send_methods()

  defp mode(mode, path) do
    case Map.fetch(@modes, mode) do
      {:ok, mode} -> {:ok, mode}
      :error -> {:error, path, @shape}
    end
  end

  defp names([_ | _] = ids, path) do
    cond do
      not Enum.all?(ids, &is_binary/1) -> {:error, path, "must list provider names"}
      Enum.uniq(ids) != ids -> {:error, path, "names a provider twice"}
      true -> {:ok, ids}
    end
  end

  defp names([], path), do: {:error, path, "must name at least one provider"}
  defp names(_ids, path), do: {:error, path, "must list provider names"}

  defp nonempty(%__MODULE__{reserved: [], routes: routes}) when map_size(routes) == 0, do: nil
  defp nonempty(routing), do: routing
end
