defmodule Brando.EntryDocumentTest do
  # How a stored version of an entry is written, read and compared
  use Brando.ConnCase, async: true

  alias Brando.Content.Transfer.Catalog
  alias Brando.EntryDocument
  alias Brando.Pages.Page
  alias Brando.Repo

  defmodule Heading do
    @moduledoc false
    use Ecto.Schema

    @primary_key false
    embedded_schema do
      field :id, :string
    end
  end

  defmodule Row do
    @moduledoc false
    use Ecto.Schema

    schema "rows" do
      field :sequence, :integer
      field :creator_id, :integer
      field :edited_at, :utc_datetime
      field :content_modified_at, :utc_datetime
      field :uid, :string
      field :sync_uid, :string
      field :rendered_note, :string
      field :settings, :map
      field :holder_id, :integer
      field :related_holder_id, :integer
      embeds_one :heading, Heading
      timestamps()
    end
  end

  defmodule Holder do
    @moduledoc false
    use Ecto.Schema

    schema "holders" do
      has_many :rows, Row, preload_order: [asc: :sequence]
      has_many :named, Row, preload_order: [asc: :uid]
      has_one :one, Row
    end
  end

  describe "what counts as a difference" do
    setup do
      row = %Row{id: 1, holder_id: 1, sequence: 0, settings: %{}, heading: %Heading{id: "coast"}}

      differing = fn name, changes ->
        [expected, held] = for row <- [struct(row, changes), row], do: if(name == :one, do: row, else: [row])
        EntryDocument.differing(struct(Holder, [{name, expected}]), struct(Holder, [{name, held}]))
      end

      %{differing: differing}
    end

    # Each has a name that is left out where it is no content
    test "misses nothing a row holds for its name", c do
      now = DateTime.utc_now(:second)

      for changes <- [
            [related_holder_id: 2],
            [heading: %Heading{id: "beach"}],
            [settings: %{"id" => 1}],
            [settings: %{"password" => "sesame"}],
            [settings: %{"updated_at" => "2026"}],
            [settings: %{"rendered_note" => "Sunny"}],
            [creator_id: 2],
            [edited_at: now],
            [content_modified_at: now],
            [uid: "a"],
            [sync_uid: "a"],
            [rendered_note: "Sunny"]
          ] do
        assert {changes, c.differing.(:rows, changes)} == {changes, [:rows]}
      end

      # A row's number says nothing in a list that is in its order
      assert c.differing.(:named, sequence: 1) == [:named]
      assert c.differing.(:one, sequence: 1) == [:one]
    end

    test "takes a row put back as a new one for the same", c do
      for changes <- [
            [id: 2],
            [holder_id: 2],
            [sequence: 7],
            [inserted_at: ~N[2026-01-01 00:00:00]],
            [updated_at: ~N[2026-01-01 00:00:00]]
          ] do
        assert {changes, c.differing.(:rows, changes)} == {changes, []}
      end
    end

    # A save stores rich text as browsers read it, and leaves comments out
    test "reads rich text as a save writes it, in rows too, and plain text as it is" do
      alias Brando.RichTextRows.{Entry, Item, Quote}

      [old, saved] = ["<p>Sea & sun<br/></p>", "<p>Sea &amp; sun<br></p>"]

      for {name, entry} <- [
            intro: &%Entry{intro: &1},
            quotes: &%Entry{quotes: [%Quote{text: &1}]},
            items: &%Entry{items: [%Item{text: &1}]}
          ] do
        assert {name, EntryDocument.differing(entry.(old), entry.(saved))} == {name, []}
        assert EntryDocument.differing(entry.(old), entry.(saved <> "<!-- note -->")) == [name]
      end

      assert EntryDocument.differing(%Entry{title: "Sea & sun"}, %Entry{title: "Sea &amp; sun"}) == [:title]

      [plain, escaped] = for text <- ["Sea & sun", "Sea &amp; sun"], do: %Entry{quotes: [%Quote{credit: text}]}
      assert EntryDocument.differing(plain, escaped) == [:quotes]
    end

    # What came out differently is named whether undo was to put it back or not
    test "covers what undo was not to change" do
      c = Brando.ProposalFixtures.multi_context(Brando.ProposalFixtures.context())
      before = Catalog.load!(Page, c.work.id, c.user)
      Repo.update!(Ecto.Changeset.change(c.work, title: "Undone", publish_at: ~U[2026-01-01 00:00:00Z]))
      undone = Repo.get!(Page, c.work.id)

      snapshot = %{__struct__: Page, title: "Undone"}
      assert EntryDocument.unexpected(undone, snapshot, before) == [:publish_at]
      assert Enum.sort(EntryDocument.unexpected(undone, %{snapshot | title: "Work"}, before)) == [:publish_at, :title]
    end
  end
end
