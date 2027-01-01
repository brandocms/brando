defmodule BrandoAdmin.Components.Form.BlockField.BehindTest do
  # What a page can still show of a block. In the page itself: block_page_behind_test.exs
  use ExUnit.Case, async: true

  alias BrandoAdmin.Components.Form.BlockField.Behind

  defp block(rows, values \\ %{}), do: Map.merge(%{"description" => "one", "table_rows" => rows}, values)
  defp row(name, value, id \\ nil), do: %{"id" => id, "sync_uid" => name, "sequence" => 0, "vars" => [cell(value)]}
  defp cell(value), do: %{"key" => "name", "value" => value}

  # What has been noted of a block that was each of `shown` in turn
  defp noted(shown),
    do: shown |> Enum.chunk_every(2, 1, :discard) |> Enum.reduce(nil, fn [a, b], b0 -> Behind.note(b0, a, b) end)

  defp texts(block),
    do: for(%{"sync_uid" => name, "vars" => [%{"value" => value}]} <- block["table_rows"], do: {name, value})

  test "has the latest hundred values of an input" do
    shown = for n <- 0..101, do: block([], %{"description" => "#{n}"})
    now = List.last(shown)
    text = &Behind.catch_up(Enum.at(shown, &1), now, noted(shown), nil)["description"]
    assert {text.(100), text.(1), text.(0)} == {"101", "101", "0"}
  end

  test "goes by the names of rows, through a save and a move, and lets go of what is gone" do
    shown = [
      block([row("a", "old"), row("b", "b")]),
      block([row("a", "new"), row("b", "b")]),
      block([row("b", "b", 2), row("a", "new", 1)])
    ]

    now = List.last(shown)
    behind = noted(shown)
    caught_up = Behind.catch_up(hd(shown), now, behind, nil)
    assert Enum.sort_by(caught_up["table_rows"], & &1["id"]) == Enum.sort_by(now["table_rows"], & &1["id"])

    {_prints, inside} = Behind.note(behind, now, block([row("b", "b", 2)]))
    assert {_orders, rows} = inside["table_rows"]
    assert Map.keys(rows) == [{"sync_uid", "b"}]
  end

  test "leaves the order and the rows to an event about them, and not what is in the rows" do
    before = block([row("a", "old"), row("b", "b"), row("c", "c")])
    now = block([row("a", "new"), row("b", "b"), row("c", "c")])
    behind = noted([before, now])

    dragged = %{before | "table_rows" => Enum.reverse(before["table_rows"])}

    # A page from before the rows had an input for it names the form's first one
    for named <- ["sort_table_row_ids", "description"],
        do: assert(texts(Behind.catch_up(dragged, now, behind, [named])) == [{"c", "c"}, {"b", "b"}, {"a", "new"}])

    removed = %{before | "table_rows" => tl(before["table_rows"])}
    assert Behind.catch_up(removed, now, behind, ["drop_table_row_ids"]) == removed
  end

  # A table's rows come as they are in the form (`Block.PostedList`). The parameters of an
  # HTML block can't: a page that is behind shows what was there before.
  test "takes a former order of rows without a lasting name for the page's unless the event is about it" do
    [one, two] = for keys <- [~w(a b), ~w(b a)], do: %{"params" => for(key <- keys, do: %{"key" => key, "label" => key})}
    behind = noted([one, two])
    typed = put_in(one, ["params", Access.at(0), "label"], "typed")
    labels = fn %{"params" => params} -> for %{"key" => key, "label" => label} <- params, do: {key, label} end

    assert labels.(Behind.catch_up(typed, two, behind, ~w(params 0 label))) == [{"b", "b"}, {"a", "typed"}]
    assert labels.(Behind.catch_up(typed, two, behind, ["sort_param_ids"])) == [{"a", "typed"}, {"b", "b"}]
  end

  # A parameter of an HTML block has no name but the one that is typed in it
  test "takes the name of a row that is typed back, and not one that the page still had" do
    [one, two] = for key <- ~w(foo bar), do: %{"values" => [%{"key" => key, "value" => "1"}]}
    behind = noted([one, two])
    assert Behind.catch_up(one, two, behind, ~w(values 0 key)) == one
    assert Behind.catch_up(one, two, behind, ~w(description)) == two
  end

  # A former one too: it follows from the order of the pictures, and no input says it
  test "takes the number that the form has given a gallery's text" do
    [one, two] =
      for {number, title} <- [{0, "old"}, {1, "new"}],
          do: %{"gallery_object_overrides" => [%{"uid" => "a", "placement" => number, "title" => title}]}

    behind = noted([one, two])
    assert [%{"placement" => 0, "title" => "new"}] = Behind.catch_up(one, two, behind, nil)["gallery_object_overrides"]
  end

  test "takes an event in one input for the editor's, in a list that has no names too" do
    [one, two] = for value <- ["1", "2"], do: block([], %{"options" => [%{"label" => value}]})
    behind = noted([one, two])
    assert Behind.catch_up(one, two, behind, ["description"]) == two
    assert Behind.catch_up(one, two, behind, ~w(options 0 label)) == one
  end
end
