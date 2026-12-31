defmodule Brando.Revisions.ChangedSinceTest do
  # Restoring a revision whose entry, schema or blocks are not what they were
  # when it was stored: what it does not say anything of stays as it is, what it
  # says is empty is emptied, and nothing of another entry's is touched. Each is
  # tried with a revision as Brando stores it, and with a document.
  use Brando.ConnCase, async: true, group: :shared_locks

  import Ecto.Query, only: [from: 2]

  alias Brando.Activity
  alias Brando.Content.Block
  alias Brando.Content.Transfer.EntryCodec
  alias Brando.EntryDocument
  alias Brando.Galleries.GalleryObject
  alias Brando.Pages.Page
  alias Brando.Repo
  alias Brando.Revisions
  alias Brando.StoredVersions, as: Stored
  alias Brando.SyncTest.Article
  alias Brando.SyncTest.ArticleAuthorLink
  alias Brando.SyncTest.ArticleItem
  alias Brando.Worker.EntryPublisher

  setup do
    user = Stored.insert!()
    # Restored entries are rendered by a job
    %{user: user, article: article()}
  end

  defp article, do: Article |> Repo.get!(Stored.article_id()) |> EntryCodec.preload()

  defp block!(uid), do: Repo.get_by!(Block, uid: "stored-block-#{uid}")

  # What it holds of its own, whichever rows hold it. A picture is known by its name.
  defp owned(id) do
    article = Article |> Repo.get!(id) |> EntryDocument.complete()
    article |> Stored.map_pictures(&GalleryObject.named/1) |> EntryDocument.held(nil)
  end

  # The public page's blocks
  defp render do
    {:ok, article} = Brando.Content.Blocks.render_entry(Article, Stored.article_id())
    {article.rendered_blocks, article.rendered_notes}
  end

  defp activate(c, number \\ 0) do
    Oban.Testing.with_testing_mode(:manual, fn ->
      Revisions.set_entry_to_revision(Article, Stored.article_id(), number, c.user)
    end)
  end

  defp publish(c, number \\ 0) do
    args = %{
      "schema" => to_string(Article),
      "id" => Stored.article_id(),
      "revision" => number,
      "user_id" => c.user.id
    }

    Oban.Testing.with_testing_mode(:manual, fn -> EntryPublisher.perform(%Oban.Job{args: args}) end)
  end

  defp set!(query, values), do: {_, _} = Repo.update_all(query, set: values)
  defp set_article!(values), do: set!(from(a in Article, where: a.id == ^Stored.article_id()), values)

  for {format, documents?} <- [{"a term", false}, {"a document", true}] do
    describe "a revision stored as #{format}" do
      setup do
        put_test_env(:store_entry_documents, unquote(documents?))
      end

      for {name, restore} <- [{"activated", :activate}, {"published by its schedule", :publish}] do
        test "before a field, a list and a block field, #{name}, leaves them", c do
          Stored.revision!(c.article, 0, &Map.drop(&1, [:subtitle, :quotes, :items, :rendered_notes, :entry_notes]))

          note = block!(Stored.article_id() + 3000)
          set_article!(title: "Fjellet", subtitle: "Høyt oppe")
          set!(from(i in ArticleItem, where: i.article_id == ^Stored.article_id()), label: "Siden")
          set!(from(b in Block, where: b.id == ^note.id), module_version: 7, anchor: "siden")

          assert {:ok, restored} = unquote(restore)(c)
          assert %{title: "Kysten", subtitle: "Høyt oppe", quotes: [%{text: "Sitat"}]} = restored
          assert Enum.map(article().items, & &1.label) == ["Siden", "Siden"]
          assert [%{block: %{id: id, module_version: 7, anchor: "siden"}}] = article().entry_notes
          assert id == note.id
        end
      end

      test "is held to what the page's roles may restore, and leaves the rest, with groups", c do
        put_test_env(:authorization_mode, :groups)
        {:ok, _} = Brando.Authorization.Migration.run()

        page = Repo.get_by!(Page, uri: "stored-related") |> EntryCodec.preload()
        Repo.insert!(%Page.Blocks{entry_id: page.id, block_id: Stored.article_id() + 3000, sequence: 0})
        Stored.revision!(page, 0, &Map.drop(&1, [:css_classes, :vars, :entry_blocks]))
        set!(from(p in Page, where: p.id == ^page.id), title: "Changed", css_classes: "wide")
        set!(from(b in Block, where: b.id == ^(Stored.article_id() + 3000)), module_version: 7)

        restore = fn user ->
          Oban.Testing.with_testing_mode(:manual, fn -> Revisions.set_entry_to_revision(Page, page.id, 0, user) end)
        end

        assert restore.(Brando.Factory.insert(:random_user, role: :user)) == {:error, :forbidden}
        assert {:ok, %{title: "Related", css_classes: "wide", entry_blocks: [%{block: block}]}} = restore.(c.user)
        assert block.module_version == 7
      end

      test "with an empty field, list and block field empties them", c do
        Stored.revision!(
          c.article,
          0,
          &Map.merge(&1, %{subtitle: nil, quotes: [], items: [], author: nil, entry_notes: []})
        )

        assert {:ok, _} = activate(c)
        assert %{subtitle: nil, quotes: [], items: [], author: nil, entry_notes: []} = article()
      end

      # An author's links are a subform's rows, with a gallery and rows of their own
      test "puts back the rows of its rows, and everything else it holds", c do
        before = owned(Stored.article_id())
        html = render()
        Stored.revision!(c.article, 0)

        [link] = c.article.author.links
        set_article!(title: "Fjellet", featured: false, cover_id: nil, photos_id: nil)
        set!(from(l in ArticleAuthorLink, where: l.id == ^link.id), label: "Annex")
        Repo.insert!(%ArticleAuthorLink{author_id: link.author_id, label: "Boathouse"})
        Repo.delete_all(from(i in ArticleItem, where: i.id == ^hd(c.article.items).id))
        Repo.delete_all(from(l in Article.Blocks, where: l.entry_id == ^Stored.article_id()))
        set!(from(r in Brando.Content.Ref, where: r.block_id == ^(Stored.article_id() + 1000)), image_id: nil)
        set!(from(v in Brando.Content.Var, where: v.block_id == ^(Stored.article_id() + 1000)), value: "Changed")
        refute owned(Stored.article_id()) == before

        assert {:ok, _} = activate(c)
        assert owned(Stored.article_id()) == before
        assert render() == html
      end

      test "is what a revision made from it lacks too", c do
        Stored.revision!(c.article, 0, &Map.drop(&1, [:subtitle, :items, :entry_notes]))

        params = %{title: "Skissen", quotes: []}

        assert {:ok, %{revision: 1}} =
                 Revisions.create_from_base_revision(Article, 0, Stored.article_id(), params, c.user)

        assert {:ok, {_, draft}} = Revisions.get_document(Article, Stored.article_id(), 1)
        assert %{title: "Skissen", quotes: [], entry_blocks: [_, _]} = draft
        for key <- [:subtitle, :items, :entry_notes], do: refute(is_map_key(draft, key))

        # What is changed is in it from then on
        params = %{subtitle: "Nå"}

        assert {:ok, %{revision: 2}} =
                 Revisions.create_from_base_revision(Article, 1, Stored.article_id(), params, c.user)

        assert {:ok, {_, %{title: "Skissen", subtitle: "Nå"}}} = Revisions.get_document(Article, Stored.article_id(), 2)

        assert {:ok, %{title: "Skissen", subtitle: "Nå"}} = activate(c, 2)
        assert [_, _] = article().items
        assert [_] = article().entry_notes
      end

      # An environment put back from an archive, or a block moved since
      test "takes no block of another entry's, whatever its id says", c do
        Stored.revision!(c.article, 0)
        [first, second] = c.article.entry_blocks
        Repo.delete_all(from(l in Article.Blocks, where: l.entry_id == ^Stored.article_id()))
        Repo.insert!(%Article.Blocks{entry_id: Stored.translation_id(), block_id: first.block_id, sequence: 9})
        translation = owned(Stored.translation_id())

        assert activate(c) == {:error, {:revision, {:missing_block, first.block_id}}}
        assert owned(Stored.translation_id()) == translation

        Repo.delete_all(from(l in Article.Blocks, where: l.block_id == ^first.block_id))
        set!(from(b in Block, where: b.id == ^second.block_id), uid: "someone-elses", anchor: "theirs")
        assert activate(c) == {:error, {:revision, {:missing_block, second.block_id}}}
        assert Repo.get!(Block, second.block_id).anchor == "theirs"
        assert article().entry_blocks == []

        # Undo puts the block in again, as a new one
        {:ok, document} = c.article |> EntryDocument.encode(withhold: true) |> EntryDocument.decode()

        Oban.Testing.with_testing_mode(:manual, fn ->
          assert {:ok, _} = Revisions.set_entry_to_snapshot(Article, Stored.article_id(), document, c.user)
        end)

        assert [%{block_id: id}, %{block: %{uid: uid, anchor: "table"}}] = article().entry_blocks
        assert {id, uid} == {first.block_id, second.block.uid}
        assert Repo.get!(Block, second.block_id).anchor == "theirs"
      end
    end
  end

  describe "a revision that names what the release does not have" do
    setup do
      Stored.insert_revision!(Article, Stored.article_id(), 0, Stored.read("revision.etf"))
      :ok
    end

    test "opens, with a field and a list that are gone ignored" do
      assert {:ok, {_, {0, article}}} = Revisions.get_revision(Article, Stored.article_id(), 0)
      assert %{title: "Kysten", cover: %{path: "harbour.jpg"}, items: [_, _]} = article
      refute article.language in Ecto.Enum.values(Article, :language)
    end

    test "is refused for an option that is gone, which is named, and changes nothing", c do
      set_article!(title: "Fjellet")
      assert {:error, %Ecto.Changeset{} = changeset} = activate(c)
      assert [language: _] = changeset.errors
      assert Repo.get!(Article, Stored.article_id()).title == "Fjellet"

      Revisions.mark_revision_scheduled(Article, Stored.article_id(), 0, true)
      assert {:cancel, :invalid} = publish(c)
      assert [%{fields: ["language"], details: details} | _] = Activity.for_entry(Article, Stored.article_id())
      assert details["scheduled_revision"] == %{"reason" => "invalid"}
    end
  end
end
