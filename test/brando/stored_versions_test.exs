defmodule Brando.StoredVersionsTest do
  # The versions of entries the release before `Brando.EntryDocument` stored
  # read as they did, and every digest of them is what it was: pending work and
  # prepared proposals are compared by those.
  use Brando.ConnCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Proposals.Baseline
  alias Brando.Content.Proposals.Receipt
  alias Brando.Content.Transfer
  alias Brando.Content.Transfer.Catalog
  alias Brando.Repo
  alias Brando.Revisions
  alias Brando.Revisions.Revision
  alias Brando.StoredVersions, as: Stored
  alias Brando.SyncTest.Article
  alias Brando.Translations
  alias Brando.Translations.PendingVersion
  alias Brando.Translations.Sync
  alias Brando.Translations.WorkItem

  setup do
    %{user: Stored.insert!(), digests: Stored.digests()}
  end

  defp revision!(name, number \\ 0) do
    Repo.insert!(%Revision{
      entry_type: to_string(Article),
      entry_id: Stored.article_id(),
      revision: number,
      active: false,
      encoded_entry: Stored.read(name),
      metadata: %{}
    })
  end

  defp pending!(digests) do
    version =
      Repo.insert!(%PendingVersion{
        member_id: Stored.member_id(),
        source_generation: 1,
        source_fingerprint: digests["source"],
        base_fingerprint: digests["base"],
        payload: Stored.read("pending.etf"),
        status: :pending
      })

    for item <- digests["work"] do
      [kind, path, digest] = String.split(item, " ")
      kind = String.to_existing_atom(kind)
      Repo.insert!(%WorkItem{pending_version_id: version.id, kind: kind, path: path, source_digest: digest})
    end

    version
  end

  test "a revision", c do
    revision!("plain.etf")
    assert {:ok, {_, {0, article}}} = Revisions.get_revision(Article, Stored.article_id(), 0)

    # As the entry is loaded, the records it refers to included
    {:ok, loaded} = Translations.load_entry(Article, Stored.article_id())
    assert article == Stored.with_html_var(loaded)

    own = Article.__schema__(:associations) -- [:entry_blocks, :entry_notes, :photos]
    assert Transfer.entry_fingerprint(Map.drop(article, own)) == c.digests["revision"]
    assert Sync.base_fingerprint(article, Article) == c.digests["revision_sync"]
  end

  test "a pending version, and what a prepared sync of it takes", c do
    version = pending!(c.digests)
    payload = Translations.decode_payload(version)

    assert Sync.base_fingerprint(payload, Article) == c.digests["pending"]
    assert Sync.digest(Sync.baseline_for(payload, Article)) == c.digests["pending_paths"]
    assert Sync.digest(Sync.owned_rows(payload, Article)) == c.digests["pending_owned"]

    assert {:ok, %{digest: takes}} = Translations.pending_takes(Article, Stored.translation_id())
    assert takes == c.digests["pending_takes"]

    # It is what the translation needs: nothing is computed again
    assert Translations.pending_base_current?(Article, Stored.translation_id(), version.id)
    assert %{pending: %{id: id}} = Translations.editor_state(Article, Stored.translation_id())
    assert id == version.id
    assert Repo.all(from(v in PendingVersion, where: v.member_id == ^Stored.member_id(), select: v.id)) == [id]
  end

  test "a receipt, which still puts the entry back", c do
    id = Ecto.UUID.generate()
    Repo.update_all(from(a in Article, where: a.id == ^Stored.article_id()), set: [title: "Fjellet"])
    changed = Catalog.load!(Article, Stored.article_id(), c.user)
    after_apply = %{"article" => %{"fingerprint" => Transfer.entry_fingerprint(changed)}}

    receipt =
      Repo.insert!(%Receipt{
        id: id,
        version: 1,
        scope: "standalone",
        before: %{},
        after: after_apply,
        mappings: %{},
        undo: Stored.read("receipt.etf")
      })

    undo = Baseline.undo(receipt)
    assert undo.documents["article"].fingerprint == c.digests["receipt"]
    assert Baseline.unchanged?(undo, receipt, "article", changed)
    assert {:ok, %{title: "Kysten"} = source} = Baseline.source(undo, receipt, "article", changed, [])

    Oban.Testing.with_testing_mode(:manual, fn ->
      assert {:ok, _} = Revisions.set_entry_to_snapshot(Article, Stored.article_id(), source, c.user)
    end)

    assert Repo.get!(Article, Stored.article_id()).title == "Kysten"
  end
end
