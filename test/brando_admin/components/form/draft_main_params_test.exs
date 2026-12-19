defmodule BrandoAdmin.Components.Form.DraftMainParamsTest do
  use ExUnit.Case, async: true

  alias Brando.Content.Block
  alias Brando.Drafts.Params
  alias Brando.SyncTest.Article
  alias Brando.SyncTest.ArticleItem
  alias BrandoAdmin.Components.Form.Drafts
  alias Ecto.Changeset

  test "keeps invalid input, nested edits and a picked asset when the form captures blocks separately" do
    item = %ArticleItem{id: 1, label: "Saved", sequence: 0}
    entry = %Article{id: 2, creator_id: 3, items: [item], entry_blocks: [%Article.Blocks{block: %Block{uid: "a"}}]}
    row = Changeset.cast(item, %{"label" => "Edited", "sequence" => "half typed"}, [:label, :sequence])

    cs =
      entry
      |> Changeset.cast(%{"year" => "unfinished"}, [:year])
      |> Changeset.put_assoc(:cover, %Brando.Images.Image{id: 4})
      |> Changeset.put_assoc(:items, [row])

    main = Drafts.main_params(Article, Article.__form__(), cs)
    assert main === Map.drop(Params.snapshot(cs), ~w(id creator_id entry_blocks))

    assert %{"year" => "unfinished", "cover_id" => 4, "items" => [%{"label" => "Edited", "sequence" => "half typed"}]} =
             main

    # The same relation belongs to a transformer in this form, even when casting failed.
    invalid = %{cs | params: Map.put(cs.params, "items", "invalid")} |> Changeset.add_error(:items, "invalid")
    assert Drafts.main_params(Article, Article.__form__(:mixed_items), invalid) === Map.delete(main, "items")
  end

  test "collecting main fields skips loaded rows and edits owned by blocks and transformers" do
    for {field, row, form} <- [
          {:entry_blocks, %Article.Blocks{block: %Block{uid: "a"}}, Article.__form__()},
          {:items, %ArticleItem{label: "Saved"}, Article.__form__(:mixed_items)}
        ] do
      {main, small} = snapshot_cost(form, field, row, 1)
      assert {^main, large} = snapshot_cost(form, field, row, 100)
      assert large < small * 5
    end
  end

  test "schemaless changesets keep their raw input" do
    cs = Changeset.cast({%{year: 1}, %{year: :integer}}, %{"year" => "unfinished"}, [:year])
    assert Drafts.main_params(Article, Article.__form__(), cs) == %{"year" => "unfinished"}
  end

  defp snapshot_cost(form, field, row, count) do
    rows = for i <- 1..count, do: %{row | id: i, sequence: i}
    entry = Map.put(%Article{}, field, rows)
    edits = Enum.map(rows, &Changeset.change(&1, sequence: &1.sequence + 1))
    cs = entry |> Changeset.change() |> Changeset.put_assoc(field, edits)

    {:reductions, before} = Process.info(self(), :reductions)
    main = Drafts.main_params(Article, form, cs)
    {:reductions, after_call} = Process.info(self(), :reductions)
    {main, after_call - before}
  end
end
