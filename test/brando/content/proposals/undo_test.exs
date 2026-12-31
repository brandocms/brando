defmodule Brando.Content.Proposals.UndoTest do
  # Undoing an applied proposal puts back exactly what it replaced, whatever
  # the revision history holds. Grouped: applying and undoing take the
  # proposals' advisory lock.
  use Brando.ConnCase, async: true, group: :shared_locks

  import Brando.Test.Support, only: [put_test_env: 2]
  import Ecto.Query, only: [from: 2, select: 3]

  alias Brando.Content.Proposals
  alias Brando.Content.Proposals.Baseline
  alias Brando.Content.Proposals.CreateEntry
  alias Brando.Content.Proposals.DeleteBlock
  alias Brando.Content.Proposals.InsertBlock
  alias Brando.Content.Proposals.MoveBlock
  alias Brando.Content.Proposals.Proposal
  alias Brando.Content.Proposals.Receipt
  alias Brando.Content.Proposals.Record
  alias Brando.Content.Proposals.Review
  alias Brando.Content.Proposals.SetBlockActive
  alias Brando.Content.Proposals.SetBlockDetails
  alias Brando.Content.Proposals.SetBlockMedia
  alias Brando.Content.Proposals.SetBlockSelection
  alias Brando.Content.Proposals.SetBlockTable
  alias Brando.Content.Proposals.SetBlockText
  alias Brando.Content.Proposals.SetBlockValues
  alias Brando.Content.Proposals.SetFields
  alias Brando.Content.Proposals.SetRefConfig
  alias Brando.Content.Proposals.SyncTranslation
  alias Brando.Content.TableRow
  alias Brando.Content.Transfer
  alias Brando.Content.Transfer.Catalog
  alias Brando.Content.Transfer.EntryCodec
  alias Brando.Content.Var
  alias Brando.Drafts.Params
  alias Brando.EntryDocument
  alias Brando.Galleries.GalleryObject
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures
  alias Brando.Repo
  alias Brando.RestoreTest.Project
  alias Brando.Revisions
  alias Brando.Revisions.Revision
  alias Brando.SyncTest
  alias Brando.SyncTest.Article
  alias Brando.SyncTest.ArticleAuthorLink
  alias Brando.TranslationFixtures
  alias Brando.Translations

  setup do
    c = ProposalFixtures.context()

    module =
      ProposalFixtures.module!(c.user, "Coast", "<h2>{{ heading }}</h2>{% ref refs.body %}",
        refs: [ProposalFixtures.ref("body", %{type: "text", data: %{text: "Default"}})],
        vars: [%{type: "string", key: "heading", label: %{"en" => "Heading", "no" => "Overskrift"}, value: "Harbour"}]
      )

    page =
      Brando.Factory.insert(:page, creator: c.user, title: "Coast", uri: "coast-#{System.unique_integer([:positive])}")

    [first, second] = for {text, n} <- [{"<p>One</p>", 0}, {"<p>Two</p>", 1}], do: block!(c.user, module, page, text, n)

    Map.merge(c, %{module: module, page: page, target: {Page, page.id}, first: first, second: second})
  end

  defp block!(user, module, page, text, sequence) do
    params = %{
      "uid" => Brando.Utils.generate_uid(),
      "type" => "module",
      "module_id" => module.id,
      "creator_id" => user.id,
      "source" => to_string(Page.Blocks),
      "refs" => [
        %{
          "uid" => Brando.Utils.generate_uid(),
          "name" => "body",
          "data" => %{"type" => "text", "data" => %{"text" => text}}
        }
      ],
      "vars" => [
        %{
          "key" => "heading",
          "type" => "string",
          "label" => %{"en" => "Heading", "no" => "Overskrift"},
          "value" => "Harbour"
        }
      ]
    }

    block =
      %Brando.Content.Block{} |> Brando.Content.Block.recursive_block_changeset(params, user) |> Repo.insert!()

    Repo.insert!(struct!(Page.Blocks, entry_id: page.id, block_id: block.id, sequence: sequence))
    block.uid
  end

  defp apply!(operations, user) do
    assert {:ok, %{problems: []} = proposal} = Proposals.propose(operations, user)
    assert {:ok, _} = Proposals.approve(proposal.id, proposal.version, user)
    assert {:ok, _} = Proposals.apply(proposal.id, proposal.version, user)
    proposal
  end

  # Fields, a reference, a variable, a new block and the order of the blocks
  defp operations(c) do
    [
      %SetFields{target: c.target, fields: %{title: "Coast in May", meta_title: "May"}},
      %SetBlockText{target: c.target, block_uid: c.first, ref: "body", text: "<p>Changed</p>"},
      %SetBlockValues{target: c.target, block_uid: c.first, values: %{heading: "Lighthouse"}},
      %MoveBlock{target: c.target, block_uid: c.second, placement: {:before, c.first}},
      %InsertBlock{target: c.target, module: c.module.id, texts: %{body: "<p>Beach</p>"}}
    ]
  end

  # What is stored, block by block, without the ids of the rows: a row put
  # back can be a new one
  defp stored(schema, id, user), do: schema |> Catalog.load!(id, user) |> Params.snapshot() |> without_ids()

  @row_ids ~w(id block_id parent_id table_row_id gallery_id breadcrumbs)
  # A picture is known by its name, whichever row it is
  defp without_ids(%{"gallery_objects" => pictures} = gallery) when is_list(pictures) do
    pictures = for picture <- pictures, do: picture |> Map.put("uid", GalleryObject.name(picture)) |> without_ids()
    gallery |> Map.delete("gallery_objects") |> without_ids() |> Map.put("gallery_objects", pictures)
  end

  defp without_ids(map) when is_map(map),
    do: for({key, value} <- map, key not in @row_ids, into: %{}, do: {key, without_ids(value)})

  defp without_ids(list) when is_list(list), do: Enum.map(list, &without_ids/1)
  defp without_ids(value), do: value

  defp revisions(id), do: from(r in Revision, where: r.entry_type == ^to_string(Page) and r.entry_id == ^id)

  # An active revision, then a write past it, as an import or a script makes
  defp stale_revision!(c) do
    before = Repo.get!(Page, c.page.id).title
    set!(c.page.id, title: "Earlier contents")
    {:ok, revision} = Revisions.create_revision(Catalog.load!(Page, c.page.id, c.user), c.user)
    set!(c.page.id, title: before)
    revision
  end

  defp set!(id, values), do: Repo.update_all(from(p in Page, where: p.id == ^id), set: values)

  # A receipt as it was stored before it kept anything for undo
  defp legacy!(proposal), do: Repo.update_all(from(r in Receipt, where: r.id == ^proposal.id), set: [undo: nil])

  defp status(proposal), do: Repo.get!(Record, proposal.id).status

  # Refused, and nothing written
  defp assert_refused(proposal, c) do
    applied = stored(Page, c.page.id, c.user)
    history = Repo.all(from(r in revisions(c.page.id), order_by: r.revision, select: {r.revision, r.active}))

    assert {:error, message} = Proposals.undo(proposal.id, c.user)
    assert stored(Page, c.page.id, c.user) == applied
    assert Repo.all(from(r in revisions(c.page.id), order_by: r.revision, select: {r.revision, r.active})) == history
    assert status(proposal) == "applied"
    message
  end

  describe "undo puts back what the proposal replaced" do
    test "with an active revision older than the entry", c do
      stale_revision!(c)
      before = stored(Page, c.page.id, c.user)

      proposal = apply!(operations(c), c.user)
      refute stored(Page, c.page.id, c.user) == before

      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert Repo.get!(Page, c.page.id).title == "Coast"
      assert stored(Page, c.page.id, c.user) == before
      assert status(proposal) == "undone"
      assert Repo.one!(from(r in Receipt, where: r.id == ^proposal.id, select: is_nil(r.undo)))

      # The history says so too
      assert {:ok, {_revision, {_number, active}}} = Revisions.get_active_revision(Page, c.page.id)
      assert active.title == "Coast"
    end

    test "with the revisions from before it purged", c do
      stale_revision!(c)
      before = stored(Page, c.page.id, c.user)
      proposal = apply!(operations(c), c.user)
      Repo.delete_all(from(r in revisions(c.page.id), where: r.active == false))

      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert stored(Page, c.page.id, c.user) == before
    end

    test "with no revision at all", c do
      before = stored(Page, c.page.id, c.user)
      proposal = apply!(operations(c), c.user)
      Repo.delete_all(revisions(c.page.id))

      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert stored(Page, c.page.id, c.user) == before
    end

    # As Utilities removes a block nothing links to
    test "with removed blocks whose rows are gone since, the blocks under them too", c do
      c = ProposalFixtures.multi_context(c)
      before = stored(Page, c.work.id, c.user)
      uids = Enum.map(before["entry_blocks"], & &1["block"]["uid"])
      proposal = apply!(for(uid <- uids, do: %DeleteBlock{target: {Page, c.work.id}, block_uid: uid}), c.user)
      assert {2, _} = Repo.delete_all(from(b in Brando.Content.Block, where: b.uid in ^uids))

      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert stored(Page, c.work.id, c.user) == before
    end

    test "with a block that was behind its module: undo does not upgrade it", c do
      {1, _} =
        Repo.update_all(from(b in Brando.Content.Block, where: b.uid == ^c.first), set: [module_version: 7])

      before = stored(Page, c.page.id, c.user)
      assert [%{"block" => %{"module_version" => 7}}, _] = before["entry_blocks"]
      proposal = apply!(operations(c), c.user)

      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert stored(Page, c.page.id, c.user) == before
    end

    test "in a table, a selection, a gallery, a reference's settings and a block's details", c do
      c = ProposalFixtures.multi_context(c)
      target = {Page, c.work.id}
      [table, selection, media] = for _ <- 1..3, do: Brando.Utils.generate_uid()

      [identity, naming] =
        for page <- [c.identity, c.naming], do: elem(Brando.Content.create_identifier(Page, page), 1).id

      modules = kinds!(c.user)

      apply!(
        [
          %InsertBlock{target: target, module: modules.table.id, uid: table},
          %SetBlockTable{target: target, block_uid: table, rows: [%{day: "Monday", open: true}, %{day: "Sunday"}]},
          %InsertBlock{target: target, module: modules.selection.id, uid: selection},
          %SetBlockSelection{target: target, block_uid: selection, identifiers: [naming, identity]},
          %InsertBlock{
            target: target,
            module: modules.media.id,
            uid: media,
            media: %{gallery: {:gallery, [{:image, c.image.id}, {:video, c.video.id}]}}
          }
        ],
        c.user
      )

      # As a save in the editor leaves the rows
      Repo.update_all(from(r in TableRow, update: [set: [sync_uid: fragment("'row-' || ?", r.id)]]), [])
      Repo.update_all(from(v in Var, where: not is_nil(v.table_row_id)), set: [creator_id: c.user.id])

      before = stored(Page, c.work.id, c.user)
      [alpha, beta, gamma] = c.child_uids

      proposal =
        apply!(
          [
            %SetBlockTable{target: target, block_uid: table, rows: [%{day: "Sunday", open: true}]},
            %SetBlockSelection{target: target, block_uid: selection, identifiers: [identity]},
            %SetBlockMedia{target: target, block_uid: media, ref: "gallery", asset: {:gallery, [{:video, c.video.id}]}},
            %SetRefConfig{target: target, block_uid: alpha, ref: "clip", config: %{autoplay: true}},
            %SetBlockDetails{target: target, block_uid: alpha, anchor: "alpha-case", description: "The first"},
            %SetBlockActive{target: target, block_uid: beta, active: false},
            %DeleteBlock{target: target, block_uid: gamma}
          ],
          c.user
        )

      refute stored(Page, c.work.id, c.user) == before
      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert stored(Page, c.work.id, c.user) == before
    end

    # As an earlier version or a script leaves them: a save gives a row without a
    # `sync_uid` one, and stores an empty text as none
    test "in rows a save completes", c do
      table = Brando.Utils.generate_uid()
      rows = &%SetBlockTable{target: c.target, block_uid: table, rows: for(day <- &1, do: %{day: day})}
      insert = %InsertBlock{target: c.target, module: kinds!(c.user).table.id, uid: table}
      apply!([insert, rows.(["Monday", "Sunday"])], c.user)
      %{id: hours} = Repo.get_by!(Brando.Content.Block, uid: table)
      {2, _} = Repo.update_all(from(r in TableRow, where: r.block_id == ^hours), set: [sync_uid: nil])
      %{id: second} = Repo.get_by!(Brando.Content.Block, uid: c.second)
      Repo.update_all(from(v in Var, where: v.block_id == ^second), set: [value: ""])

      days = fn ->
        [%{"block" => %{"table_rows" => rows}}] =
          Enum.filter(stored(Page, c.page.id, c.user)["entry_blocks"], &(&1["block"]["uid"] == table))

        for %{"vars" => vars} <- rows, %{"key" => "day", "value" => day} <- vars, do: day
      end

      proposal = apply!([rows.(["Friday"])], c.user)
      assert days.() == ["Friday"]
      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert days.() == ["Monday", "Sunday"]
    end

    test "after an import, which adds no revision", c do
      {:ok, _} = Revisions.create_revision(Catalog.load!(Page, c.page.id, c.user), c.user)
      import!(c)
      before = stored(Page, c.page.id, c.user)
      assert before["title"] == "Identity"

      [%{"block" => %{"uid" => uid}} | _] = before["entry_blocks"]
      target = {Page, c.page.id}

      proposal =
        apply!(
          [
            %SetFields{target: target, fields: %{title: "Renamed"}},
            %SetBlockText{target: target, block_uid: uid, ref: "body", text: "<p>Rewritten</p>"}
          ],
          c.user
        )

      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert stored(Page, c.page.id, c.user) == before
    end

    test "every field the entry got since keeps its value", c do
      proposal = apply!([%SetFields{target: c.target, fields: %{title: "Coast in May"}}], c.user)

      # A receipt stored before the schema had `css_classes`: no key, not nil
      %{"entry" => entry} = kept = Repo.get!(Receipt, proposal.id).before[key(c)]
      entry = Map.delete(entry, "css_classes")

      update_before!(proposal, c, %{kept | "entry" => entry, "fingerprint" => digest(entry), "revision" => nil})
      set!(c.page.id, css_classes: "wide")
      update_after!(proposal, c)
      legacy!(proposal)

      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert %{title: "Coast", css_classes: "wide"} = Repo.get!(Page, c.page.id)
    end
  end

  # A module with a table, one with a selection and one with a gallery
  defp kinds!(user) do
    template =
      Repo.insert!(%Brando.Content.TableTemplate{
        uid: Brando.Utils.generate_uid(),
        name: "Opening hours",
        vars: [
          %Var{type: :string, key: "day", label: "Day", sequence: 0},
          %Var{type: :boolean, key: "open", label: "Open", sequence: 1}
        ]
      })

    %{
      table: ProposalFixtures.module!(user, "Hours", "<table></table>", table_template_id: template.id),
      selection:
        ProposalFixtures.module!(user, "Featured", "<div></div>",
          datasource: true,
          datasource_type: :selection,
          datasource_module: "Elixir.BrandoIntegration.ModuleWithDatasource",
          datasource_query: "chosen_pages"
        ),
      media:
        ProposalFixtures.module!(user, "Slides", "<div>{% ref refs.gallery %}</div>",
          refs: [ProposalFixtures.ref("gallery", %{type: "gallery", data: %{}})]
        )
    }
  end

  # The content of `c.identity`, written over the page
  defp import!(c) do
    {:ok, exported} = Transfer.export([%{schema: Page, id: c.identity.id}], c.user, media: false)
    {:ok, archive} = Transfer.read(exported.binary)
    [%{"key" => key}] = archive.bundle["entries"]

    target = %{
      "mode" => "update",
      "id" => c.page.id,
      "publication" => "preserve",
      "attributes" => %{"uri" => c.page.uri}
    }

    {:ok, %{problems: []} = plan} = Transfer.preview(archive, %{key => target}, c.user, dependencies: %{})
    {:ok, _} = Transfer.apply(plan, c.user)
  end

  defp key(c), do: Proposal.key(c.target)
  defp digest(entry), do: entry |> Map.delete("breadcrumbs") |> Brando.Content.Definition.Value.digest()

  defp update_before!(proposal, c, before) do
    receipt = Repo.get!(Receipt, proposal.id)
    receipt |> Ecto.Changeset.change(before: Map.put(receipt.before, key(c), before)) |> Repo.update!()
  end

  defp update_after!(proposal, c) do
    receipt = Repo.get!(Receipt, proposal.id)
    fingerprint = Page |> Catalog.load!(c.page.id, c.user) |> Transfer.entry_fingerprint()
    after_apply = put_in(receipt.after, [key(c), "fingerprint"], fingerprint)
    receipt |> Ecto.Changeset.change(after: after_apply) |> Repo.update!()
  end

  describe "lists" do
    setup c do
      {:ok, article} =
        SyncTest.create_article(
          %{title: "Article", slug: "undo-#{System.unique_integer([:positive])}", language: "en", status: "published"},
          c.user
        )

      for page <- [c.identity, c.naming, c.page], do: {:ok, _} = Brando.Content.create_identifier(Page, page)
      relate!(article, [c.identity, c.naming], c.user)
      %{article: article, article_target: {Article, article.id}}
    end

    test "are put back in their order", c do
      proposal = apply!([related(c, [c.page, c.identity])], c.user)
      assert related_titles(c.article) == ["Coast", "Identity"]

      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert related_titles(c.article) == ["Identity", "Naming"]
    end

    test "changed after the apply are kept, and undo refused", c do
      proposal = apply!([%SetFields{target: c.article_target, fields: %{title: "Renamed"}}], c.user)
      relate!(c.article, [c.naming], c.user)

      assert {:error, message} = Proposals.undo(proposal.id, c.user)
      assert message =~ "Renamed"
      assert related_titles(c.article) == ["Naming"]
      assert Repo.get!(Article, c.article.id).title == "Renamed"
    end

    test "of a receipt that kept no more than its snapshot are not guessed at", c do
      renamed = apply!([%SetFields{target: c.article_target, fields: %{title: "Renamed"}}], c.user)
      legacy!(renamed)
      assert {:ok, _} = Proposals.undo(renamed.id, c.user)
      assert related_titles(c.article) == ["Identity", "Naming"]

      proposal = apply!([related(c, [c.page])], c.user)
      legacy!(proposal)
      assert {:error, message} = Proposals.undo(proposal.id, c.user)
      assert message =~ "not stored in full"
      assert related_titles(c.article) == ["Coast"]
      assert status(proposal) == "applied"
    end

    # The revision and the entry agree on an empty list, which says nothing of
    # what the proposal cleared
    test "of such a receipt are not taken from a revision that is as the entry is now", c do
      {:ok, article} = SyncTest.create_article(article_params("Imported"), c.user)
      insert_related!(article, c.identity)
      target = {Article, article.id}

      proposal = apply!([%SetFields{target: target, fields: %{title: "Cleared", related_entries: []}}], c.user)
      assert related_titles(article) == []
      legacy!(proposal)

      assert {:error, message} = Proposals.undo(proposal.id, c.user)
      assert message =~ "not stored in full"
      assert Repo.get!(Article, article.id).title == "Cleared"
      assert status(proposal) == "applied"
    end

    test "of an entry such a proposal created are not deleted with it", c do
      create =
        &%CreateEntry{schema: Article, ref: "news", fields: Map.take(article_params(&1), [:title, :slug, :language])}

      [kept, plain] = for title <- ["Kept", "Plain"], do: apply!([create.(title)], c.user)
      for proposal <- [kept, plain], do: legacy!(proposal)
      created = &Repo.get!(Receipt, &1.id).mappings["created"]["news"]
      insert_related!(%{id: created.(kept)}, c.identity)

      assert {:error, message} = Proposals.undo(kept.id, c.user)
      assert message =~ "Kept"
      assert related_titles(%{id: created.(kept)}) == ["Identity"]
      assert status(kept) == "applied"

      assert {:ok, _} = Proposals.undo(plain.id, c.user)
      refute Repo.get(Article, created.(plain))
    end
  end

  defp article_params(title),
    do: %{title: title, slug: "undo-#{System.unique_integer([:positive])}", language: "en", status: "published"}

  # As an import or a script writes a row: no revision
  defp insert_related!(article, page) do
    {:ok, identifier} = Brando.Content.get_identifier(Page, page)
    %{related: related, related_key: key} = Article.__schema__(:association, :related_entries)
    Repo.insert!(struct!(related, [{key, article.id}, {:identifier_id, identifier.id}, {:sequence, 0}]))
  end

  defp related(c, pages),
    do: %SetFields{target: c.article_target, fields: %{related_entries: for(page <- pages, do: {:entry, Page, page.id})}}

  defp relate!(article, pages, user) do
    rows =
      for {page, n} <- Enum.with_index(pages) do
        {:ok, identifier} = Brando.Content.get_identifier(Page, page)
        %{identifier_id: identifier.id, sequence: n}
      end

    article = Article |> Repo.get!(article.id) |> Repo.preload(related_entries: :identifier)
    {:ok, _} = article |> Article.changeset(%{related_entries: rows}, user) |> SyncTest.update_article(user)
  end

  defp related_titles(article) do
    article = Article |> Repo.get!(article.id) |> Repo.preload(related_entries: :identifier)
    article.related_entries |> Enum.sort_by(& &1.sequence) |> Enum.map(& &1.identifier.title)
  end

  # A translation takes more than its texts from its source: blocks, rows and the
  # values it controls
  test "a translation is put back with what it took from its source", c do
    {:ok, source} =
      SyncTest.create_article(
        %{
          title: "Tittel",
          slug: "undo-source-#{System.unique_integer([:positive])}",
          language: "no",
          status: "published",
          year: 2000,
          items: [%{label: "En"}, %{label: "To"}],
          quotes: [%{text: "Sitat"}]
        },
        c.user
      )

    TranslationFixtures.add_block(source, c.text_module, c.user, "<p>Avsnitt</p>", 0)
    {:ok, target} = Translations.create_target(Article, source.id, :en, c.user)

    %{items: [first, _second]} = source = Article |> Repo.get!(source.id) |> Repo.preload(:items)
    changes = %{year: 2001, title: "Ny tittel", items: [%{label: "Tre"}, %{id: first.id, label: "En"}]}
    {:ok, _} = source |> Article.changeset(changes, c.user) |> SyncTest.update_article(c.user)
    TranslationFixtures.add_block(source, c.text_module, c.user, "<p>Nytt avsnitt</p>", 1)
    Translations.source_saved(Repo.get!(Article, source.id))

    before = owned(target.id)
    work = open_work(target.id)
    proposal = apply!([%SyncTranslation{target: {Article, target.id}}], c.user)
    applied = owned(target.id)
    for key <- ~w(title year items entry_blocks), do: refute(applied[key] == before[key])
    refute open_work(target.id) == work

    assert {:ok, _} = Proposals.undo(proposal.id, c.user)
    assert owned(target.id) == before
    assert open_work(target.id) == work
  end

  describe "a one-to-one row whose own rows own a gallery and a list" do
    setup c do
      for page <- [c.identity, c.naming], do: {:ok, _} = Brando.Content.create_identifier(Page, page)
      {:ok, article} = SyncTest.create_article(%{article_params("Hotel") | language: "no"}, c.user)
      %{article: article, link: hotel_link!(article, c)}
    end

    test "is left as it is by an undo of another field", c do
      before = owned(c.article.id)
      proposal = apply!([%SetFields{target: {Article, c.article.id}, fields: %{title: "Renamed"}}], c.user)

      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert owned(c.article.id) == before
      assert Repo.get!(ArticleAuthorLink, c.link.id)
    end

    # No proposal writes such a row yet; the document holds it, and is put back as deep
    test "is put back with them", c do
      before = owned(c.article.id)
      %{document: document} = Article |> Repo.get!(c.article.id) |> Baseline.document()
      {:ok, document} = EntryDocument.decode(document, Article, c.article.id)

      {:ok, naming} = Brando.Content.get_identifier(Page, c.naming)
      [related] = Repo.preload(c.link, :related_entries).related_entries
      Repo.update!(Ecto.Changeset.change(related, identifier_id: naming.id))
      Repo.update!(Ecto.Changeset.change(c.link, label: "Annex", gallery_id: nil))
      Repo.insert!(%ArticleAuthorLink{author_id: c.link.author_id, label: "Boathouse"})

      assert {:ok, _} = Revisions.set_entry_to_snapshot(Article, c.article.id, document, c.user)
      assert owned(c.article.id) == before

      Repo.delete!(Repo.get!(ArticleAuthorLink, c.link.id))
      assert {:ok, _} = Revisions.set_entry_to_snapshot(Article, c.article.id, document, c.user)
      assert owned(c.article.id) == before
    end

    # A restore writes the blocks of the entry, not those of its rows
    test "is not put back without the blocks it had", c do
      %{id: block_id} = Repo.get_by!(Brando.Content.Block, uid: c.first)
      Repo.insert!(%ArticleAuthorLink.Blocks{entry_id: c.link.id, block_id: block_id, sequence: 0})
      %{document: document} = Article |> Repo.get!(c.article.id) |> Baseline.document()
      {:ok, document} = EntryDocument.decode(document, Article, c.article.id)

      Repo.delete!(Repo.get!(ArticleAuthorLink, c.link.id))
      without = owned(c.article.id)

      assert {:error, {:not_put_back, [:author]}} =
               Revisions.set_entry_to_snapshot(Article, c.article.id, document, c.user)

      assert owned(c.article.id) == without
    end
  end

  defp hotel_link!(article, c) do
    gallery = Brando.Factory.insert(:gallery, gallery_objects: [gallery_object(c)])

    %{links: [link]} =
      Repo.insert!(%SyncTest.ArticleAuthor{
        article_id: article.id,
        name: "Example Author",
        links: [%ArticleAuthorLink{label: "Example Hotel", gallery_id: gallery.id}]
      })

    {:ok, identifier} = Brando.Content.get_identifier(Page, c.identity)
    related = %ArticleAuthorLink.RelatedEntriesIdentifier{parent_id: link.id, identifier_id: identifier.id, sequence: 0}
    Repo.insert!(related)
    link
  end

  defp gallery_object(c), do: Brando.Factory.build(:gallery_object, image: c.image, creator: c.user)

  # Read in any order
  defp open_work(id) do
    items = Translations.get_pending_version(Article, id).work_items
    Enum.sort(for %{resolved_at: nil} = item <- items, do: {item.kind, item.path})
  end

  # As `stored/3`, with everything the entry owns
  defp owned(id), do: Article |> Repo.get!(id) |> EntryCodec.preload() |> EntryCodec.snapshot() |> without_ids()

  describe "a receipt from before it kept the entries" do
    test "is undone from the revision, when that is how the entry was", c do
      {:ok, _} = Revisions.create_revision(Catalog.load!(Page, c.page.id, c.user), c.user)
      before = stored(Page, c.page.id, c.user)
      proposal = apply!(operations(c), c.user)
      legacy!(proposal)
      # Only the revision is left to go by
      kept = Repo.get!(Receipt, proposal.id).before[key(c)]
      update_before!(proposal, c, put_in(kept, ["entry", "title"], "Something else"))

      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert stored(Page, c.page.id, c.user) == before
    end

    test "is undone from its snapshot, when the revision is older than the entry", c do
      stale_revision!(c)
      before = stored(Page, c.page.id, c.user)
      proposal = apply!(operations(c), c.user)
      legacy!(proposal)

      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert stored(Page, c.page.id, c.user) == before
    end

    test "is refused when neither is how the entry was", c do
      revision = stale_revision!(c)
      proposal = apply!(operations(c), c.user)
      legacy!(proposal)

      kept = Repo.get!(Receipt, proposal.id).before[key(c)]
      update_before!(proposal, c, put_in(kept, ["entry", "title"], "Something else"))

      message = assert_refused(proposal, c)
      assert message =~ "Coast in May"
      assert message =~ "restore an earlier revision"

      Repo.delete_all(from(r in revisions(c.page.id), where: r.revision == ^revision.revision))
      assert_refused(proposal, c)
    end
  end

  describe "undo never puts something else in place of what was there" do
    test "an address another page has taken since", c do
      %{uri: uri} = Repo.get!(Page, c.page.id)
      proposal = apply!([%SetFields{target: c.target, fields: %{title: "Moved", uri: uri <> "-moved"}}], c.user)
      other = Brando.Factory.insert(:page, creator: c.user, title: "Newcomer", uri: uri)

      message = assert_refused(proposal, c)
      assert message =~ "Moved"
      assert message =~ "URI"

      # And undone once the address is free
      set!(other.id, uri: uri <> "-other")
      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert %{title: "Coast", uri: ^uri} = Repo.get!(Page, c.page.id)
    end

    test "an image and a parent page deleted since", c do
      [parent, next_parent] = for title <- ["Old", "New"], do: Brando.Factory.insert(:page, creator: c.user, title: title)
      image = Brando.Factory.insert(:image, creator_id: c.user.id)

      for {before, fields, delete, label} <- [
            {[meta_image_id: image.id], %{meta_image_id: {:image, c.image.id}}, image, "Sharing image"},
            {[parent_id: parent.id], %{parent_id: next_parent.id}, parent, "Parent"}
          ] do
        set!(c.page.id, before)
        proposal = apply!([%SetFields{target: c.target, fields: fields}], c.user)
        Repo.delete!(delete)
        assert assert_refused(proposal, c) =~ label
      end
    end

    test "an entry in a list deleted since", c do
      {:ok, article} = SyncTest.create_article(article_params("Article"), c.user)
      {:ok, identifier} = Brando.Content.create_identifier(Page, c.identity)
      insert_related!(article, c.identity)
      fields = %{title: "Renamed", related_entries: []}
      proposal = apply!([%SetFields{target: {Article, article.id}, fields: fields}], c.user)
      Repo.delete!(identifier)

      assert {:error, message} = Proposals.undo(proposal.id, c.user)
      assert message =~ "Renamed cannot be put back"
      assert message =~ "Related entries"
      assert %{title: "Renamed"} = Repo.get!(Article, article.id)
      assert status(proposal) == "applied"
    end

    test "an image in a block deleted since", c do
      image = Brando.Factory.insert(:image, creator_id: c.user.id)
      uid = Brando.Utils.generate_uid()
      insert = %InsertBlock{target: c.target, module: c.case_module.id, uid: uid, media: %{cover: {:image, image.id}}}
      apply!([insert], c.user)

      media = %SetBlockMedia{target: c.target, block_uid: uid, ref: "cover", asset: {:image, c.image.id}}
      proposal = apply!([media], c.user)
      Repo.delete!(image)
      assert_refused(proposal, c)
    end

    # Stored before colours were checked
    test "a colour that is none, which the proposal did not touch", c do
      module =
        ProposalFixtures.module!(c.user, "Band", "<div>{{ tone }}</div>{% ref refs.body %}",
          refs: [ProposalFixtures.ref("body", %{type: "text", data: %{text: "Default"}})],
          vars: [%{type: "color", key: "tone", label: %{"en" => "Tone", "no" => "Tone"}, value: "#ffffff"}]
        )

      uid = Brando.Utils.generate_uid()
      apply!([%InsertBlock{target: c.target, module: module.id, uid: uid}], c.user)
      Repo.update_all(from(v in Var, where: v.key == "tone" and not is_nil(v.block_id)), set: [value: "seagreen;"])
      before = stored(Page, c.page.id, c.user)

      for operation <- [
            %SetFields{target: c.target, fields: %{title: "Coast in May"}},
            %SetBlockText{target: c.target, block_uid: c.first, ref: "body", text: "<p>Changed</p>"},
            %SetBlockText{target: c.target, block_uid: uid, ref: "body", text: "<p>Changed</p>"}
          ] do
        proposal = apply!([operation], c.user)
        assert {:ok, _} = Proposals.undo(proposal.id, c.user)
        assert stored(Page, c.page.id, c.user) == before
      end
    end
  end

  # A block with a slot of each kind and two variables, which old versions of
  # Brando, imports and migrations have stored values in that a save now writes
  # another way, or refuses
  defp slots!(c) do
    module =
      ProposalFixtures.module!(c.user, "Slots", "<h2>{{ heading }}</h2>{% ref refs.body %}",
        refs: [
          ProposalFixtures.ref("body", %{type: "text", data: %{text: "Default"}}),
          ProposalFixtures.ref("title", %{type: "header", data: %{text: "Default"}}),
          ProposalFixtures.ref("picture", %{type: "picture", data: %{}}),
          ProposalFixtures.ref("gallery", %{type: "gallery", data: %{}}),
          ProposalFixtures.ref("embed", %{
            type: "html",
            data: %{text: "<b>{{ updated_at }}</b>", params: [%{key: "updated_at", type: "text"}]}
          })
        ],
        vars: [
          %{type: "string", key: "heading", label: %{"en" => "Heading"}, value: "Harbour"},
          %{type: "link", key: "link", label: %{"en" => "Link"}}
        ]
      )

    uid = Brando.Utils.generate_uid()
    apply!([%InsertBlock{target: c.target, module: module.id, uid: uid}], c.user)
    uid
  end

  # The stored data of a slot, with every key
  defp slot(uid, name) do
    %{id: id} = Repo.get_by!(Brando.Content.Block, uid: uid)
    Repo.one!(from(r in "content_refs", where: r.block_id == ^id and r.name == ^name, select: r.data))["data"]
  end

  defp put_slot!(uid, name, values) do
    %{id: id} = Repo.get_by!(Brando.Content.Block, uid: uid)
    [data] = Repo.all(from(r in "content_refs", where: r.block_id == ^id and r.name == ^name, select: r.data))
    data = Map.update!(data, "data", &Map.merge(&1, values))
    {1, _} = Repo.update_all(from(r in "content_refs", where: r.block_id == ^id and r.name == ^name), set: [data: data])
  end

  defp values(day), do: %{values: %{"updated_at" => day}}

  # A receipt from before it kept the entries, of an entry without a revision
  defp snapshot_only!(proposal, c) do
    legacy!(proposal)
    update_before!(proposal, c, Map.put(Repo.get!(Receipt, proposal.id).before[key(c)], "revision", nil))
  end

  # A receipt from before, which named the active revision whatever it held
  defp revision_only!(proposal, revision, c) do
    legacy!(proposal)
    update_before!(proposal, c, Map.put(Repo.get!(Receipt, proposal.id).before[key(c)], "revision", revision))
  end

  defp put_block!(uid, values),
    do: {1, _} = Repo.update_all(from(b in Brando.Content.Block, where: b.uid == ^uid), set: values)

  describe "what a slot holds is put back whatever its name" do
    setup c, do: %{uid: slots!(c)}

    test "the id of a heading", c do
      config = &%SetRefConfig{target: c.target, block_uid: c.uid, ref: "title", config: %{id: &1}}
      apply!([config.("coast")], c.user)
      proposal = apply!([config.("beach")], c.user)
      assert slot(c.uid, "title")["id"] == "beach"

      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert slot(c.uid, "title")["id"] == "coast"
    end

    test "a value named as a column, and an edit of it since is kept", c do
      config = &%SetRefConfig{target: c.target, block_uid: c.uid, ref: "embed", config: values(&1)}
      apply!([config.("Monday")], c.user)
      proposal = apply!([config.("Friday")], c.user)

      put_slot!(c.uid, "embed", %{"values" => %{"updated_at" => "Sunday"}})
      assert assert_refused(proposal, c) =~ "changed"
      assert slot(c.uid, "embed")["values"] == %{"updated_at" => "Sunday"}

      put_slot!(c.uid, "embed", %{"values" => %{"updated_at" => "Friday"}})
      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert slot(c.uid, "embed")["values"] == %{"updated_at" => "Monday"}
    end

    # The snapshot of such a receipt leaves that value out
    test "a value named as a column is not guessed at in a receipt from before", c do
      apply!([%SetRefConfig{target: c.target, block_uid: c.uid, ref: "embed", config: values("Monday")}], c.user)
      before = stored(Page, c.page.id, c.user)

      title = apply!([%SetFields{target: c.target, fields: %{title: "Renamed"}}], c.user)
      snapshot_only!(title, c)
      assert {:ok, _} = Proposals.undo(title.id, c.user)
      assert stored(Page, c.page.id, c.user) == before

      text = apply!([%SetBlockText{target: c.target, block_uid: c.uid, ref: "body", text: "<p>New</p>"}], c.user)
      snapshot_only!(text, c)
      assert assert_refused(text, c) =~ "not stored in full"
      assert slot(c.uid, "embed")["values"] == %{"updated_at" => "Monday"}
    end

    # Nor does the fingerprint cover it, so a revision that is older than the
    # value has the fingerprint too
    test "a value named as a column is not taken from an older revision", c do
      apply!([%SetRefConfig{target: c.target, block_uid: c.uid, ref: "embed", config: values("Monday")}], c.user)
      {:ok, {_, {revision, _}}} = Revisions.get_active_revision(Page, c.page.id)
      put_slot!(c.uid, "embed", %{"values" => %{"updated_at" => "Sunday"}})
      before = stored(Page, c.page.id, c.user)

      title = apply!([%SetFields{target: c.target, fields: %{title: "Renamed"}}], c.user)
      revision_only!(title, revision, c)
      assert {:ok, _} = Proposals.undo(title.id, c.user)
      assert stored(Page, c.page.id, c.user) == before
      assert slot(c.uid, "embed")["values"] == %{"updated_at" => "Sunday"}

      # Changed with the text beside it, and gone with its block
      for operation <- [
            %SetBlockText{target: c.target, block_uid: c.uid, ref: "body", text: "<p>New</p>"},
            %DeleteBlock{target: c.target, block_uid: c.uid}
          ] do
        put_slot!(c.uid, "body", %{"text" => "Default"})
        assert stored(Page, c.page.id, c.user) == before
        proposal = apply!([operation], c.user)
        revision_only!(proposal, revision, c)
        assert assert_refused(proposal, c) =~ "not stored in full"
      end
    end

    # The snapshot names the gallery it had by no more than an empty key
    test "a gallery a proposal added, with a receipt from before it kept the entries", c do
      before = stored(Page, c.page.id, c.user)
      gallery = {:gallery, [{:image, c.image.id}]}
      proposal = apply!([%SetBlockMedia{target: c.target, block_uid: c.uid, ref: "gallery", asset: gallery}], c.user)
      refute stored(Page, c.page.id, c.user) == before
      snapshot_only!(proposal, c)

      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert stored(Page, c.page.id, c.user) == before
    end
  end

  describe "old data the proposal did not touch does not stand in the way" do
    setup c, do: %{uid: slots!(c)}

    test "and is left as it is stored", c do
      %{id: id} = Repo.get_by!(Brando.Content.Block, uid: c.uid)
      # From before overrides had a type
      override = %{"object_id" => to_string(c.image.id), "title" => "Old", "use_default_title" => false}
      put_slot!(c.uid, "gallery", %{"gallery_object_overrides" => [override]})

      put_slot!(c.uid, "body", %{
        "text" => "<p>Sea & sun<br/></p>",
        "extensions" => ["", "bold"],
        "footnote_module_set" => ""
      })

      put_slot!(c.uid, "title", %{"class" => " ", "link" => ""})
      put_slot!(c.uid, "picture", %{"title" => "<p></p>"})
      put_block!(c.uid, description: "", anchor: " ")
      Repo.update_all(from(v in Var, where: v.block_id == ^id and v.key == "heading"), set: [value: "  "])

      before = stored(Page, c.page.id, c.user)

      for operation <- [
            %SetBlockText{target: c.target, block_uid: c.first, ref: "body", text: "<p>Changed</p>"},
            %MoveBlock{target: c.target, block_uid: c.second, placement: {:before, c.first}},
            %DeleteBlock{target: c.target, block_uid: c.uid},
            %SetBlockValues{target: c.target, block_uid: c.uid, values: %{link: "https://example.com/new"}},
            %SetRefConfig{target: c.target, block_uid: c.uid, ref: "gallery", config: %{display: "list"}},
            %SetRefConfig{target: c.target, block_uid: c.uid, ref: "body", config: %{type: "lede"}}
          ] do
        proposal = apply!([operation], c.user)
        assert {:ok, _} = Proposals.undo(proposal.id, c.user)
        assert {operation, stored(Page, c.page.id, c.user)} == {operation, before}
      end
    end

    # Utilities has removed the row of the block, so it comes back as a new one
    test "beside a removed block whose row is gone since", c do
      put_block!(c.uid, description: "", anchor: " ")
      put_block!(c.second, description: "")
      before = stored(Page, c.page.id, c.user)

      for uid <- [c.first, c.second] do
        proposal = apply!([%DeleteBlock{target: c.target, block_uid: uid}], c.user)
        {1, _} = Repo.delete_all(from(b in Brando.Content.Block, where: b.uid == ^uid))

        assert {:ok, _} = Proposals.undo(proposal.id, c.user)
        undone = stored(Page, c.page.id, c.user)
        if uid == c.first, do: assert(undone == before)
        assert Enum.map(undone["entry_blocks"], & &1["block"]["uid"]) == [c.first, c.second, c.uid]
        assert List.last(undone["entry_blocks"]) == List.last(before["entry_blocks"])
      end
    end

    # As links were stored before a link to an address let go of its entry
    test "a link to an address with an entry", c do
      %{id: id} = Repo.get_by!(Brando.Content.Block, uid: c.uid)
      {:ok, identifier} = Brando.Content.create_identifier(Page, c.identity)
      link = from(v in Var, where: v.block_id == ^id and v.key == "link")
      values = [link_type: :url, value: "https://example.com", identifier_id: identifier.id]

      for operation <- [
            %SetBlockText{target: c.target, block_uid: c.first, ref: "body", text: "<p>Changed</p>"},
            %SetBlockText{target: c.target, block_uid: c.uid, ref: "body", text: "<p>Changed</p>"},
            %SetBlockValues{target: c.target, block_uid: c.uid, values: %{heading: "Lighthouse"}},
            %SetBlockValues{target: c.target, block_uid: c.uid, values: %{link: "https://example.com/new"}},
            %DeleteBlock{target: c.target, block_uid: c.uid}
          ] do
        {1, _} = Repo.update_all(link, set: values)
        proposal = apply!([operation], c.user)
        assert {:ok, _} = Proposals.undo(proposal.id, c.user)
        assert Var.link_target(Repo.one!(link)) == "https://example.com"
        assert slot(c.uid, "body")["text"] == "Default"
      end
    end

    test "a page without a creator, which a save gives one", c do
      set!(c.page.id, creator_id: nil)
      proposal = apply!([%SetFields{target: c.target, fields: %{title: "Renamed"}}], c.user)
      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert Repo.get!(Page, c.page.id).title == "Coast"
    end

    # The blocks of a migrated page can have it on, or none. A child removed is
    # put back as a new row, and no save writes it
    test "a removed child block with a datasource setting nothing reads", c do
      c = ProposalFixtures.multi_context(c)
      [first, second | _] = c.child_uids
      put_block!(first, datasource: true)
      put_block!(second, datasource: nil)
      children = fn -> stored(Page, c.work.id, c.user)["entry_blocks"] |> List.last() |> get_in(["block", "children"]) end
      before = for child <- children.(), do: Map.delete(child, "datasource")

      proposal = apply!(for(uid <- [first, second], do: %DeleteBlock{target: {Page, c.work.id}, block_uid: uid}), c.user)
      assert length(children.()) == length(before) - 2
      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert for(child <- children.(), do: Map.delete(child, "datasource")) == before
    end

    # An old module's form stored them so. The child is put back as a new row, and
    # a save reads "" as nothing and nil as every extension
    test "a removed child block whose text has an empty extension", c do
      c = ProposalFixtures.multi_context(c)

      extensions = fn ->
        for uid <- c.child_uids, Repo.get_by(Brando.Content.Block, uid: uid), do: slot(uid, "info")["extensions"]
      end

      for {uid, values} <- Enum.zip(c.child_uids, [["", "bold"], [""], [nil]]),
          do: put_slot!(uid, "info", %{"extensions" => values})

      proposal = apply!(for(uid <- c.child_uids, do: %DeleteBlock{target: {Page, c.work.id}, block_uid: uid}), c.user)
      assert extensions.() == []
      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert extensions.() == [["bold"], [], ["all"]]
    end
  end

  # What the proposal replaced comes back as a save writes it now
  test "old rich text, an empty text and an emptied caption a proposal replaced", c do
    uid = slots!(c)
    put_slot!(uid, "body", %{"text" => "<p>Sea & sun<br/></p>"})
    put_slot!(uid, "title", %{"text" => ""})
    put_slot!(uid, "picture", %{"title" => "<p></p>"})

    proposal =
      apply!(
        [
          %SetBlockText{target: c.target, block_uid: uid, ref: "body", text: "<p>Changed</p>"},
          %SetBlockText{target: c.target, block_uid: uid, ref: "title", text: "Changed"},
          %SetRefConfig{target: c.target, block_uid: uid, ref: "picture", config: %{title: "Changed"}}
        ],
        c.user
      )

    assert {:ok, _} = Proposals.undo(proposal.id, c.user)
    assert slot(uid, "body")["text"] == "<p>Sea &amp; sun<br></p>"
    assert slot(uid, "title")["text"] == nil
    assert slot(uid, "picture")["title"] == nil

    # Markup a save refuses is named, and the entry left as it is
    put_slot!(uid, "body", %{"text" => ~s(<p onclick="alert">Sea</p>)})
    proposal = apply!([%SetBlockText{target: c.target, block_uid: uid, ref: "body", text: "<p>Changed</p>"}], c.user)
    assert assert_refused(proposal, c) =~ "Blocks"
  end

  describe "the status and the dates" do
    test "an expired page a proposal published again comes back expired", c do
      expiry = DateTime.add(DateTime.utc_now(:second), -1, :day)
      published = DateTime.add(expiry, -7, :day)
      set!(c.page.id, status: :disabled, publish_at: published, unpublish_at: expiry)
      proposal = apply!([%SetFields{target: c.target, fields: %{status: "published"}}], c.user)
      assert %{status: :published, unpublish_at: nil} = Repo.get!(Page, c.page.id)

      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert %{status: :disabled, publish_at: ^published, unpublish_at: ^expiry} = Repo.get!(Page, c.page.id)
    end

    # It expired while it was a draft, and the job that would have ended it is gone
    test "a page whose expiry has passed since is not online again", c do
      expiry = DateTime.add(DateTime.utc_now(:second), -1, :minute)
      set!(c.page.id, status: :draft, publish_at: DateTime.add(expiry, -7, :day), unpublish_at: expiry)

      for status <- [:published, :pending] do
        snapshot = Map.take(%{c.page | status: status}, [:__struct__, :__meta__, :id, :status])
        assert {:ok, _} = Revisions.set_entry_to_snapshot(Page, c.page.id, snapshot, c.user)
        assert %{status: :disabled, unpublish_at: ^expiry} = Repo.get!(Page, c.page.id)
      end
    end

    # The job for its publishing date found it published, or a draft. As pending
    # again nothing would publish it: the sweep takes the dates of a week.
    test "a pending page whose publishing date has passed comes back published", c do
      passed = DateTime.add(DateTime.utc_now(:second), -30, :day)

      for {status, applied} <- [{"published", :published}, {"draft", :draft}] do
        set!(c.page.id, title: "Coast", status: :pending, publish_at: passed)
        proposal = apply!([%SetFields{target: c.target, fields: %{title: "Renamed", status: status}}], c.user)
        assert %{status: ^applied} = Repo.get!(Page, c.page.id)

        assert {:ok, _} = Proposals.undo(proposal.id, c.user)
        assert %{title: "Coast", status: :published, publish_at: ^passed} = Repo.get!(Page, c.page.id)
      end

      # Not one that has expired too
      set!(c.page.id, status: :pending, unpublish_at: DateTime.add(passed, 1, :day))
      proposal = apply!([%SetFields{target: c.target, fields: %{status: "draft"}}], c.user)
      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert %{status: :disabled} = Repo.get!(Page, c.page.id)
    end

    test "a pending page whose publishing date is to come is pending again", c do
      date = DateTime.add(DateTime.utc_now(:second), 1, :day)
      set!(c.page.id, status: :pending, publish_at: date)
      proposal = apply!([%SetFields{target: c.target, fields: %{status: "published"}}], c.user)
      assert %{status: :published} = Repo.get!(Page, c.page.id)
      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert %{status: :pending, publish_at: ^date} = Repo.get!(Page, c.page.id)
    end

    test "a page published without a date gets none", c do
      set!(c.page.id, status: :published, publish_at: nil)
      proposal = apply!([%SetFields{target: c.target, fields: %{status: "draft"}}], c.user)

      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
      assert %{status: :published, publish_at: nil} = Repo.get!(Page, c.page.id)
    end
  end

  # The release before undoes from the revision the receipt names, so it names
  # one only if that is how the entry was
  test "the receipt names the active revision only when it holds the entry, lists included", c do
    revision = &Repo.get!(Receipt, &1.id).before[&2]["revision"]
    set_title = &apply!([%SetFields{target: &1, fields: %{title: &2}}], c.user)

    {:ok, page} = Brando.Pages.update_page(c.page.id, %{title: "Saved"}, c.user)
    {:ok, {_, {number, _}}} = Revisions.get_active_revision(Page, page.id)
    assert revision.(set_title.(c.target, "Coast in May"), key(c)) == number

    stale_revision!(c)
    assert revision.(set_title.(c.target, "Coast in June"), key(c)) == nil

    {:ok, article} = SyncTest.create_article(article_params("Listed"), c.user)
    {:ok, _} = Brando.Content.create_identifier(Page, c.identity)
    key = Proposal.key({Article, article.id})
    assert is_integer(revision.(set_title.({Article, article.id}, "Renamed"), key))
    insert_related!(article, c.identity)
    assert revision.(set_title.({Article, article.id}, "Renamed again"), key) == nil
  end

  test "what the receipt keeps is used only as it was stored", c do
    stale_revision!(c)
    proposal = apply!(operations(c), c.user)
    kept = Repo.get!(Receipt, proposal.id).before[key(c)]
    update_before!(proposal, c, put_in(kept, ["entry", "title"], "Something else"))

    # Another entry's content under this key
    other = apply!([%SetFields{target: {Page, c.identity.id}, fields: %{title: "Other"}}], c.user)
    undo = Repo.one!(from(r in Receipt, where: r.id == ^other.id, select: r.undo))
    renamed = undo |> :erlang.binary_to_term() |> rename_document(c)
    Repo.update_all(from(r in Receipt, where: r.id == ^proposal.id), set: [undo: :erlang.term_to_binary(renamed)])

    assert_refused(proposal, c)
  end

  defp rename_document(%{documents: documents}, c),
    do: %{documents: Map.new(documents, fn {_key, document} -> {key(c), document} end), saved: %{}}

  describe "a receipt that cannot be read" do
    setup c do
      proposal = apply!([%SetFields{target: c.target, fields: %{title: "Coast in May"}}], c.user)
      # Nor is there an older one to go by
      Repo.delete_all(revisions(c.page.id))
      %{proposal: proposal, receipt: from(r in Receipt, where: r.id == ^proposal.id)}
    end

    defp put_undo!(c, fun) do
      undo = c.receipt |> select([r], r.undo) |> Repo.one!() |> :erlang.binary_to_term()
      Repo.update_all(c.receipt, set: [undo: :erlang.term_to_binary(fun.(undo))])
    end

    test "being a newer release's, is refused, saying so", c do
      put_undo!(c, fn undo ->
        update_in(undo.documents[Proposal.key(c.target)], fn document ->
          {:ok, entry} = EntryDocument.decode(document.document)
          <<"brando:entry", 1, rest::binary>> = EntryDocument.encode(entry, withhold: true)
          newer = <<"brando:entry", 2, rest::binary>>
          %{document | document: newer, digest: :sha256 |> :crypto.hash(newer) |> Base.encode16(case: :lower)}
        end)
      end)

      assert assert_refused(c.proposal, c) =~ "newer release"
    end

    # The snapshot the review reads still says how the title was
    test "being damaged, goes by the snapshot when that says it all, and is refused when not", c do
      list = apply!([%DeleteBlock{target: c.target, block_uid: c.first}], c.user)
      Repo.update_all(from(r in Receipt, where: r.id == ^list.id), set: [undo: <<131, 104, 3>>])
      assert {:ok, _} = Proposals.undo(list.id, c.user)
      assert ["<p>One</p>", "<p>Two</p>"] = page_texts(c)

      Repo.update_all(c.receipt, set: [undo: <<131, 104, 3>>, before: %{}])
      assert assert_refused(c.proposal, c) =~ "is not stored in full"
    end

    test "for its review shows no changes, and says why", c do
      key = Proposal.key(c.target)
      assert {:ok, applied} = Proposals.get(c.proposal.id, c.user)
      assert [%{problems: [], changes: [_]}] = Review.entries(applied)

      before = c.receipt |> select([r], r.before) |> Repo.one!() |> put_in([key, "entry", "status"], %{"no" => "status"})
      Repo.update_all(c.receipt, set: [before: before])

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, applied} = Proposals.get(c.proposal.id, c.user)
        assert [%{problems: [%{message: message}], changes: [], title: "Coast in May"}] = Review.entries(applied)
        assert message =~ "cannot be read"
      end)
    end

    defp page_texts(c) do
      page = Catalog.load!(Page, c.page.id, c.user)
      for %{block: %{refs: [ref]}} <- page.entry_blocks, do: ref.data.data.text
    end
  end

  test "what the receipt keeps goes with an entry deleted for good", c do
    kept? = fn proposal -> Repo.one!(from(r in Receipt, where: r.id == ^proposal.id, select: not is_nil(r.undo))) end
    title = &%SetFields{target: {Page, &1.id}, fields: %{title: "Renamed"}}
    [proposal, other] = for page <- [c.page, c.identity], do: apply!([title.(page)], c.user)
    assert kept?.(proposal) and kept?.(other)

    {:ok, _} = Brando.Repo.soft_delete(Repo.get!(Page, c.page.id))
    assert kept?.(proposal)
    {:ok, :ok} = Repo.transaction(fn -> Brando.SoftDelete.Query.purge_entries(Page, [c.page.id], c.user) end)

    refute Repo.get(Page, c.page.id)
    refute kept?.(proposal)
    assert kept?.(other)
    assert {:error, _} = Proposals.undo(proposal.id, c.user)
  end

  # Neither type keeps revisions
  test "and with one of a type without revisions, deleted at once or from the trash", c do
    alias Brando.SyncLockedTest

    {:ok, article} = SyncLockedTest.create_article(article_params("Article"), c.user)
    proposal = apply!([%SetFields{target: {SyncLockedTest.Article, article.id}, fields: %{title: "Renamed"}}], c.user)
    kept? = fn id -> Repo.one!(from(r in Receipt, where: r.id == ^id, select: not is_nil(r.undo))) end
    assert kept?.(proposal.id)
    {:ok, _} = SyncLockedTest.delete_article(article.id, c.user)
    refute kept?.(proposal.id)

    receipts =
      for name <- ["Purged", "Kept"] do
        project = Repo.insert!(%Project{title: name, slug: name, deleted_at: DateTime.utc_now(:second)})
        entry = %{"schema" => to_string(Project), "id" => project.id, "fingerprint" => ""}
        base = Map.take(Repo.get!(Receipt, proposal.id), [:actor_id, :scope, :before, :version, :mappings])
        after_apply = %{Proposal.key({Project, project.id}) => entry}
        receipt = struct!(Receipt, Map.merge(base, %{id: Ecto.UUID.generate(), after: after_apply, undo: "kept"}))
        {project.id, Repo.insert!(receipt).id}
      end

    [{purged, gone}, {_, kept}] = receipts
    {:ok, :ok} = Repo.transaction(fn -> Brando.SoftDelete.Query.purge_entries(Project, [purged], c.user) end)
    refute kept?.(gone)
    assert kept?.(kept)
  end

  describe "several entries" do
    # The entries are put back in the order of their keys, so the last one fails
    # after the first is written
    setup c do
      [first, last] = Enum.sort_by([c.page, c.identity], &Proposal.key({Page, &1.id}))
      [%{block: %{uid: uid, module_id: module_id}} | _] = Catalog.load!(Page, last.id, c.user).entry_blocks
      module = Repo.get!(Brando.Content.Module, module_id)

      operations = [
        %SetFields{target: {Page, first.id}, fields: %{title: "First, renamed"}},
        %DeleteBlock{target: {Page, last.id}, block_uid: uid},
        %CreateEntry{
          schema: Page,
          ref: "news",
          fields: %{title: "News", uri: "news-#{first.id}", language: "en", template: "default.html"}
        }
      ]

      before = for page <- [first, last], do: stored(Page, page.id, c.user)
      proposal = apply!(operations, c.user)
      Phoenix.PubSub.subscribe(Brando.pubsub(), Brando.Tenant.Topic.scoped("brando:mutations:#{inspect(Page)}"))
      %{first: first, last: last, last_module: module, before: before, proposal: proposal}
    end

    test "are all left as they are when one cannot be put back, and nobody hears of it", c do
      # The block undo would bring back is of a module in the trash
      {:ok, _} =
        c.last_module |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update()

      applied = for page <- [c.first, c.last], do: stored(Page, page.id, c.user)
      created = Repo.get!(Receipt, c.proposal.id).mappings["created"]["news"]

      assert {:error, _} = Proposals.undo(c.proposal.id, c.user)

      assert for(page <- [c.first, c.last], do: stored(Page, page.id, c.user)) == applied
      assert is_nil(Repo.get!(Page, created).deleted_at)
      assert status(c.proposal) == "applied"
      # Other tests' pages are announced on the same topic
      for id <- [c.first.id, c.last.id, created], do: refute_received({:mutation, Page, %{id: ^id}, _})

      # And undone once the module is back
      Repo.update_all(from(m in Brando.Content.Module, where: m.id == ^c.last_module.id), set: [deleted_at: nil])
      assert {:ok, _} = Proposals.undo(c.proposal.id, c.user)
      assert for(page <- [c.first, c.last], do: stored(Page, page.id, c.user)) == c.before
    end

    test "are announced once all are put back", c do
      assert {:ok, _} = Proposals.undo(c.proposal.id, c.user)

      for page <- [c.first, c.last] do
        id = page.id
        assert_received {:mutation, Page, %{id: ^id}, :updated}
      end

      created = Repo.get!(Receipt, c.proposal.id).mappings["created"]["news"]
      assert_received {:mutation, Page, %{id: ^created}, :deleted}
    end
  end

  test "needs the permission to restore and change each entry, with groups", c do
    alias Brando.Authorization.{Groups, Scope}

    put_test_env(:authorization_mode, :groups)
    superuser = Brando.Factory.insert(:random_user, role: :superuser)
    {:ok, _} = Brando.Authorization.Migration.run()
    owner = Scope.standalone(superuser)
    editor = Brando.Factory.insert(:random_user, role: :user)

    [restores, changes] =
      for {name, actions} <- [{"Restore", [:read, :update, :publish, :restore]}, {"Change", [:read, :update, :publish]}] do
        keys = Enum.map(actions, &Brando.Authorization.Catalog.get(&1, Page).key)
        {:ok, group} = Groups.create(owner, %{name: "#{name} pages"}, ["brando.admin.access" | keys])
        group
      end

    {:ok, :ok} = Groups.add_member(owner, restores.id, editor.id)
    before = stored(Page, c.page.id, c.user)
    proposal = apply!([%SetFields{target: c.target, fields: %{title: "Coast in May"}}], editor)

    {:ok, :ok} = Groups.remove_member(owner, restores.id, editor.id)
    assert {:error, _} = Proposals.undo(proposal.id, editor)
    {:ok, :ok} = Groups.add_member(owner, changes.id, editor.id)
    assert {:error, _} = Proposals.undo(proposal.id, editor)
    assert Repo.get!(Page, c.page.id).title == "Coast in May"

    {:ok, :ok} = Groups.add_member(owner, restores.id, editor.id)
    # Someone else's proposal is not theirs to undo
    assert {:error, _} = Proposals.undo(proposal.id, c.user)
    assert {:ok, _} = Proposals.undo(proposal.id, editor)
    assert stored(Page, c.page.id, c.user) == before
  end

  describe "with groups" do
    alias Brando.Authorization.{Groups, Scope}

    setup do
      put_test_env(:authorization_mode, :groups)
      superuser = Brando.Factory.insert(:random_user, role: :superuser)
      {:ok, _} = Brando.Authorization.Migration.run()
      %{owner: Scope.standalone(superuser), editor: Brando.Factory.insert(:random_user, role: :user)}
    end

    defp group!(c, actions) do
      keys = Enum.map(actions, &Brando.Authorization.Catalog.get(&1, Page).key)
      name = Enum.map_join(actions, " ", &to_string/1)
      {:ok, group} = Groups.create(c.owner, %{name: name}, ["brando.admin.access" | keys])
      {:ok, :ok} = Groups.add_member(c.owner, group.id, c.editor.id)
      group
    end

    defp leave!(c, group), do: {:ok, :ok} = Groups.remove_member(c.owner, group.id, c.editor.id)

    # Applying publishes a page without a date at once, and stamps when. That is
    # no scheduling, and neither is taking the stamp away again
    test "a publishing takes the permission to publish to undo, not to schedule", c do
      set!(c.page.id, status: :draft, publish_at: nil)
      group!(c, [:read, :update, :restore])
      publishers = group!(c, [:publish])
      proposal = apply!([%SetFields{target: c.target, fields: %{status: "published"}}], c.editor)
      assert %{status: :published, publish_at: %DateTime{}} = published = Repo.get!(Page, c.page.id)

      leave!(c, publishers)
      assert {:error, message} = Proposals.undo(proposal.id, c.editor)
      assert message == "You do not have permission to undo the changes to Coast. Nothing was changed."
      assert Repo.get!(Page, c.page.id) == published

      {:ok, :ok} = Groups.add_member(c.owner, publishers.id, c.editor.id)
      assert {:ok, _} = Proposals.undo(proposal.id, c.editor)
      assert %{status: :draft, publish_at: nil} = Repo.get!(Page, c.page.id)

      # A date to come is scheduling
      date = DateTime.add(DateTime.utc_now(:second), 1, :day)

      snapshot =
        Map.take(%{c.page | status: :pending, publish_at: date}, [:__struct__, :__meta__, :id, :status, :publish_at])

      assert {:error, :forbidden} = Revisions.set_entry_to_snapshot(Page, c.page.id, snapshot, c.editor)
      assert %{status: :draft, publish_at: nil} = Repo.get!(Page, c.page.id)
    end

    test "a created entry takes the permission to delete it to undo", c do
      group!(c, [:read, :create, :update, :restore])
      fields = %{title: "News", uri: "news-#{c.page.id}", language: "en", template: "default.html"}
      proposal = apply!([%CreateEntry{schema: Page, ref: "news", fields: fields}], c.editor)

      assert {:error, message} = Proposals.undo(proposal.id, c.editor)
      assert message == "You do not have permission to undo the changes to News. Nothing was changed."
      assert is_nil(Repo.get!(Page, Repo.get!(Receipt, proposal.id).mappings["created"]["news"]).deleted_at)
    end
  end
end
