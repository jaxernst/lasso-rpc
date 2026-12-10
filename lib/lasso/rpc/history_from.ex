defmodule Lasso.RPC.HistoryFrom do
  @moduledoc "A provider's declared lower bound per historical resource."

  alias Lasso.RPC.RequestFacts

  @resources [:state, :logs, :blocks, :trace, :debug]
  @type depth :: :genesis | {:block, non_neg_integer()} | {:age, non_neg_integer()}
  @type t :: %{optional(atom()) => depth()}

  @spec parse(term()) :: {:ok, t()} | {:error, String.t()}
  def parse(value) do
    case depth(value) do
      {:ok, depth} -> {:ok, Map.new(@resources, &{&1, depth})}
      :error when is_map(value) and map_size(value) > 0 -> parse_resources(value)
      :error -> {:error, "expected genesis, {block: N}, {age: N}, or a resource map"}
    end
  end

  defp parse_resources(value) do
    Enum.reduce_while(value, {:ok, %{}}, fn {key, value}, {:ok, parsed} ->
      resource = Enum.find(@resources, &(key in [&1, Atom.to_string(&1)]))

      case {resource, depth(value)} do
        {nil, _} ->
          {:halt, {:error, "unknown history resource #{inspect(key)}"}}

        {resource, {:ok, depth}} ->
          {:cont, {:ok, Map.put(parsed, resource, depth)}}

        {_resource, :error} ->
          {:halt, {:error, "#{key} must be genesis, {block: N}, or {age: N}"}}
      end
    end)
  end

  defp depth(value) when value in [:genesis, "genesis"], do: {:ok, :genesis}

  defp depth(value) when is_map(value) and map_size(value) == 1 do
    case Map.to_list(value) do
      [{key, 0}] when key in [:block, "block"] ->
        {:ok, :genesis}

      [{key, n}] when key in [:block, "block"] and is_integer(n) and n > 0 ->
        {:ok, {:block, n}}

      [{key, n}] when key in [:age, "age"] and is_integer(n) and n >= 0 ->
        {:ok, {:age, n}}

      _ ->
        :error
    end
  end

  defp depth(_value), do: :error

  @spec of_capabilities(map() | nil) :: t()
  def of_capabilities(%{limits: %{history_from: value}}), do: declaration(value)
  def of_capabilities(%{"limits" => %{"history_from" => value}}), do: declaration(value)
  def of_capabilities(_capabilities), do: %{}

  defp declaration(value) do
    case parse(value) do
      {:ok, declaration} -> declaration
      {:error, _} -> %{}
    end
  end

  @spec resource(atom() | nil, String.t()) :: atom() | nil
  def resource(:proofs, _method), do: :state
  def resource(:receipts, _method), do: :blocks
  def resource(:traces, "debug_" <> _), do: :debug
  def resource(:traces, _method), do: :trace
  def resource(resource, _method), do: resource

  @spec request(LassoCore.Analysis.block_facts(), String.t(), integer() | nil) :: tuple() | nil
  def request(%{resource: class, block: {:hash, :unknown}}, method, _head),
    do: {resource(class, method), :hash}

  def request(%{resource: class} = facts, method, head) do
    case RequestFacts.lowest_fixed_height(facts) do
      {:ok, height} -> {resource(class, method), height, head}
      _ -> nil
    end
  end

  def request(nil, _method, _head), do: nil

  @spec serves?(t(), tuple() | nil) :: boolean()
  def serves?(declared, {resource, height, head}) do
    case Map.get(declared, resource) do
      {:block, first} -> height >= first
      {:age, age} when is_integer(head) -> head - height <= age
      _ -> true
    end
  end

  def serves?(_declared, _request), do: true

  @spec defer_hash?(t(), tuple() | nil) :: boolean()
  def defer_hash?(declared, {resource, :hash}), do: is_tuple(Map.get(declared, resource))
  def defer_hash?(_declared, _request), do: false

  @spec hints(t(), String.t()) :: map()
  def hints(declared, _method) when map_size(declared) == 0, do: %{}

  def hints(declared, method) do
    for class <- LassoCore.Analysis.resources(),
        depth = Map.get(declared, resource(class, method)),
        into: %{} do
      {class, hint(depth)}
    end
  end

  defp hint(:genesis), do: %{coordinate: :height, value: -1}
  defp hint({:block, first}), do: %{coordinate: :height, value: first - 1}
  defp hint({:age, age}), do: %{coordinate: :age, value: age}
end
