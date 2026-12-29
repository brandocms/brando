defmodule Brando.Content.Proposals.BaselineTest do
  use Brando.ConnCase, async: true
  alias Brando.Content.Proposals.Baseline
  alias Brando.Content.Transfer
  alias Brando.Content.Transfer.Catalog
  alias Brando.Drafts.Params
  alias Brando.Pages.Page

  setup do
    c = Brando.ProposalFixtures.context()
    Brando.ProposalFixtures.multi_context(c)
  end

  test "a receipt's snapshot loads back into the entry it was taken from", c do
    entry = Catalog.load!(Page, c.work.id, c.user)
    loaded = Baseline.load(entry, Params.snapshot(entry))

    assert Transfer.entry_fingerprint(loaded) == Transfer.entry_fingerprint(entry)
    assert loaded.title == "Work"
    assert loaded.status == entry.status

    [_, multi] = loaded.entry_blocks
    assert Enum.map(multi.block.children, & &1.uid) == c.child_uids
    [alpha | _] = multi.block.children
    assert Enum.find(alpha.refs, &(&1.name == "clip")).video_id == c.video.id
    assert [%{key: "size", value: "100"}] = Enum.map(alpha.vars, &Map.take(&1, [:key, :value]))
  end

  test "link variables name their entries again", c do
    entry = Catalog.load!(Page, c.work.id, c.user)
    [_, multi] = entry.entry_blocks
    [alpha | _] = multi.block.children
    {:ok, identifier} = Brando.Content.create_identifier(Page, c.identity)

    snapshot =
      update_in(
        Params.snapshot(entry),
        ["entry_blocks", Access.at(1), "block", "children", Access.at(0), "vars"],
        &(&1 ++ [%{"type" => "link", "key" => "case", "label" => %{"en" => "Case"}, "identifier_id" => identifier.id}])
      )

    loaded = Baseline.load(entry, snapshot)
    [_, multi] = loaded.entry_blocks
    [loaded_alpha | _] = multi.block.children
    assert loaded_alpha.uid == alpha.uid
    assert %{identifier: %{title: "Identity"}} = Enum.find(loaded_alpha.vars, &(&1.key == "case"))
  end

  test "without a snapshot, or with one that does not load, the saved entry is used", c do
    entry = Catalog.load!(Page, c.work.id, c.user)
    assert Baseline.load(entry, nil) == entry

    assert ExUnit.CaptureLog.capture_log(fn ->
             assert Baseline.load(entry, %{"status" => %{"no" => "status"}}) == entry
           end) =~ "could not be loaded"
  end

  test "what undo needs holds no redacted field, and refuses a proposal that changed one", c do
    alias Brando.Content.Proposals.{Receipt, SetFields}
    alias Brando.SelectCreateTest.Category

    category = Repo.insert!(%Category{title: "Harbour", note: "for superusers"})
    documents = %{"category" => Baseline.document(category)}
    saved = Repo.update!(Ecto.Changeset.change(category, title: "Beach"))
    receipt = %Receipt{id: Ecto.UUID.generate(), before: %{}, after: %{}}
    undo = documents |> Baseline.encode(%{"category" => saved}) |> :erlang.binary_to_term()

    refute inspect(undo, limit: :infinity, printable_limit: :infinity) =~ "for superusers"
    refute undo.documents["category"].document |> :erlang.binary_to_term() |> Map.has_key?(:note)

    title = %SetFields{target: {Category, category.id}, fields: %{"title" => "Beach"}}
    assert {:ok, source} = Baseline.source(undo, receipt, "category", saved, [title])
    assert %{title: "Harbour"} = source
    refute Map.has_key?(source, :note)

    # What it does not hold keeps what the entry has. The schema has no revisions
    Repo.update!(Ecto.Changeset.change(saved, note: "changed since"))
    assert {:ok, _} = Brando.Revisions.set_entry_to_snapshot(Category, category.id, source, c.user)
    assert %{title: "Harbour", note: "changed since"} = Repo.get!(Category, category.id)
    refute Repo.get_by(Brando.Revisions.Revision, entry_type: to_string(Category), entry_id: category.id)

    note = %SetFields{target: {Category, category.id}, fields: %{"note" => "changed"}}
    assert Baseline.source(undo, receipt, "category", saved, [title, note]) == :error
  end

  test "a snapshot gives back only what differs from the entry", c do
    alias Brando.Content.Proposals.{Receipt, SetFields}

    # The snapshot drops `updated_at` from the map
    Repo.update!(Ecto.Changeset.change(c.work, breadcrumbs: [%{"title" => "Work", "updated_at" => "2026"}]))
    entry = Catalog.load!(Page, c.work.id, c.user)
    before = %{"entry" => Params.snapshot(entry), "fingerprint" => Transfer.entry_fingerprint(entry), "revision" => nil}
    saved = %{entry | title: "Renamed"}

    title = %SetFields{target: {Page, entry.id}, fields: %{"title" => "Renamed"}}
    receipt = %Receipt{id: Ecto.UUID.generate(), before: %{"work" => before}, after: %{}}
    assert {:ok, source} = Baseline.source(%{documents: %{}, saved: %{}}, receipt, "work", saved, [title])
    assert source.title == "Work"
    refute Map.has_key?(source, :breadcrumbs)
    refute Map.has_key?(source, :entry_blocks)
  end

  test "a receipt does not show what it keeps for undo", c do
    receipt = %Brando.Content.Proposals.Receipt{undo: "kept for undo", actor_id: c.user.id}
    refute inspect(receipt) =~ "kept for undo"
  end
end
