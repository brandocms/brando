defmodule BrandoAdmin.Components.Form.SharedTextRowsTest do
  use ExUnit.Case, async: true

  alias Brando.SyncTest.Article
  alias Brando.SyncTest.ArticleQuote
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias BrandoAdmin.Components.Form.SharedText.Rows
  alias Ecto.Changeset

  test "a write rejection strips only generated IDs and preserves nested errors" do
    saved = %ArticleQuote{id: Ecto.UUID.generate(), text: "Saved"}
    supplied = Ecto.UUID.generate()
    row = fn -> SubformHelpers.new_row(%ArticleQuote{}) end
    pending = row.()
    assigned = Changeset.put_change(row.(), :id, supplied)
    original = Changeset.change(%Article{quotes: [saved]}, quotes: [saved, assigned, pending])
    {prepared, keys} = Rows.assign_ids(original)
    [_, _, inserted] = prepared.changes.quotes
    assert is_binary(Changeset.get_field(inserted, :id))

    error = Changeset.add_error(inserted, :text, "rejected")
    rejected = update_in(prepared.changes.quotes, &List.replace_at(&1, 2, error))
    result = Rows.rejected(rejected, %{written_rows: keys, changeset: original})
    assert [existing, caller, failed] = result.changes.quotes
    assert Changeset.get_field(existing, :id) == saved.id
    assert Changeset.get_field(caller, :id) == supplied
    assert is_nil(Changeset.get_field(failed, :id))
    assert failed.errors == error.errors
    assert SubformHelpers.row_key(failed) == SubformHelpers.row_key(pending)
  end

  test "a pending replacement only translates the matching row of a join reply" do
    old = %ArticleQuote{id: Ecto.UUID.generate(), text: "First"}
    saved = %{old | id: Ecto.UUID.generate()}
    sibling = SubformHelpers.new_row(%ArticleQuote{text: "Sibling"})
    quote = Changeset.change(old, text: "First late")
    entry = %{quotes: [saved], tags: ["Stored"]}
    tags = %{field: :tags, value: ["New", "Other"]}
    changes = [tags, %{field: :quotes, value: [sibling, quote]}]
    ids = %{quotes: %{"id-#{old.id}" => "id-#{saved.id}"}}
    assert [^tags, %{value: [^sibling, joined]}] = Rows.joined(changes, entry, ids)
    assert joined.data == saved
    assert Changeset.get_field(joined, :text) == "First late"
  end
end
