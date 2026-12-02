defmodule LassoCore.Rank do
  @moduledoc """
  Candidate ordering rules. Each takes items with the facts the shell read for them and
  returns them reordered; ties keep their original order.
  """

  @type head_class :: 0 | 1 | 2
  @type sibling_entry :: {term(), :unknown} | {term(), atom(), term()}

  # Routes deferred by neither rule lead, head class 0 before 1; learned deferrals follow by
  # class; routes the head evidence is against come last, the learned ones after the rest.
  @precedence [{0, false}, {1, false}, {0, true}, {1, true}, {2, false}, {2, true}]

  @doc """
  Orders one batch by head suitability and learned deferral, and names the deferred items:
  those the head evidence is against or a learned rule holds back. The third list orders by
  head class alone.
  """
  @spec precedence([{term(), head_class(), boolean()}]) :: {[term()], [term()], [term()]}
  def precedence(entries) do
    applied =
      :lists.flatmap(
        fn {class, learned} ->
          :lists.flatmap(fn entry -> in_bucket(entry, class, learned) end, entries)
        end,
        @precedence
      )

    by_class =
      :lists.flatmap(
        fn class -> :lists.flatmap(fn entry -> in_class(entry, class) end, entries) end,
        [0, 1, 2]
      )

    {applied, :lists.flatmap(&deferred/1, entries), by_class}
  end

  defp in_bucket({item, class, learned}, class, learned), do: [item]
  defp in_bucket(_entry, _class, _learned), do: []

  defp in_class({item, class, _learned}, class), do: [item]
  defp in_class(_entry, _class), do: []

  defp deferred({item, 2, _learned}), do: [item]
  defp deferred({item, _class, true}), do: [item]
  defp deferred(_entry), do: []

  @doc """
  Promotes one independent route over a leading sibling. When the first item belongs to one of
  `groups`, the first item of its band from another known group moves to the front and the
  band's other known items shift back one slot, unknown items and other bands keeping their
  positions. The order stands only when the first item lands in the second slot.
  """
  @spec sibling_last([sibling_entry()], [atom()]) :: [term()]
  def sibling_last([{head, group, band} | _] = entries, groups) do
    items = :lists.map(&item/1, entries)

    if :lists.member(group, groups),
      do: promote(entries, items, head, band, groups),
      else: items
  end

  def sibling_last(entries, _groups), do: :lists.map(&item/1, entries)

  defp promote(entries, items, head, band, groups) do
    recognised = :lists.filter(&in_band?(&1, band), entries)

    case pop_independent(recognised, groups, []) do
      {:some, promoted, rest} ->
        [_first, second | _] = result = refill(entries, band, [promoted | rest])
        if equal?(second, head), do: result, else: items

      :none ->
        items
    end
  end

  defp pop_independent([], _groups, _before), do: :none

  defp pop_independent([{item, group, _band} | rest], groups, before) do
    if :lists.member(group, groups),
      do: pop_independent(rest, groups, [item | before]),
      else: {:some, item, restore(before, :lists.map(&item/1, rest))}
  end

  defp restore([], rest), do: rest
  defp restore([item | before], rest), do: restore(before, [item | rest])

  defp refill([], _band, []), do: []

  defp refill([entry | entries], band, ordered) do
    if in_band?(entry, band) do
      [next | rest] = ordered
      [next | refill(entries, band, rest)]
    else
      [item(entry) | refill(entries, band, ordered)]
    end
  end

  defp in_band?({_item, :unknown}, _band), do: false
  defp in_band?({_item, _group, item_band}, band), do: equal?(item_band, band)

  defp item({item, _}), do: item
  defp item({item, _, _}), do: item

  # Bands and items compare structurally, numbers equal by value.
  defp equal?(left, right), do: left == right
end
