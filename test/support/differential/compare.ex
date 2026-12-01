defmodule Lasso.Test.Differential.Compare do
  @moduledoc """
  Compares two recorded runs, test by test and session by session.

  A difference is any test or scenario whose sessions disagree in the caller's answer, the
  physical arrivals at the fake upstreams, or the ordered observation writes and releases.
  Approved rulings are the only exceptions, each named and as narrow as the ruling.

  Harness tests name their fake upstreams and profiles with a unique integer suffix, such as
  `hang-1-315139`, and fake blocks carry a wall-clock `timestamp`, so a numeric suffix of three
  or more digits and every block timestamp are dropped before comparing.

  Given more than two runs, all but the last are runs of the same base build: a test whose
  sessions differ between the first base run and any other is unstable in base, is listed as
  such, and is left out when the first base run is compared with the last run. A test missing
  from one base run is not evidence either way.
  """

  @rulings []

  def main([left, right]) do
    report(files(left, right))
  end

  def main([base | [_, _ | _] = rest]) do
    {again, [branch]} = Enum.split(rest, -1)
    base = read(base)

    unstable =
      again
      |> Enum.flat_map(&runs(base, read(&1)))
      |> Enum.reject(fn {_label, detail} -> String.starts_with?(detail, "only in") end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.uniq()
      |> Enum.sort()

    for label <- unstable, do: IO.puts("UNSTABLE IN BASE #{label}")
    IO.puts("#{length(unstable)} tests unstable in base\n")

    report(runs(Map.drop(base, unstable), Map.drop(read(branch), unstable)))
  end

  defp report(differences) do
    for {label, detail} <- differences do
      IO.puts("DIFF #{label}\n#{detail}\n")
    end

    IO.puts("#{length(differences)} differences")
    if differences != [], do: System.halt(1)
  end

  def files(left, right),
    do: runs(read(left), read(right))

  defp read(file), do: file |> File.read!() |> :erlang.binary_to_term() |> normalized()

  defp normalized(binary) when is_binary(binary),
    do: String.replace(binary, ~r/-\d{3,}$/, "")

  defp normalized(list) when is_list(list), do: Enum.map(list, &normalized/1)

  defp normalized(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> normalized() |> List.to_tuple()

  defp normalized(map) when is_map(map),
    do:
      Map.new(map, fn
        {"timestamp", _value} -> {"timestamp", :timestamp}
        {key, value} -> {normalized(key), normalized(value)}
      end)

  defp normalized(other), do: other

  def runs(left, right) do
    labels = Enum.sort(Enum.uniq(Map.keys(left) ++ Map.keys(right)))

    Enum.flat_map(labels, fn label ->
      case {Map.get(left, label), Map.get(right, label)} do
        {nil, _} -> [{label, "only in the second run"}]
        {_, nil} -> [{label, "only in the first run"}]
        {a, b} -> sessions(label, a, b)
      end
    end)
  end

  defp sessions(label, left, right) when length(left) != length(right),
    do: [{label, "#{length(left)} sessions against #{length(right)}\n" <> methods(left, right)}]

  defp sessions(label, left, right) do
    left
    |> Enum.zip(right)
    |> Enum.with_index()
    |> Enum.flat_map(fn {{a, b}, index} ->
      case session(a, b) do
        :same -> []
        {:differs, detail} -> [{label, "session #{index} (#{a.method}): " <> detail}]
      end
    end)
  end

  defp methods(left, right),
    do:
      "  first: #{inspect(Enum.map(left, & &1.method))}\n  second: #{inspect(Enum.map(right, & &1.method))}"

  defp session(a, b) do
    if Enum.any?(@rulings, & &1.(a, b)) do
      :same
    else
      [:answer, :arrivals, :writes]
      |> Enum.find(&(Map.get(a, &1) != Map.get(b, &1)))
      |> case do
        nil -> :same
        field -> {:differs, field(field, Map.get(a, field), Map.get(b, field))}
      end
    end
  end

  defp field(:answer, a, b), do: "answer\n  first: #{inspect(a)}\n  second: #{inspect(b)}"

  defp field(field, a, b) do
    index = Enum.find_index(Enum.zip(a, b), fn {x, y} -> x != y end) || min(length(a), length(b))

    "#{field} from position #{index} (#{length(a)} against #{length(b)})\n" <>
      "  first: #{inspect(Enum.slice(a, index, 3), limit: 40)}\n" <>
      "  second: #{inspect(Enum.slice(b, index, 3), limit: 40)}"
  end
end
