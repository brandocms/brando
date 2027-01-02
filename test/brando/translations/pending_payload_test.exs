defmodule Brando.Translations.PendingPayloadTest do
  # What a pending version's payload may bring into the translation's save:
  # its status, dates and place in a listing are the translation's as it is
  # saved now, whatever they were when the version was computed; and a
  # payload that cannot be read is computed again, never shown or saved as
  # empty content.
  # Grouped: a proposal's apply takes the authorization lock until the test
  # ends.
  use Brando.ConnCase, async: true, group: :shared_locks

  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Block
  alias Brando.Content.Proposals
  alias Brando.Content.Proposals.Receipt
  alias Brando.Content.Proposals.Review
  alias Brando.Content.Proposals.SyncTranslation
  alias Brando.Content.Proposals.Translate
  alias Brando.Factory
  alias Brando.Pages
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures
  alias Brando.SyncCategoryTest
  alias Brando.SyncCategoryTest.Article, as: CategoryArticle
  alias Brando.SyncCategoryTest.Category
  alias Brando.SyncTest
  alias Brando.SyncTest.Article
  alias Brando.TranslationFixtures
  alias Brando.Translations
  alias Brando.Translations.PendingVersion
  alias Brando.Translations.Sync
  alias Brando.Translations.Work

  setup do
    put_test_env(Page, translatable: [mode: :synchronized, source_controlled_fields: [:css_classes]])
    user = Factory.insert(:random_user, role: :superuser)

    uri = "om-oss-#{System.unique_integer([:positive])}"
    params = Factory.params_for(:page, title: "Om oss", uri: uri, language: :no, status: :published, vars: [])
    {:ok, source} = Pages.create_page(params, user)

    {:ok, target} = Translations.create_target(Page, source.id, :en, user)
    # The source's change, which the translation's pending version holds
    {:ok, _} = Pages.update_page(source.id, %{css_classes: "wide"}, user)
    %{user: user, source: source, target: target}
  end

  # A save from the listing, while the recompute it queues has not run
  defp in_listing(c, params), do: {:ok, _} = manual(fn -> Pages.update_page(c.target.id, params, c.user) end)

  defp manual(fun), do: Oban.Testing.with_testing_mode(:manual, fun)
  defp at(seconds), do: DateTime.utc_now() |> DateTime.add(seconds) |> DateTime.truncate(:second)
  defp saved(c), do: Repo.get!(Page, c.target.id)

  defp publishing_jobs(c) do
    Repo.all(
      from j in Oban.Job,
        where: j.worker == "Brando.Worker.EntryPublisher" and fragment("(?->>'id')::int", j.args) == ^c.target.id,
        order_by: j.id,
        select: {j.state, fragment("?->>'status'", j.args)}
    )
  end

  defp save_work(c),
    do: manual(fn -> Translations.save_work(Page, c.target.id, %{texts: %{"title" => "About us"}}, c.user) end)

  defp apply_translate(c) do
    {:ok, %{units: units}} = Work.translation_units(Page, c.target.id)
    units = Enum.filter(units, &(&1.answerable and &1.key == "title"))
    digest = Work.token(%{type: to_string(Page), id: c.target.id, language: "en"}, units)
    op = %Translate{target: {Page, c.target.id}, source_digest: digest, texts: %{"title" => "About us"}}
    {:ok, %{problems: []} = proposal} = Proposals.propose([op], c.user)
    {:ok, _} = Proposals.approve(proposal.id, proposal.version, c.user)
    assert {:ok, %Receipt{}} = result = manual(fn -> Proposals.apply(proposal.id, proposal.version, c.user) end)
    result
  end

  # A Norwegian article with rows and a text block for each of `texts`, and its translation
  defp articles(c, texts) do
    ref = %{name: "body", uid: Brando.Utils.generate_uid(), data: %{type: "text", data: %{text: "Default"}}}
    params = Factory.params_for(:module, name: %{"en" => "Text"}, code: "{% ref refs.body %}", refs: [ref])
    {:ok, module} = Brando.Content.create_module(params, c.user)

    slug = "tittel-#{System.unique_integer([:positive])}"
    params = %{title: "Tittel", slug: slug, language: "no", status: "published"}
    rows = %{items: [%{label: "Punkt"}], quotes: [%{text: "Sitat"}]}
    {:ok, source} = SyncTest.create_article(Map.merge(params, rows), c.user)
    for {text, i} <- Enum.with_index(texts), do: TranslationFixtures.add_block(source, module, c.user, text, i)
    {:ok, target} = Translations.create_target(Article, source.id, :en, c.user)
    {source, target}
  end

  for {name, save} <- [{"saving answered work", :save_work}, {"a translate proposal", :apply_translate}] do
    describe "#{name}, with the translation saved in the listing since the version was computed," do
      test "keeps it published", c do
        in_listing(c, %{status: :published})
        assert {:ok, _} = unquote(save)(c)

        assert %{title: "About us", css_classes: "wide", status: :published} = saved(c)
      end

      test "keeps it scheduled, with its dates and jobs", c do
        {publish_at, unpublish_at} = {at(3600), at(7200)}
        in_listing(c, %{status: :pending, publish_at: publish_at, unpublish_at: unpublish_at})
        assert {:ok, _} = unquote(save)(c)

        assert %{title: "About us", css_classes: "wide", status: :pending} = page = saved(c)
        assert {page.publish_at, page.unpublish_at} == {publish_at, unpublish_at}
        assert publishing_jobs(c) == [{"scheduled", "published"}, {"scheduled", "disabled"}]
      end

      test "keeps it unpublished, with its dates cleared", c do
        in_listing(c, %{status: :pending, publish_at: at(3600), unpublish_at: at(7200)})
        %{group_id: group_id, id: member_id} = Translations.get_member(Page, c.target.id)
        {:ok, _} = Translations.resync_target(group_id, member_id)
        in_listing(c, %{status: :draft, publish_at: nil, unpublish_at: nil})
        assert {:ok, _} = unquote(save)(c)

        assert %{title: "About us", status: :draft, publish_at: nil, unpublish_at: nil} = saved(c)
        assert publishing_jobs(c) == []
      end

      test "keeps its place", c do
        {1, _} = Repo.update_all(from(p in Page, where: p.id == ^c.target.id), set: [sequence: 7])
        assert {:ok, _} = unquote(save)(c)

        assert %{title: "About us", sequence: 7} = saved(c)
      end
    end
  end

  describe "a pending version whose payload cannot be read" do
    # Bytes that are no term, a term that is no entry, and an entry of
    # another type
    @unreadable %{
      "cut short" => <<131, 104, 3>>,
      "not an entry" => :erlang.term_to_binary(%{title: "Om oss"}),
      "another type's entry" => :erlang.term_to_binary(%Brando.Pages.Fragment{})
    }

    defp corrupt(c, payload \\ <<131, 104, 3>>) do
      version = Translations.get_pending_version(Page, c.target.id)
      {1, _} = Repo.update_all(from(v in PendingVersion, where: v.id == ^version.id), set: [payload: payload])
      version
    end

    defp open_work(version),
      do: for(%{resolved_at: nil} = item <- version.work_items, do: {item.kind, item.path}) |> Enum.sort()

    for {name, payload} <- @unreadable do
      test "is computed again when it is opened (#{name})", c do
        old = corrupt(c, unquote(payload))
        assert %{pending: %PendingVersion{} = version} = Translations.editor_state(Page, c.target.id)

        assert version.id != old.id
        assert Repo.get!(PendingVersion, old.id).status == :superseded
        assert open_work(version) == open_work(old)
        assert %Page{title: "Om oss", css_classes: "wide"} = Translations.pending_content(version, saved(c))
      end
    end

    # It is whole, and names the users of the installation it comes from
    test "is computed again when an import could not remap it", c do
      %{payload: payload} = Translations.get_pending_version(Page, c.target.id)
      old = corrupt(c, Brando.EntryDocument.seal(payload))
      assert %{pending: %PendingVersion{id: id}} = Translations.editor_state(Page, c.target.id)

      assert id != old.id
      assert Repo.get!(PendingVersion, old.id).status == :superseded
    end

    test "is computed again for a translation in the trash", c do
      {:ok, trashed} = Pages.delete_page(c.target.id, c.user)
      old = corrupt(c)
      assert %{pending: %PendingVersion{} = version} = Translations.editor_state(Page, c.target.id)

      assert version.id != old.id
      assert %{css_classes: "wide", uri: uri} = Translations.pending_content(version, trashed)
      assert uri == trashed.uri
    end

    test "opens as no version when its source is gone too", c do
      old = corrupt(c)
      Repo.update_all(from(p in Page, where: p.id == ^c.source.id), set: [deleted_at: DateTime.utc_now(:second)])

      assert %{pending: nil} = Translations.editor_state(Page, c.target.id)
      assert Repo.get!(PendingVersion, old.id).status == :pending
    end

    test "is computed again before answered work is saved", c do
      corrupt(c)
      assert {:ok, _} = save_work(c)
      assert %{title: "About us", css_classes: "wide"} = saved(c)
    end

    test "is computed again for a proposal's review, and what it takes", c do
      {:ok, %{problems: []} = proposal} = Proposals.propose([%SyncTranslation{target: {Page, c.target.id}}], c.user)
      corrupt(c)

      assert [%{changes: [%{open: 1, takes: %{values: 1}}]}] = Review.entries(proposal)
      corrupt(c)
      assert {:ok, %{changed?: true, shared: %{"css_classes" => "wide"}}} = Translations.pending_takes(Page, c.target.id)
    end

    # A form that loaded the version before it became unreadable, and saves
    test "is computed again for the save of a form that holds it", c do
      version = corrupt(c)
      {:ok, target} = Translations.load_entry(Page, c.target.id)
      changeset = Page.changeset(target, %{title: "About us", css_classes: "wide"}, c.user)

      assert {:ok, changeset} = Translations.check_target_save(Page, target.id, changeset, version.id)
      {:ok, _} = Pages.update_page(changeset, c.user, editor_review: true)

      assert {:ok, %{open: open}} =
               Translations.target_saved(Page, target.id, %{version_id: version.id, typed: %{"title" => version.id}})

      assert %{title: "About us", css_classes: "wide"} = saved(c)
      assert open == length(open_work(version)) - 2
    end

    # The source was saved again since: what the form took from the version
    # it holds can't be told from a forged change, nor its work from newer
    test "refuses the save of a form that holds it once the source has moved on", c do
      version = corrupt(c)
      {:ok, _} = Pages.update_page(c.source.id, %{css_classes: "narrow"}, c.user)
      {:ok, target} = Translations.load_entry(Page, c.target.id)
      open = length(open_work(Translations.get_pending_version(Page, target.id)))

      structural = Page.changeset(target, %{css_classes: "wide"}, c.user)

      assert {:error, {:source_controlled, ["css_classes"]}} =
               Translations.check_target_save(Page, target.id, structural, version.id)

      text = Page.changeset(target, %{title: "About us"}, c.user)
      assert {:ok, %{changes: %{title: "About us"}}} = Translations.check_target_save(Page, target.id, text, version.id)

      review = %{version_id: version.id, acknowledged: ["title"]}
      assert {:ok, %{open: ^open}} = Translations.target_saved(Page, target.id, review)
    end

    # Until the source's sync has run, the version computed again has the
    # number of the source save the form's version came from, but not its text
    test "resolves nothing against a source changed since, whose sync is still queued", c do
      version = corrupt(c)
      {:ok, _} = manual(fn -> Pages.update_page(c.source.id, %{title: "Om selskapet"}, c.user) end)

      {:ok, target} = Translations.load_entry(Page, c.target.id)
      text = Page.changeset(target, %{title: "About us"}, c.user)
      assert {:ok, text} = Translations.check_target_save(Page, target.id, text, version.id)
      {:ok, _} = manual(fn -> Pages.update_page(text, c.user, editor_review: true) end)
      review = %{version_id: version.id, acknowledged: ["title"]}
      assert {:ok, _} = Translations.target_saved(Page, target.id, review)

      # The editor saw "Om oss" alone, before and after the sync
      new_text = Sync.digest("Om selskapet")
      assert [%{source_digest: ^new_text}] = open_title(c)
      %{group_id: group_id} = Translations.get_member(Page, c.target.id)
      {:ok, _} = Translations.sync_group(group_id)
      assert [%{source_digest: ^new_text}] = open_title(c)
      assert saved(c).title == "About us"
    end

    defp open_title(c) do
      for %{path: "title", resolved_at: nil} = item <- Translations.get_pending_version(Page, c.target.id).work_items,
          do: item
    end
  end

  # A version stored before its schema, or a damaged one that still decodes
  describe "a pending version whose payload lacks" do
    setup c do
      {source, target} = articles(c, ["<p>Første</p>", "<p>Andre</p>"])
      {:ok, _} = SyncTest.update_article(source.id, %{year: 2026}, c.user)
      %{article: target, version: Translations.get_pending_version(Article, target.id)}
    end

    defp store(version, fun) do
      payload = version |> Translations.decode_payload() |> fun.() |> :erlang.term_to_binary()
      {1, _} = Repo.update_all(from(v in PendingVersion, where: v.id == ^version.id), set: [payload: payload])
    end

    defp save_article(c) do
      answer = %{texts: %{"title" => "Title"}}
      assert {:ok, _} = manual(fn -> Translations.save_work(Article, c.article.id, answer, c.user) end)
      {:ok, article} = Translations.load_entry(Article, c.article.id)
      article
    end

    defp in_blocks(payload, fun),
      do: Map.update!(payload, :entry_blocks, fn joins -> Enum.map(joins, &%{&1 | block: fun.(&1.block)}) end)

    for {name, relation} <- [{"its blocks", :entry_blocks}, {"its subform rows", :items}, {"embedded rows", :quotes}] do
      test "#{name} is computed again, and keeps them", c do
        store(c.version, &Map.delete(&1, unquote(relation)))
        assert %{pending: %{id: id}} = Translations.editor_state(Article, c.article.id)
        assert id != c.version.id

        assert %{title: "Title", year: 2026, entry_blocks: [_, _]} = article = save_article(c)
        assert %{items: [%{label: "Punkt"}], quotes: [%{text: "Sitat"}]} = article
      end
    end

    test "a relation of its blocks is computed again, and keeps what they hold", c do
      store(c.version, &in_blocks(&1, fn block -> Map.delete(block, :refs) end))

      assert %{year: 2026, entry_blocks: [first, second]} = save_article(c)

      assert [["<p>Første</p>"], ["<p>Andre</p>"]] =
               for(%{block: b} <- [first, second], do: for(r <- b.refs, do: r.data.data.text))

      assert Repo.get!(PendingVersion, c.version.id).status == :superseded
    end

    test "its blocks is computed again for a form that holds it", c do
      store(c.version, &Map.delete(&1, :entry_blocks))
      {:ok, article} = Translations.load_entry(Article, c.article.id)
      emptied = article |> Article.changeset(%{year: 2026}, c.user) |> Ecto.Changeset.put_assoc(:entry_blocks, [])

      assert {:error, {:source_controlled, ["entry_blocks" <> _ | _]}} =
               Translations.check_target_save(Article, article.id, emptied, c.version.id)
    end

    # A relation that wasn't loaded says no more than a missing one
    defp unload(%schema{} = record, relation), do: Map.put(record, relation, Map.get(struct(schema), relation))

    for {name, relation} <- [{"its blocks", :entry_blocks}, {"its subform rows", :items}] do
      test "#{name}, which weren't loaded, is computed again, and keeps them", c do
        store(c.version, &unload(&1, unquote(relation)))
        assert %{pending: %{id: id}} = Translations.editor_state(Article, c.article.id)
        assert id != c.version.id
        assert %{entry_blocks: [_, _], items: [%{label: "Punkt"}]} = save_article(c)
      end
    end

    for relation <- [:refs, :vars, :table_rows, :children, :block_identifiers] do
      test "the #{relation} of its blocks, which weren't loaded, is computed again", c do
        store(c.version, &in_blocks(&1, fn block -> unload(block, unquote(relation)) end))
        assert %{pending: %{id: id}} = Translations.editor_state(Article, c.article.id)
        assert id != c.version.id
      end
    end

    test "a ref's gallery, which wasn't loaded, is computed again, unless the ref has none", c do
      in_refs = fn fun -> &in_blocks(&1, fn block -> %{block | refs: Enum.map(block.refs, fun)} end) end

      store(c.version, in_refs.(&unload(&1, :gallery)))
      assert %{pending: %{id: id}} = Translations.editor_state(Article, c.article.id)
      assert id == c.version.id

      store(c.version, in_refs.(&unload(%{&1 | gallery_id: 1}, :gallery)))
      assert %{pending: %{id: id}} = Translations.editor_state(Article, c.article.id)
      assert id != c.version.id
    end

    # Read as an empty list, they were what the source is taken to have now
    test "its blocks, which weren't loaded, lets no form empty them", c do
      store(c.version, &unload(&1, :entry_blocks))
      {:ok, article} = Translations.load_entry(Article, c.article.id)
      emptied = article |> Article.changeset(%{year: 2026}, c.user) |> Ecto.Changeset.put_assoc(:entry_blocks, [])

      assert {:error, {:source_controlled, ["entry_blocks" <> _ | _]}} =
               Translations.check_target_save(Article, article.id, emptied, c.version.id)
    end

    # Added to the schema since: the translation has its value
    test "a field is as it was stored, and leaves the field as it is saved", c do
      {:ok, _} = manual(fn -> SyncTest.update_article(c.article.id, %{featured: true}, c.user) end)
      store(c.version, &Map.drop(&1, [:featured, :subtitle]))

      version = Translations.get_pending_version(Article, c.article.id)
      assert version.id == c.version.id
      {:ok, article} = Translations.load_entry(Article, c.article.id)
      assert %{featured: true, subtitle: nil, year: 2026} = Translations.pending_content(version, article)

      assert %{title: "Title", featured: true, year: 2026, entry_blocks: [_, _]} = save_article(c)
    end
  end

  # What each language sets on its blocks is compared with nothing, so setting
  # it leaves the pending version as it is
  # It was without its pictures, and so computed again each time anybody asked for it
  test "a version with a gallery that no form casts is computed once", c do
    alias Brando.SyncGalleryTest.Article

    image = Factory.insert(:image, creator_id: c.user.id)

    gallery = %Brando.Galleries.Gallery{
      gallery_objects: [%Brando.Galleries.GalleryObject{image_id: image.id, sequence: 0}]
    }

    source = %Article{title: "Kilde", slug: "kilde", language: :no, status: :draft, creator_id: c.user.id}
    source = Repo.insert!(%{source | photos: gallery})
    {:ok, target} = Translations.create_target(Article, source.id, :en, c.user)
    version = fn -> Translations.editor_state(Article, target.id).pending.id end
    assert version.() == version.()
  end

  describe "a block's own settings, set on the translation since the version was computed," do
    @texts %{
      "body" => %{"type" => "text", "data" => %{"text" => "<p>Tekst</p>"}},
      "photo" => %{"type" => "picture", "data" => %{"title" => "Bildet"}},
      "film" => %{"type" => "video", "data" => %{"title" => "Filmen"}},
      "photos" => %{"type" => "gallery", "data" => %{}}
    }

    setup c do
      refs = for {name, %{"type" => type}} <- @texts, do: ProposalFixtures.ref(name, %{type: type, data: %{}})
      module = ProposalFixtures.module!(c.user, "Media", "{% ref refs.body %}", refs: refs)
      slug = "tittel-#{System.unique_integer([:positive])}"
      {:ok, source} = SyncTest.create_article(%{title: "Tittel", slug: slug, language: "no", status: "published"}, c.user)

      params = %{
        "uid" => Brando.Utils.generate_uid(),
        "type" => "module",
        "module_id" => module.id,
        "creator_id" => c.user.id,
        "source" => to_string(Article.Blocks),
        "anchor" => "kilde",
        "refs" => for({name, data} <- @texts, do: %{"uid" => Brando.Utils.generate_uid(), "name" => name, "data" => data})
      }

      block = %Block{} |> Block.recursive_block_changeset(params, c.user) |> Repo.insert!()
      Repo.insert!(struct(Article.Blocks, entry_id: source.id, block_id: block.id, sequence: 0))
      {:ok, target} = Translations.create_target(Article, source.id, :en, c.user)

      # The version holds the source's new year, and each text as it was then
      {:ok, _} = SyncTest.update_article(source.id, %{year: 2026}, c.user)
      version = Translations.get_pending_version(Article, target.id)

      {:ok, %{entry_blocks: [%{block: block}]}} = Translations.load_entry(Article, target.id)
      Repo.update!(Ecto.Changeset.change(block, anchor: "own", description: "Our intro"))

      own = %{
        "body" => %{type: :lede},
        "photo" => %{lazyload: true, picture_class: "wide"},
        "film" => %{autoplay: true},
        "photos" => %{type: :slider, lightbox: true}
      }

      for ref <- block.refs do
        data = struct!(ref.data.data, own[ref.name])
        Repo.update!(Ecto.Changeset.change(ref, data: %{ref.data | data: data}))
      end

      %{target: target, version: version, own: own}
    end

    for {name, save} <- [{"saving answered work", :save_article_work}, {"a translate proposal", :translate_article}],
        mode <- [:legacy, :groups] do
      @tag mode: mode
      test "are kept (#{name}, #{mode})", c do
        if c.mode == :groups do
          put_test_env(:authorization_mode, :groups)
          {:ok, _} = Brando.Authorization.Migration.run()
        end

        {:ok, %{digest: digest}} = Translations.pending_takes(Article, c.target.id)
        unquote(save)(c)

        assert Repo.get!(PendingVersion, c.version.id).status == :applied
        {:ok, %{title: "Title", year: 2026} = article} = Translations.load_entry(Article, c.target.id)
        assert [%{block: %{anchor: "own", description: "Our intro", refs: refs}}] = article.entry_blocks
        for ref <- refs, {key, value} <- c.own[ref.name], do: assert({key, Map.get(ref.data.data, key)} == {key, value})

        texts =
          for %{name: name, data: %{data: data}} <- refs,
              into: %{},
              do: {name, Map.get(data, :text) || Map.get(data, :title)}

        assert %{"body" => "<p>Tekst</p>", "photo" => "Bildet", "film" => "Filmen"} = texts

        # They are no part of what a save takes from the source
        assert {:ok, %{digest: ^digest}} = Translations.pending_takes(Article, c.target.id)
      end
    end

    defp save_article_work(c) do
      answer = %{texts: %{"title" => "Title"}}
      assert {:ok, _} = manual(fn -> Translations.save_work(Article, c.target.id, answer, c.user) end)
    end

    defp translate_article(c) do
      {:ok, %{units: units}} = Work.translation_units(Article, c.target.id)
      units = Enum.filter(units, &(&1.answerable and &1.key == "title"))
      digest = Work.token(%{type: to_string(Article), id: c.target.id, language: "en"}, units)
      op = %Translate{target: {Article, c.target.id}, source_digest: digest, texts: %{"title" => "Title"}}
      {:ok, %{problems: []} = proposal} = Proposals.propose([op], c.user)
      {:ok, _} = Proposals.approve(proposal.id, proposal.version, c.user)
      assert {:ok, _} = manual(fn -> Proposals.apply(proposal.id, proposal.version, c.user) end)
    end
  end

  # A node that runs a newer release beside this one, or this one after a rollback
  describe "a pending version a newer release stored" do
    setup c do
      {:ok, %{problems: []} = proposal} = Proposals.propose([%SyncTranslation{target: {Page, c.target.id}}], c.user)
      <<"brando:entry", 1, rest::binary>> = Brando.EntryDocument.encode(saved(c))
      version = corrupt(c, <<"brando:entry", 2, rest::binary>>)
      %{version: version, proposal: proposal}
    end

    test "is refused, saying why, and stays as it is", c do
      newer = {:error, {:newer_format, 2}}
      member = Translations.get_member(Page, c.target.id)
      message = Translations.unreadable_message()

      assert Translations.get_pending_version(Page, c.target.id) == newer
      assert %{pending: ^newer} = Translations.editor_state(Page, c.target.id)
      assert Translations.held_version(Page, member, c.version.id) == newer
      assert Translations.pending_takes(Page, c.target.id) == newer
      assert Work.translation_units(Page, c.target.id) == newer
      assert Translations.save_work(Page, c.target.id, %{texts: %{"title" => "About us"}}, c.user) == newer

      text = Page.changeset(saved(c), %{title: "About us"}, c.user)
      assert {:error, refused} = Translations.check_target_save(Page, c.target.id, text, c.version.id)
      assert [base: {^message, _}] = refused.errors

      assert [%{problems: [%{message: ^message}]}] = Review.entries(c.proposal)
      assert {:error, _} = Proposals.approve(c.proposal.id, c.proposal.version, c.user)

      assert {:ok, %{problems: [%{message: ^message}]}} =
               Proposals.propose([%SyncTranslation{target: {Page, c.target.id}}], c.user)

      assert [%{id: id, status: :pending}] =
               Repo.all(from v in PendingVersion, where: v.member_id == ^member.id and v.status == :pending)

      assert id == c.version.id
    end

    test "is refused when a form holds it and it was superseded since", c do
      {:ok, _} = Pages.update_page(c.source.id, %{css_classes: "narrow"}, c.user)
      assert %PendingVersion{id: id} = Translations.get_pending_version(Page, c.target.id)
      assert id != c.version.id

      text = Page.changeset(saved(c), %{title: "About us"}, c.user)
      assert {:error, %{errors: [base: _]}} = Translations.check_target_save(Page, c.target.id, text, c.version.id)
      # The one after it is this release's own
      assert {:ok, _} = Translations.check_target_save(Page, c.target.id, text, id)
    end
  end

  # What the source removed is an empty relation, not one that is missing
  test "a pending version without blocks takes the translation's away", c do
    {source, target} = articles(c, ["<p>Første</p>"])
    {:ok, source} = Translations.load_entry(Article, source.id)
    emptied = source |> Ecto.Changeset.change() |> Ecto.Changeset.put_assoc(:entry_blocks, [])
    {:ok, _} = SyncTest.update_article(emptied, c.user)

    version = Translations.get_pending_version(Article, target.id)
    assert {:ok, _} = Translations.save_work(Article, target.id, %{texts: %{"title" => "Title"}}, c.user)
    assert {:ok, %{title: "Title", entry_blocks: []}} = Translations.load_entry(Article, target.id)
    # It was read as it is, and applied
    assert Repo.get!(PendingVersion, version.id).status == :applied
  end

  # Each language has its own, which the source does not control: a change
  # to one makes no pending version stale either
  describe "a translation's own references, changed since the version was computed," do
    test "are kept: a relation", c do
      [first, second] = for title <- ["First", "Second"], do: Repo.insert!(%Category{title: title, language: :no})

      source =
        Repo.insert!(%CategoryArticle{
          title: "Tittel",
          language: :no,
          status: :published,
          creator_id: c.user.id,
          category_id: first.id
        })

      {:ok, target} = Translations.create_target(CategoryArticle, source.id, :en, c.user)
      version = Translations.get_pending_version(CategoryArticle, target.id)
      {:ok, _} = manual(fn -> SyncCategoryTest.update_article(target.id, %{category_id: second.id}, c.user) end)

      {:ok, entry} = Translations.load_entry(CategoryArticle, target.id)
      assert %{category: %{title: "Second"}} = Translations.pending_content(version, entry)

      answer = %{texts: %{"title" => "Title"}}
      assert {:ok, _} = manual(fn -> Translations.save_work(CategoryArticle, target.id, answer, c.user) end)
      assert %{title: "Title", category_id: category_id} = Repo.get!(CategoryArticle, target.id)
      assert category_id == second.id
    end

    for {name, save} <- [{"saving answered work", :save_work}, {"a translate proposal", :apply_translate}] do
      test "are kept: an asset of each language's own (#{name})", c do
        config = [
          mode: :synchronized,
          source_controlled_fields: [:css_classes],
          language_controlled_fields: [:meta_image]
        ]

        put_test_env(Page, translatable: config)
        %{group_id: group_id, id: member_id} = Translations.get_member(Page, c.target.id)
        {:ok, _} = Translations.resync_target(group_id, member_id)
        image = Factory.insert(:image)
        in_listing(c, %{meta_image_id: image.id})
        assert {:ok, _} = unquote(save)(c)

        assert %{title: "About us", css_classes: "wide", meta_image_id: image_id} = saved(c)
        assert image_id == image.id
      end
    end

    test "are kept: its related entries", c do
      {_source, target} = articles(c, [])
      {:ok, identifier} = Brando.Content.get_identifier(Page, c.source)

      related = [%{identifier_id: identifier.id, sequence: 0}]
      {:ok, entry} = Translations.load_entry(Article, target.id)
      relate = Article.changeset(entry, %{related_entries: related}, c.user)
      {:ok, _} = manual(fn -> SyncTest.update_article(relate, c.user) end)
      answer = %{texts: %{"title" => "Title"}}
      assert {:ok, _} = manual(fn -> Translations.save_work(Article, target.id, answer, c.user) end)

      {:ok, article} = Translations.load_entry(Article, target.id)
      assert %{title: "Title", related_entries: [%{identifier_id: related_id}]} = article
      assert related_id == identifier.id
    end
  end
end
