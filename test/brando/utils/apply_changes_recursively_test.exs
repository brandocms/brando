defmodule Brando.Utils.ApplyChangesRecursivelyTest do
  use ExUnit.Case, async: true

  alias Brando.Content.Block
  alias Brando.Content.Ref
  alias Brando.Pages.Page
  alias Brando.Utils
  alias Brando.Villain.Blocks.TextBlock
  alias Ecto.Changeset

  test "previews unsaved text in an invalid polymorphic ref and sets the entry block's foreign key" do
    params = %{data: %{type: "text", data: %{text: "Unsaved", type: "invalid"}}}
    ref = Block.ref_changeset(%Ref{}, params, :system)
    assert %Changeset{valid?: false} = ref.changes.data

    block = Changeset.put_assoc(Changeset.change(%Block{id: 42, refs: []}), :refs, [ref])
    entry = Changeset.put_assoc(Changeset.change(%Page.Blocks{}), :block, block)

    assert %Page.Blocks{block_id: 42, block: %Block{refs: [%Ref{data: data}]}} =
             Utils.apply_changes_recursively(entry)

    assert %TextBlock{data: %TextBlock.Data{text: "Unsaved"}} = data
  end

  test "a removed belongs_to clears the existing foreign key" do
    ref = %Ref{image_id: 42, image: %Brando.Images.Image{id: 42}}
    changeset = Changeset.put_assoc(Changeset.change(ref), :image, nil)
    assert %Ref{image_id: nil, image: nil} = Utils.apply_changes_recursively(changeset)
  end

  test "a list change preserves Ecto's ordering of an association and an explicit foreign key" do
    # Removing a key at 33 entries can reorder the remaining map.
    block = %Block{refs: []}

    for field <- [:parent, :module, :container, :palette, :fragment] do
      %{owner_key: key, related: related} = Block.__schema__(:association, field)

      changeset =
        Block.__schema__(:fields)
        |> List.delete(key)
        |> Enum.take(30)
        |> Enum.reduce(Changeset.change(block), &Changeset.force_change(&2, &1, Map.fetch!(block, &1)))
        |> Changeset.put_change(key, 41)
        |> Changeset.put_assoc(field, struct!(related, id: 32))
        |> Changeset.put_assoc(:refs, [%Ref{name: "added"}])

      assert Utils.apply_changes_recursively(changeset) == Changeset.apply_changes(changeset)
    end
  end

  test "deleted and replaced rows leave gaps only in top-level lists" do
    block = %Block{refs: [%Ref{id: 1}, %Ref{id: 2}]}
    deleted = %{Changeset.change(%Ref{id: 1}) | action: :delete}
    added = %Ref{name: "new"}
    changeset = Changeset.put_assoc(Changeset.change(block), :refs, [deleted, added])

    assert %Block{refs: [^added]} = Utils.apply_changes_recursively(changeset)
    assert Utils.apply_changes_recursively(changeset.changes.refs) == [nil, nil, added]
  end

  test "changed arrays drop nil but keep false and the order of scalar values" do
    flags = [nil, false, nil, true]
    changeset = Changeset.change({%{}, %{flags: {:array, :boolean}}}, flags: flags)
    assert Utils.apply_changes_recursively(flags) == flags
    assert Utils.apply_changes_recursively(changeset) == %{flags: [false, true]}
  end

  test "untyped changes apply only lists and nested changesets" do
    child = Changeset.change(%Ref{}, name: "edited")
    changeset = %Changeset{data: %{}, types: %{}, changes: %{one: child, many: [child], scalar: "ignored"}}
    assert Utils.apply_changes_recursively(changeset) == %{one: %Ref{name: "edited"}, many: [%Ref{name: "edited"}]}
  end
end
