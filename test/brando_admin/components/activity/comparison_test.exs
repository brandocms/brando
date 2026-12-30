defmodule BrandoAdmin.Components.Activity.ComparisonTest do
  # What a comparison shows of revisions from before a field or a list, of
  # records that are gone or not the viewer's to read, and of one that cannot be
  # read: in the activity log (`Comparison`) and in the editor (`Impact.Dynamic`)
  use Brando.ConnCase, async: true, group: :shared_locks

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Brando.Authorization.{Boundary, Catalog, Groups, Scope}
  alias Brando.Content.Blocks
  alias Brando.Content.Transfer.EntryCodec
  alias Brando.EntryDocument
  alias Brando.Galleries.{Gallery, GalleryObject}
  alias Brando.Images.Image
  alias Brando.Impact.{Dynamic, Resources}
  alias Brando.ProposalFixtures
  alias Brando.Repo
  alias Brando.Revisions
  alias Brando.StoredVersions, as: Stored
  alias Brando.SyncTest
  alias Brando.SyncTest.Article
  alias Brando.Translations
  alias BrandoAdmin.Components.Activity
  alias BrandoAdmin.Components.Activity.Comparison
  alias BrandoAdmin.Components.Form.DraftPreview
  alias BrandoAdmin.Components.Form.Drafts
  alias Ecto.Association.NotLoaded
  alias Ecto.Changeset

  setup do
    user = Stored.insert!()
    article = Article |> Repo.get!(Stored.article_id()) |> EntryCodec.preload()
    %{user: user, article: article, blueprint: Article.__form__(:notes)}
  end

  # As it was before the schema got a text, two lists, a block field and a
  # block's anchor
  defp older(article) do
    article
    |> Map.drop([:subtitle, :quotes, :items, :entry_notes])
    |> Map.update!(:entry_blocks, fn links -> Enum.map(links, &%{&1 | block: Map.delete(&1.block, :anchor)}) end)
  end

  defp changed(sections),
    do: for(%{before: a, after: b} = s when a != b <- sections, do: {texts(s.before), texts(s.after)})

  defp texts(lines), do: Enum.map(lines, & &1.text)

  defp build(from, to, user), do: Comparison.build(Article, Stored.article_id(), from, to, user)

  # The sections the review shows of two versions
  defp versions(c, entry, from, to) do
    request = %{scope: Resources.scope(), entry: entry, blueprint: c.blueprint, revisioned?: true}

    with {:ok, pair} <- Dynamic.versions(request, from, to, c.user) do
      [before, proposed] =
        for entry <- [pair.before, pair.proposed], do: Drafts.saved_payload(Article, c.blueprint, entry, c.user)

      {pair, changed(DraftPreview.comparisons(before, proposed, schema: Article, blueprint: c.blueprint))}
    end
  end

  for {format, documents?} <- [{"terms", false}, {"documents", true}] do
    describe "revisions stored as #{format}" do
      setup c do
        put_test_env(:store_entry_documents, unquote(documents?))
        Stored.revision!(c.article, 0, &older/1)
        Stored.revision!(%{c.article | title: "Fjellet"}, 1)
        Stored.revision!(Map.merge(c.article, %{title: "Skogen", year: 2027}), 2, &Map.drop(&1, [:slug]))
        :ok
      end

      test "are compared without what one of them says nothing of", c do
        assert {:ok, %{from: 0, to: 1, sections: sections}} = build(0, 1, c.user)
        assert [{before, proposed}] = changed(sections)
        assert {["Kysten"], ["Fjellet"]} == {before -- proposed, proposed -- before}

        # Neither side's lack counts, whichever way
        assert {:ok, %{sections: sections}} = build(0, 2, c.user)
        assert [{before, proposed}] = changed(sections)

        assert {["Kysten", "2026"], ["Skogen", "2027"]} ==
                 {Enum.sort(before -- proposed, :desc), Enum.sort(proposed -- before, :desc)}
      end

      test "are compared with the entry the same way, saved or being edited", c do
        {pair, changed} = versions(c, c.article, "saved", "0")
        assert changed == []
        assert %{subtitle: "Langs havet", items: [_, _], entry_notes: [%{block: note}]} = pair.proposed
        assert note.id == hd(c.article.entry_notes).block.id
        assert hd(pair.proposed.entry_blocks).block.anchor == "kyst"

        {:ok, saved} = Dynamic.load(Article, Stored.article_id(), c.user)
        working = %{saved | title: "Utkast", subtitle: "Ikke lagret"}
        {pair, changed} = versions(c, working, "working", "0")
        assert pair.proposed.subtitle == "Ikke lagret"
        assert [{before, proposed}] = changed
        assert {["Utkast"], ["Kysten"]} == {before -- proposed, proposed -- before}

        {_pair, changed} = versions(c, c.article, "0", "2")
        assert [{before, proposed}] = changed
        assert Enum.sort(before -- proposed) == ["2026", "Kysten"]
        assert Enum.sort(proposed -- before) == ["2027", "Skogen"]
      end
    end
  end

  # A restore refuses it (`Brando.Revisions.ChangedSinceTest`), and the editor
  # reads here what to change
  test "a value its field no longer takes is shown as it was stored, in both", c do
    [item, other] = c.article.items
    Stored.revision!(c.article, 0)
    Stored.revision!(%{c.article | year: "around 1900", language: :sv, items: [%{item | label: 7}, other]}, 1)

    assert {:ok, %{sections: sections}} = build(0, 1, c.user)
    {pair, reviewed} = versions(c, c.article, "saved", "1")

    for changed <- [changed(sections), reviewed] do
      assert [{before, proposed}] = changed
      assert ["2026", "no"] == Enum.sort(before -- proposed) -- [item.label]
      assert ["around 1900", "sv"] == Enum.sort(proposed -- before) -- ["7"]
    end

    assert [%{label: 7, link: link}, %{label: label}] = pair.proposed.items
    assert {link, label} == {item.link, other.label}
  end

  test "an image that is gone, and one the viewer may not read, are both unavailable", c do
    put_test_env(:authorization_mode, :groups)
    {:ok, _} = Brando.Authorization.Migration.run()
    viewer = Brando.Factory.insert(:random_user, role: :user)
    keys = ["brando.admin.access", Catalog.get(:read, Article).key]
    {:ok, group} = Groups.create(Scope.standalone(c.user), %{name: "Articles"}, keys)
    {:ok, :ok} = Groups.add_member(Scope.standalone(c.user), group.id, viewer.id)

    # The cover is hidden from the viewer, the picture in the block gone
    Stored.revision!(c.article, 0)
    Repo.delete_all(from(i in Image, where: i.id == ^Stored.image_id(1)))
    Repo.update_all(from(a in Article, where: a.id == ^Stored.article_id()), set: [cover_id: nil])
    article = Article |> Repo.get!(Stored.article_id()) |> EntryCodec.preload()
    Stored.revision!(article, 1)

    Boundary.with_scope(Scope.standalone(viewer), fn ->
      blueprint = Article.__form__(:elsewhere)
      assert {:ok, %{sections: sections}} = build(0, 1, viewer)
      shown = inspect(sections, limit: :infinity)
      assert shown =~ "Unavailable Image"
      refute shown =~ "harbour.jpg"
      refute shown =~ "beach.jpg"

      request = %{scope: Resources.scope(), entry: article, blueprint: blueprint, revisioned?: true}
      assert {:ok, %{before: %{cover: nil, cover_id: id}}} = Dynamic.versions(request, "0", "1", viewer)
      assert id == Stored.image_id(0)
    end)
  end

  # A module's refs are copied into a new block without their galleries loaded, so
  # the revision of the save that creates an entry holds them as not loaded. That
  # says nothing of another ref's gallery, and of a ref without one all there is.
  describe "a gallery that has changed" do
    setup c do
      refs = [
        ProposalFixtures.ref("body", %{type: "text", data: %{text: "Harbours"}}),
        ProposalFixtures.ref("shots", %{type: "gallery", data: %{type: "slider"}})
      ]

      %{module: ProposalFixtures.module!(c.user, "Gallery", "{% ref refs.body %}{% ref refs.shots %}", refs: refs)}
    end

    # As the editor makes a block of the module, with these images picked in it
    defp block(c, images) do
      objects =
        for {image, n} <- Enum.with_index(images), do: %GalleryObject{image_id: Stored.image_id(image), sequence: n}

      gallery = %Gallery{config_target: "default", gallery_objects: objects}
      block = Blocks.build_module_block(c.module.id, c.user.id, nil, Article.Blocks, :module)

      refs =
        for ref <- Changeset.get_assoc(block, :refs, :struct),
            do: if(ref.name == "shots", do: %{ref | gallery: gallery}, else: ref)

      Changeset.put_assoc(block, :refs, refs)
    end

    defp placed(block, n),
      do: %Article.Blocks{sequence: n} |> Changeset.change() |> Changeset.put_assoc(:block, block)

    # The revision holds the last block's text ref as the save left it. A document
    # says that it has no gallery.
    defp unloaded!(id, number) do
      revision = Repo.get_by!(Revisions.Revision, entry_id: id, revision: number)
      {:ok, format, stored} = EntryDocument.read(revision.encoded_entry)
      %{block: %{refs: refs}} = List.last(stored.entry_blocks)
      assert %{gallery: gallery, gallery_id: nil} = Enum.find(refs, &(&1.name == "body"))
      assert if(format == 0, do: is_struct(gallery, NotLoaded), else: is_nil(gallery))
    end

    defp gallery_objects(%{block: %{refs: refs}}, name), do: Enum.find(refs, &(&1.name == name)).gallery.gallery_objects

    test "since the save that created the entry is shown, and comes back with it", c do
      {:ok, %{id: id}} =
        %Article{}
        |> Article.changeset(%{title: "Havner", slug: "havner", language: "no", status: "draft"}, c.user)
        |> Changeset.put_assoc(:entry_blocks, [placed(block(c, [0, 1]), 0)])
        |> SyncTest.create_article(c.user)

      unloaded!(id, 0)
      {:ok, article} = Translations.load_entry(Article, id)
      [_, second] = article.entry_blocks |> hd() |> gallery_objects("shots")
      Repo.delete!(second)
      {:ok, article} = Translations.load_entry(Article, id)
      {:ok, %{revision: 1}} = Revisions.create_revision(article, c.user)

      assert {:ok, %{sections: sections}} = Comparison.build(Article, id, 0, 1, c.user)
      assert [{before, proposed}] = changed(sections)
      assert "beach.jpg" in (before -- proposed) and proposed -- before == []

      {_pair, reviewed} = versions(c, article, "saved", "0")
      assert [{before, proposed}] = reviewed
      assert "beach.jpg" in (proposed -- before) and before -- proposed == []

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, _} = Revisions.set_entry_to_revision(Article, id, 0, c.user)
      end)

      {:ok, article} = Translations.load_entry(Article, id)
      assert [_, _] = article.entry_blocks |> hd() |> gallery_objects("shots")
    end

    # The older one from the release before documents, the newer from a save that
    # adds a block
    test "since a revision stored by an earlier release is shown beside a new block", c do
      Stored.insert_revision!(Article, Stored.article_id(), 0, Stored.read("plain.etf"))
      {:ok, article} = Translations.load_entry(Article, Stored.article_id())
      [_, beach, _] = article.entry_blocks |> hd() |> gallery_objects("gallery")
      Repo.delete!(beach)
      {:ok, article} = Translations.load_entry(Article, Stored.article_id())

      {:ok, article} =
        article
        |> Changeset.change()
        |> Changeset.put_assoc(:entry_blocks, article.entry_blocks ++ [placed(block(c, []), 2)])
        |> Repo.update()

      {:ok, %{revision: 1}} = Revisions.create_revision(article, c.user)
      unloaded!(article.id, 1)

      assert {:ok, %{sections: sections}} = build(0, 1, c.user)
      assert [{before, proposed}, {[], added}] = changed(sections)
      assert Enum.count(before -- proposed, &(&1 == "beach.jpg")) == 1
      assert "Harbours" in added
    end
  end

  test "one that cannot be read says why, in both", c do
    <<"brando:entry", 1, rest::binary>> = EntryDocument.encode(c.article)
    Stored.insert_revision!(Article, Stored.article_id(), 0, Stored.read("plain.etf"))
    Stored.insert_revision!(Article, Stored.article_id(), 1, <<"brando:entry", 2, rest::binary>>)
    Stored.insert_revision!(Article, Stored.article_id(), 2, binary_part(rest, 0, 200))

    for {number, reason, message} <- [{1, {:newer_format, 2}, "A newer release"}, {2, :invalid_snapshot, "is damaged"}] do
      assert build(0, number, c.user) == {:error, reason}
      assert versions(c, c.article, "saved", "#{number}") == {:error, reason}
      assert render_component(&Activity.comparison/1, id: "comparison", comparison: {:error, reason}) =~ message
    end
  end
end
