defmodule Brando.Translations.TextLinksTest do
  # Links to entries in rich text (`data-identifier-id`) of a synchronized
  # translation point at the version of the linked entry in its language.
  use Brando.ConnCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Identifier
  alias Brando.Factory
  alias Brando.Repo
  alias Brando.SyncTest
  alias Brando.SyncTest.Article
  alias Brando.TranslationFixtures
  alias Brando.Translations
  alias Brando.Translations.PendingVersion
  alias Brando.Translations.WorkItem

  setup do
    user = Factory.insert(:random_user)

    {:ok, module} =
      Brando.Content.create_module(
        Factory.params_for(:module,
          name: %{"en" => "Text"},
          namespace: %{"en" => "Content"},
          help_text: %{},
          code: "{% ref refs.body %}",
          refs: [%{name: "body", uid: Brando.Utils.generate_uid(), data: %{type: "text", data: %{text: "Default"}}}]
        ),
        user
      )

    other = article("Annen", "no", user)
    third = article("Tredje", "no", user)

    %{
      user: user,
      module: module,
      other: other,
      other_id: identifier!(other, "/no/annen"),
      third: third,
      third_id: identifier!(third, "/no/tredje")
    }
  end

  defp article(title, language, user) do
    {:ok, entry} =
      SyncTest.create_article(
        %{title: title, slug: "#{title}-#{System.unique_integer([:positive])}", language: language, status: "published"},
        user
      )

    entry
  end

  # Test articles have no address of their own: the identifier is given one
  defp identifier!(entry, url) do
    {:ok, %{id: id}} = Brando.Content.create_identifier(Article, entry)
    Repo.update_all(from(i in Identifier, where: i.id == ^id), set: [url: url])
    id
  end

  # An English version of `entry` with an address, linked as its alternate
  defp english_version(entry, url, c) do
    english = article("#{entry.title} EN", "en", c.user)
    id = identifier!(english, url)
    :ok = Article.Alternate.add(entry.id, english.id)
    id
  end

  defp link(id, href, text \\ "more"), do: ~s(<a href="#{href}" data-identifier-id="#{id}">#{text}</a>)

  defp source_with(text, c) do
    {:ok, source} =
      SyncTest.create_article(
        %{title: "Kilde", slug: "kilde-#{System.unique_integer([:positive])}", language: "no", status: "published"},
        c.user
      )

    block = TranslationFixtures.add_block(source, c.module, c.user, text, 0)
    %{source: source, block: block, path: "entry_blocks/#{block.uid}/refs/body/text"}
  end

  # A translation whose text was translated past the editor
  defp translated(c, source, text) do
    {:ok, target} = Translations.create_target(Article, source.id, :en, c.user, mark_translate: false)
    [join] = load(target.id).entry_blocks
    set_text(join.block, text)
    target
  end

  defp load(id) do
    {:ok, entry} = Translations.load_entry(Article, id, with_deleted: true)
    entry
  end

  defp set_text(block, text) do
    [ref] = Repo.preload(block, :refs).refs
    ref |> Ecto.Changeset.change(data: %{ref.data | data: %{ref.data.data | text: text}}) |> Repo.update!()
  end

  defp text(entry), do: hd(hd(entry.entry_blocks).block.refs).data.data.text

  defp pending(entry), do: Translations.get_pending_version(Article, entry.id)

  defp items(version) do
    version.work_items |> Enum.filter(&is_nil(&1.resolved_at)) |> Enum.map(&{&1.kind, &1.path}) |> Enum.sort()
  end

  defp sync(source), do: Translations.source_saved(load(source.id))

  describe "a link in a translated text" do
    test "is repointed in the pending version when the linked entry has a version in its language", c do
      en_id = english_version(c.other, "/en/other", c)
      %{source: source, path: path} = source_with("<p>Les #{link(c.other_id, "/no/annen", "mer")}</p>", c)

      target =
        translated(
          c,
          source,
          ~s(<p>Read <!-- a --><a href="/no/annen" data-identifier-id="#{c.other_id}" class='x'>more</a></p>)
        )

      sync(source)

      version = pending(target)
      # The link alone changed: no translation or review was asked for
      assert items(version) == [{:relinked, "#{path}/identifiers/#{en_id}"}]

      assert text(Translations.decode_payload(version)) ==
               ~s(<p>Read <!-- a --><a href="/en/other" data-identifier-id="#{en_id}" class='x'>more</a></p>)

      # The translation itself is not written
      assert text(load(target.id)) =~ ~s(data-identifier-id="#{c.other_id}")
    end

    test "reaches the translation when the pending version is saved, which resolves its item", c do
      en_id = english_version(c.other, "/en/other", c)
      %{source: source} = source_with("<p>Les #{link(c.other_id, "/no/annen", "mer")}</p>", c)
      target = translated(c, source, "<p>Read #{link(c.other_id, "/no/annen")}</p>")
      sync(source)
      version = pending(target)
      repointed = text(Translations.decode_payload(version))

      # The form saves the version's text, and reports the save
      set_text(hd(load(target.id).entry_blocks).block, repointed)

      assert {:ok, %{open: 0}} =
               Translations.target_saved(Article, target.id, %{version_id: version.id, acknowledged: []})

      assert text(load(target.id)) == "<p>Read #{link(en_id, "/en/other")}</p>"

      assert [%WorkItem{kind: :relinked, resolved_at: %DateTime{}}] =
               Repo.preload(version, :work_items, force: true).work_items

      assert Repo.get!(PendingVersion, version.id).status == :applied
      assert pending(target) == nil
    end

    test "that a save stored before its editor saw it stays on the list while the text has it", c do
      en_id = english_version(c.other, "/en/other", c)
      %{source: source, path: path} = source_with("<p>Les #{link(c.other_id, "/no/annen", "mer")}</p>", c)
      target = translated(c, source, "<p>Read #{link(c.other_id, "/no/annen")}</p>")
      sync(source)
      set_text(hd(load(target.id).entry_blocks).block, text(Translations.decode_payload(pending(target))))

      # Nothing else has changed, and the page of who saved had no version yet
      sync(source)
      assert items(pending(target)) == [{:relinked, "#{path}/identifiers/#{en_id}"}]

      set_text(hd(load(target.id).entry_blocks).block, "<p>Read more</p>")
      sync(source)
      assert pending(target) == nil
    end

    test "reaches the translation through save_work, with the item among what it resolved", c do
      en_id = english_version(c.other, "/en/other", c)
      %{source: source, path: path} = source_with("<p>Les #{link(c.other_id, "/no/annen", "mer")}</p>", c)
      target = translated(c, source, "<p>Read #{link(c.other_id, "/no/annen")}</p>")
      sync(source)

      assert {:ok, result} = Translations.save_work(Article, target.id, %{texts: %{}, acknowledged: []}, c.user)

      assert text(load(target.id)) == "<p>Read #{link(en_id, "/en/other")}</p>"
      assert Enum.map(result.resolved, &{&1.kind, &1.path}) == [{:relinked, "#{path}/identifiers/#{en_id}"}]
      assert result.open == 0
    end

    test "awaits a version of the linked entry, and is repointed once it exists", c do
      %{source: source, path: path} = source_with("<p>Les #{link(c.other_id, "/no/annen", "mer")}</p>", c)
      translated_text = "<p>Read #{link(c.other_id, "/no/annen")}</p>"
      target = translated(c, source, translated_text)

      sync(source)

      version = pending(target)
      assert items(version) == [{:awaiting_translation, "#{path}/identifier/#{c.other_id}"}]
      assert text(Translations.decode_payload(version)) == translated_text

      # Linking the English version queues the group's sync
      en_id = english_version(c.other, "/en/other", c)

      version = pending(target)
      assert items(version) == [{:relinked, "#{path}/identifiers/#{en_id}"}]
      assert text(Translations.decode_payload(version)) == "<p>Read #{link(en_id, "/en/other")}</p>"
    end

    test "only the translation has is repointed too", c do
      en_id = english_version(c.other, "/en/other", c)
      %{source: source, path: path} = source_with("<p>Ingen lenke</p>", c)
      target = translated(c, source, "<p>Read #{link(c.other_id, "/no/annen")}</p>")

      sync(source)

      version = pending(target)
      assert items(version) == [{:relinked, "#{path}/identifiers/#{en_id}"}]
      assert text(Translations.decode_payload(version)) == "<p>Read #{link(en_id, "/en/other")}</p>"
    end

    test "only the translation has is repointed once the version is created", c do
      %{source: source, path: path} = source_with("<p>Ingen lenke</p>", c)
      target = translated(c, source, "<p>Read #{link(c.other_id, "/no/annen")}</p>")
      sync(source)
      assert items(pending(target)) == [{:awaiting_translation, "#{path}/identifier/#{c.other_id}"}]

      en_id = english_version(c.other, "/en/other", c)

      version = pending(target)
      assert items(version) == [{:relinked, "#{path}/identifiers/#{en_id}"}]
      assert text(Translations.decode_payload(version)) == "<p>Read #{link(en_id, "/en/other")}</p>"
    end

    test "with two links, one repointed and one waiting", c do
      en_id = english_version(c.other, "/en/other", c)
      %{source: source, path: path} = source_with("<p>Ingen lenke</p>", c)
      target = translated(c, source, "<p>#{link(c.other_id, "/no/annen")} #{link(c.third_id, "/no/tredje")}</p>")

      sync(source)

      version = pending(target)

      assert items(version) == [
               {:awaiting_translation, "#{path}/identifier/#{c.third_id}"},
               {:relinked, "#{path}/identifiers/#{en_id}"}
             ]

      assert text(Translations.decode_payload(version)) ==
               "<p>#{link(en_id, "/en/other")} #{link(c.third_id, "/no/tredje")}</p>"
    end

    test "is left as it is when the version has no address, or the link is to this language", c do
      en = article("Annen EN", "en", c.user)
      {:ok, _} = Brando.Content.create_identifier(Article, en)
      :ok = Article.Alternate.add(c.other.id, en.id)
      own_id = identifier!(article("Own", "en", c.user), "/en/own")
      %{source: source} = source_with("<p>Ingen lenke</p>", c)
      translated_text = "<p>#{link(c.other_id, "/no/annen")} #{link(own_id, "/en/own")} #{link(999_999, "/gone")}</p>"
      target = translated(c, source, translated_text)

      sync(source)

      assert pending(target) == nil
      assert text(load(target.id)) == translated_text
    end
  end

  test "a link to an entry whose schema has no versions in other languages waits for none" do
    %{id: id} =
      Repo.insert!(%Identifier{
        entry_id: 1,
        schema: Brando.Users.User,
        title: "Kari",
        status: :published,
        language: :no,
        url: "/no/kari"
      })

    assert Translations.text_link_map([id], "en") == %{}
  end

  test "save_work writes a translated text with the link to this language's version at once", c do
    en_id = english_version(c.other, "/en/other", c)
    %{source: source, path: path} = source_with("<p>Les #{link(c.other_id, "/no/annen", "mer")}</p>", c)
    {:ok, target} = Translations.create_target(Article, source.id, :en, c.user)

    assert {:ok, result} =
             Translations.save_work(
               Article,
               target.id,
               %{texts: %{path => "<p>Read #{link(c.other_id, "/no/annen")}</p>"}, acknowledged: []},
               c.user
             )

    assert text(load(target.id)) == "<p>Read #{link(en_id, "/en/other")}</p>"
    assert Enum.map(result.resolved, &{&1.kind, &1.path}) == [{:translate, path}]
    assert items(pending(target)) == [{:translate, "title"}]
  end

  test "a text still to translate keeps the source's links, and a correction of the source still reaches it", c do
    english_version(c.other, "/en/other", c)
    %{source: source, block: block, path: path} = source_with("<p>Les #{link(c.other_id, "/no/annen", "mer")}</p>", c)
    {:ok, target} = Translations.create_target(Article, source.id, :en, c.user)

    version = pending(target)
    assert items(version) == [{:translate, path}, {:translate, "title"}]
    assert text(Translations.decode_payload(version)) == "<p>Les #{link(c.other_id, "/no/annen", "mer")}</p>"

    # Saved as it is, still to translate
    assert {:ok, _} = Translations.target_saved(Article, target.id, %{version_id: version.id, acknowledged: []})

    corrected = "<p>Les #{link(c.other_id, "/no/annen", "mer her")}</p>"
    set_text(block, corrected)
    Translations.source_saved(load(source.id), minor: true)

    version = pending(target)
    assert {:translate, path} in items(version)
    refute Enum.any?(version.work_items, &(&1.kind == :relinked))
    assert text(Translations.decode_payload(version)) == corrected

    # Saved again as it is, it is still the copy the next correction replaces
    {:ok, _} = Translations.save_work(Article, target.id, %{texts: %{}, acknowledged: []}, c.user)
    assert text(load(target.id)) == corrected

    set_text(block, "<p>Les #{link(c.other_id, "/no/annen", "mer der")}</p>")
    Translations.source_saved(load(source.id), minor: true)

    version = pending(target)
    assert {:translate, path} in items(version)
    assert text(Translations.decode_payload(version)) == "<p>Les #{link(c.other_id, "/no/annen", "mer der")}</p>"
  end

  describe "queue_syncs/0" do
    test "queues one sync per group with a synchronized translation", c do
      %{source: first} = source_with("<p>Første</p>", c)
      %{source: second} = source_with("<p>Andre</p>", c)
      %{source: third} = source_with("<p>Tredje</p>", c)
      for source <- [first, second, third], do: {:ok, _} = Translations.create_target(Article, source.id, :en, c.user)
      {:ok, _} = Translations.make_independent(Article, translation_id(third), c.user)

      groups = for source <- [first, second], do: Translations.get_member(Article, source.id).group_id

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert Translations.queue_syncs() == [{nil, 2}]

        assert all_enqueued(worker: Brando.Worker.TranslationSync) |> Enum.map(& &1.args["group_id"]) |> Enum.sort() ==
                 Enum.sort(groups)
      end)
    end

    test "gives existing translations their repointed links, and writes no entry, however often it runs", c do
      %{source: source, path: path} = source_with("<p>Ingen lenke</p>", c)
      target = translated(c, source, "<p>Read #{link(c.other_id, "/no/annen")}</p>")
      # Linked before this version of Brando: no sync was asked for
      english = article("Annen EN", "en", c.user)
      en_id = identifier!(english, "/en/other")
      Repo.insert!(%Article.Alternate{entry_id: c.other.id, linked_entry_id: english.id})
      Repo.insert!(%Article.Alternate{entry_id: english.id, linked_entry_id: c.other.id})
      before = load(target.id)

      Translations.queue_syncs()
      Translations.queue_syncs()

      assert items(pending(target)) == [{:relinked, "#{path}/identifiers/#{en_id}"}]
      assert load(target.id) == before
    end
  end

  defp translation_id(source) do
    %{group_id: group_id} = Translations.get_member(Article, source.id)
    group_id |> Translations.list_members() |> Enum.find(&(&1.role == :target)) |> Map.fetch!(:entry_id)
  end
end
