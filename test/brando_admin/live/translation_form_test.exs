defmodule BrandoAdmin.TranslationFormTest do
  # The editor side of synchronized translations: a translation opens with its
  # pending version in the form, lists its work, and the save resolves only
  # what the editor reviewed.
  # Grouped, one at a time: a test runs the groups migration, which takes the
  # authorization lock (`Brando.Authorization.Groups.lock!/0`), held until the
  # test ends.
  use Brando.LiveCase, async: true, group: :shared_locks

  alias Brando.Content.Block
  alias Brando.Galleries.GalleryObject
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures, as: Fixtures
  alias Brando.Repo
  alias Brando.SyncTest
  alias Brando.SyncTest.Article
  alias Brando.Test.FormRows
  alias Brando.TranslationFixtures
  alias Brando.Translations
  alias Brando.Translations.PendingVersion
  alias BrandoAdmin.Components.Form.BlockField.Authors

  setup :synchronized_article

  # Also the setup of the synchronous module below
  def synchronized_article(%{current_user: user}) do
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

    {:ok, source} =
      SyncTest.create_article(
        %{title: "Tittel", slug: "tittel", language: "no", status: "published", year: 2020},
        user
      )

    TranslationFixtures.add_block(source, module, user, "Første avsnitt", 0)
    # A translation that has been translated: its text is written below,
    # past the editor, so none of it is marked to translate.
    {:ok, target} = Translations.create_target(Article, source.id, :en, user, mark_translate: false)
    translate(target, ["First paragraph"])

    %{module: module, source: source, target: target}
  end

  # With `mode: :groups`, whoever may edit articles and no more
  setup :editor

  defp editor(%{mode: :groups, current_user: superuser}) do
    alias Brando.Authorization.{Catalog, Scope}

    put_test_env(:authorization_mode, :groups)
    {:ok, _} = Brando.Authorization.Migration.run()
    rights = for {action, on} <- [access: :backend, read: Article, update: Article], do: Catalog.get(action, on).key
    {editor, _group} = group_member!(Scope.standalone(superuser), rights)
    %{conn: log_in_user(build_conn(), editor)}
  end

  defp editor(_c), do: :ok

  def load(id) do
    {:ok, entry} = SyncTest.get_article(%{matches: %{id: id}, preload: Brando.Blueprint.preloads_for(Article)})
    entry
  end

  def texts(entry), do: Enum.map(entry.entry_blocks, &hd(&1.block.refs).data.data.text)

  defp set_text(block, text) do
    [ref] = Repo.preload(block, :refs).refs
    ref |> Ecto.Changeset.change(data: %{ref.data | data: %{ref.data.data | text: text}}) |> Repo.update!()
  end

  def translate(target, texts) do
    target.id
    |> load()
    |> Map.fetch!(:entry_blocks)
    |> Enum.zip(texts)
    |> Enum.each(fn {join, text} -> set_text(join.block, text) end)
  end

  defp add_block(c, article, params, sequence) do
    params =
      Map.merge(
        %{
          "uid" => Brando.Utils.generate_uid(),
          "type" => "module",
          "module_id" => c.module.id,
          "creator_id" => c.current_user.id,
          "source" => to_string(Article.Blocks)
        },
        params
      )

    block =
      %Block{} |> Block.recursive_block_changeset(params, c.current_user) |> Repo.insert!()

    struct(Article.Blocks, %{entry_id: article.id, block_id: block.id, sequence: sequence}) |> Repo.insert!()
  end

  defp picture_refs(id) do
    for join <- load(id).entry_blocks, ref <- join.block.refs, ref.name == "photo", do: ref
  end

  defp set_alt(id, image_id, alt) do
    [ref] = picture_refs(id)

    ref
    |> Ecto.Changeset.change(image_id: image_id, data: %{ref.data | data: %{ref.data.data | alt: alt}})
    |> Repo.update!()
  end

  # The source adds a block and changes the year.
  def change_source(c) do
    TranslationFixtures.add_block(c.source, c.module, c.current_user, "Nytt avsnitt", 1)
    {:ok, _} = SyncTest.update_article(c.source.id, %{year: 2024}, c.current_user)
    Translations.get_pending_version(Article, c.target.id)
  end

  def open(conn, id) do
    {view, _html} = live_form(conn, "/admin/articles/update/#{id}", "article_form")
    view
  end

  # Submits the main form as the browser would, then waits for the save,
  # which collects the block fields first.
  def save(view) do
    # The first submit collects the block fields; the Submit hook then submits
    # again (`b:submit`), which saves and returns to the listing.
    view |> form("#article_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{})
    view |> form("#article_form_form") |> render_submit()
    assert_redirect(view)
  end

  test "a translation opens with its pending version in the form and lists the work", %{conn: conn} = c do
    version = change_source(c)
    view = open(conn, c.target.id)
    html = await_selector(view, "#translation-panel input[name='translation_review[version_id]']")

    assert html =~ "Translation of the"
    assert has_element?(view, "#translation-panel a[href='/admin/articles/update/#{c.source.id}']", "Open the source")
    assert has_element?(view, "input[name='translation_review[version_id]'][value='#{version.id}']")
    assert has_element?(view, ".translation-group", "Needs translation")
    assert has_element?(view, ".translation-group", "Updated from the source")
    assert has_element?(view, ".translation-item-label", "Year")

    # The pending year is in the form, not yet saved.
    assert has_element?(view, "input[name='article[year]'][value='2024']")
    assert load(c.target.id).year == 2020
  end

  test "a new translation lists every text it copied as needing translation", %{conn: conn, current_user: user} = c do
    {:ok, source} =
      SyncTest.create_article(
        %{title: "Ny kilde", slug: "ny-kilde", language: "no", status: "published", year: 2020},
        user
      )

    TranslationFixtures.add_block(source, c.module, user, "Avsnitt", 0)
    {:ok, target} = Translations.create_target(Article, source.id, :en, user)
    version = Translations.get_pending_version(Article, target.id)

    view = open(conn, target.id)
    await_selector(view, "input[name='translation_review[version_id]'][value='#{version.id}']")

    refute has_element?(view, ".translation-done")
    assert has_element?(view, ".translation-summary", "2 items need attention")
    assert has_element?(view, ".translation-group", "Needs translation")
    assert has_element?(view, ".translation-item-label", "Title")
    # The version changes nothing yet: the form opens as it was saved, not
    # with the version loaded as unsaved changes.
    refute has_element?(view, ".translation-summary", "The changes from the source are in the form")
    assert Brando.Test.EditSessionFlushes.drafts(user) == []

    # Marked reviewed, the title is done; the block's text stays open.
    view
    |> element("#article_form_form")
    |> render_change(%{"translation_review" => %{"acknowledged" => ["title"]}})

    save(view)

    assert [{:translate, "entry_blocks/" <> _}] =
             for(
               item <- Translations.get_pending_version(Article, target.id).work_items,
               is_nil(item.resolved_at),
               do: {item.kind, item.path}
             )
  end

  test "saving the translation writes the pending version and resolves what was done", %{conn: conn} = c do
    version = change_source(c)
    view = open(conn, c.target.id)
    await_selector(view, "input[name='translation_review[version_id]']")
    [translate_item] = Enum.filter(version.work_items, &(&1.kind == :translate))

    view
    |> element("#article_form_form")
    |> render_change(%{"translation_review" => %{"acknowledged" => [translate_item.path]}})

    save(view)

    saved = load(c.target.id)
    assert saved.year == 2024
    assert texts(saved) == ["First paragraph", "Nytt avsnitt"]
    # The new block keeps the identity the source gave it.
    source_ids = Enum.map(load(c.source.id).entry_blocks, & &1.block.sync_uid)
    assert Enum.map(saved.entry_blocks, & &1.block.sync_uid) == source_ids

    assert Translations.get_pending_version(Article, c.target.id) == nil
    # The version the editor reviewed is the one applied: no recompute queued by
    # the save replaced it first.
    assert Repo.get!(PendingVersion, version.id).status == :applied
    # Still a published translation; its status was not touched.
    assert saved.status == :draft or saved.status == :published
  end

  # Set past the form while the resync it queues has not run
  for mode <- [:legacy, :groups] do
    @tag mode: mode
    test "a block's anchor and a text's style set since the version was computed stay, #{mode}", %{conn: conn} = c do
      version = change_source(c)
      [%{block: %{refs: [ref]} = block}] = load(c.target.id).entry_blocks
      Repo.update!(Ecto.Changeset.change(block, anchor: "intro", description: "Our intro"))
      Repo.update!(Ecto.Changeset.change(ref, data: %{ref.data | data: %{ref.data.data | type: :lede}}))

      view = open(conn, c.target.id)
      await_selector(view, "input[name='translation_review[version_id]'][value='#{version.id}']")
      save(view)

      saved = load(c.target.id)
      assert {saved.year, texts(saved)} == {2024, ["First paragraph", "Nytt avsnitt"]}

      assert [%{block: %{anchor: "intro", description: "Our intro", refs: [%{data: %{data: %{type: :lede}}}]}}, _] =
               saved.entry_blocks
    end
  end

  # A card links to an article translated after the translation was made:
  # the pending version points the card at the English article.
  test "saving a relinked card renders the link the version holds", %{conn: conn, current_user: user} do
    card =
      Brando.ProposalFixtures.module!(
        user,
        "Card",
        ~s({% if project and project.identifier %}<a class="card">{{ project.identifier.title }}</a>{% endif %}),
        vars: [%{key: "project", type: "link", label: "Project", link_type: "identifier"}]
      )

    article = fn title ->
      {:ok, article} =
        SyncTest.create_article(
          %{title: title, slug: "a-#{System.unique_integer([:positive])}", language: "no", status: "published"},
          user
        )

      article
    end

    source = article.("Om oss")
    other = article.("Prosjekt")
    {:ok, identifier} = Brando.Content.create_identifier(Article, other)
    block = add_block(%{module: card, current_user: user}, source, %{}, 0).block_id

    Repo.insert!(%Brando.Content.Var{
      key: "project",
      type: :link,
      link_type: :identifier,
      label: %{"en" => "Project"},
      identifier_id: identifier.id,
      block_id: block,
      sequence: 0
    })

    {:ok, target} = Translations.create_target(Article, source.id, :en, user)
    {:ok, other_en} = Translations.create_target(Article, other.id, :en, user)
    {:ok, _} = SyncTest.update_article(other_en.id, %{title: "Project"}, user)
    version = Translations.get_pending_version(Article, target.id)
    assert Enum.any?(version.work_items, &(&1.kind == :relinked))

    view = open(conn, target.id)
    await_selector(view, "input[name='translation_review[version_id]'][value='#{version.id}']")
    save(view)

    rendered = Repo.get!(Article, target.id).rendered_blocks
    assert rendered =~ ~s(<a class="card">Project</a>)
    refute rendered =~ "Prosjekt"
  end

  test "work that was not done stays open after a save", %{conn: conn} = c do
    change_source(c)
    view = open(conn, c.target.id)
    await_selector(view, "input[name='translation_review[version_id]']")
    save(view)

    assert %{work_items: items} = Translations.get_pending_version(Article, c.target.id)
    assert [{:translate, _}] = for(item <- items, is_nil(item.resolved_at), do: {item.kind, item.path})
  end

  test "a reconnect loads the version again and keeps what was marked reviewed", %{conn: conn} = c do
    version = change_source(c)
    [item] = Enum.filter(version.work_items, &(&1.kind == :translate))
    view = open(conn, c.target.id)
    await_selector(view, "input[name='translation_review[version_id]']")

    html =
      view
      |> element("#article_form_form")
      |> render_change(%{"translation_review" => %{"acknowledged" => [item.path]}})

    params = form_params(html, "#article_form_form")
    assert params["translation_review"]["acknowledged"] == [item.path]
    kill_live(view)

    # LiveView's recovery replays the form's last params into the new process.
    view = open(conn, c.target.id)
    await_selector(view, "input[name='translation_review[version_id]'][value='#{version.id}']")
    view |> element("#article_form_form") |> render_change(params)

    assert has_element?(view, "input[name='translation_review[acknowledged][]'][value='#{item.path}'][checked]")
    assert has_element?(view, "input[name='article[year]'][value='2024']")
  end

  for mode <- [:legacy, :groups] do
    @tag mode: mode
    test "a source change during editing is reported and loaded after the save, #{mode}", %{conn: conn} = c do
      change_source(c)
      view = open(conn, c.target.id)
      await_selector(view, "input[name='translation_review[version_id]']")

      # Meanwhile the source changes the year again.
      {:ok, _} = SyncTest.update_article(c.source.id, %{year: 2030}, c.current_user)

      save_and_stay(view)

      await_selector(view, ".translation-notice")
      assert load(c.target.id).year == 2024
      # The newer version is back in the form, unsaved.
      await_selector(view, "input[name='article[year]'][value='2030']")
    end
  end

  test "a structural change without text work is shown too", %{conn: conn} = c do
    # The source removes its only block: nothing to translate, but the
    # translation changes.
    [join] = load(c.source.id).entry_blocks
    Repo.delete!(join)
    Translations.source_saved(load(c.source.id))
    assert %{work_items: []} = Translations.get_pending_version(Article, c.target.id)

    view = open(conn, c.target.id)
    await_selector(view, ".translation-structure")
    refute has_element?(view, ".translation-done")
  end

  describe "ownership" do
    test "a translation's blocks cannot be removed, even by a forged click", %{conn: conn} = c do
      view = open(conn, c.target.id)
      await_selector(view, ".blocks-wrapper.is-source-locked")
      assert has_element?(view, ".blocks-source-note", "follow the source")
      [join] = load(c.target.id).entry_blocks

      # The button is hidden by CSS; the server refuses the op anyway.
      view
      |> element("[data-block-uid='#{join.block.uid}'] button[phx-click='delete_block']")
      |> render_click()

      assert has_element?(view, "[data-block-uid='#{join.block.uid}']")
    end

    test "a forged save of a source-controlled value is refused", %{conn: conn} = c do
      view = open(conn, c.target.id)
      await_selector(view, ".translation-panel.is-target")

      view |> form("#article_form_form", %{"article" => %{"year" => "1999"}}) |> render_submit()
      assert_push_event(view, "b:submit", %{})
      view |> form("#article_form_form", %{"article" => %{"year" => "1999"}}) |> render_submit()
      render(view)

      assert load(c.target.id).year == 2020
    end

    test "text is still editable and saves", %{conn: conn} = c do
      view = open(conn, c.target.id)
      await_selector(view, ".translation-panel.is-target")

      view |> form("#article_form_form", %{"article" => %{"title" => "Title"}}) |> render_submit()
      assert_push_event(view, "b:submit", %{})
      view |> form("#article_form_form", %{"article" => %{"title" => "Title"}}) |> render_submit()
      assert_redirect(view)

      assert load(c.target.id).title == "Title"
    end
  end

  # A form without block fields saves in one submit, without collecting
  # blocks first (`has_blocks?: false`).
  describe "a form without block fields" do
    defp save_without_blocks(view, params) do
      view |> form("#article_form_form", params) |> render_submit()
      assert_push_event(view, "b:submit", %{})
      view |> form("#article_form_form", params) |> render_submit()
      assert_redirect(view)
    end

    test "a translation saves", %{conn: conn} = c do
      {view, _html} = live_form(conn, "/admin/articles/update/#{c.target.id}/no-blocks", "article_form")
      await_selector(view, ".translation-panel.is-target")

      save_without_blocks(view, %{"article" => %{"title" => "Title"}})

      assert load(c.target.id).title == "Title"
    end

    # The form has no input for the year or the blocks, so the pending
    # version's stay pending: the save keeps the saved ones.
    test "a translation with a pending version saves what the form holds", %{conn: conn} = c do
      version = change_source(c)
      {view, _html} = live_form(conn, "/admin/articles/update/#{c.target.id}/no-blocks", "article_form")
      await_selector(view, "input[name='translation_review[version_id]'][value='#{version.id}']")

      save_without_blocks(view, %{"article" => %{"title" => "Title"}})

      saved = load(c.target.id)
      assert saved.title == "Title"
      assert saved.year == 2020
      assert texts(saved) == ["First paragraph"]

      assert %{work_items: items} = Translations.get_pending_version(Article, c.target.id)
      assert Enum.any?(items, &(&1.kind == :translate))
    end

    # The source rewrites its block and hides it. The form can't show the
    # block, so marking its text reviewed doesn't resolve the review: the
    # save left the block as it was.
    test "work in a block the save left stays open", %{conn: conn} = c do
      [join] = load(c.source.id).entry_blocks
      set_text(join.block, "Første avsnitt, endret")
      join.block |> Ecto.Changeset.change(active: false) |> Repo.update!()
      Translations.source_saved(load(c.source.id))
      version = Translations.get_pending_version(Article, c.target.id)
      [item] = Enum.filter(version.work_items, &(&1.kind == :review))

      {view, _html} = live_form(conn, "/admin/articles/update/#{c.target.id}/no-blocks", "article_form")
      await_selector(view, "input[name='translation_review[version_id]'][value='#{version.id}']")

      view
      |> element("#article_form_form")
      |> render_change(%{"translation_review" => %{"acknowledged" => [item.path]}})

      save_without_blocks(view, %{"article" => %{"title" => "Title"}})

      assert [%{active: true}] = Enum.map(load(c.target.id).entry_blocks, & &1.block)
      assert %{work_items: items} = Translations.get_pending_version(Article, c.target.id)
      assert Enum.any?(items, &(&1.path == item.path and is_nil(&1.resolved_at)))
    end

    # The source swaps the picture's image and rewrites its alt text. The form
    # can't show the picture, so the image stays pending, and marking the alt
    # text reviewed doesn't resolve its review: the save left the picture as
    # it was.
    test "text work in a ref whose media the save left stays open", %{conn: conn, current_user: user} = c do
      [image, other] =
        for _ <- 1..2,
            do: Factory.insert(:image, creator: user, focal: %Brando.Images.Focal{x: 50, y: 50}, status: :processed)

      ref = %{
        "uid" => Brando.Utils.generate_uid(),
        "name" => "photo",
        "image_id" => image.id,
        "data" => %{"type" => "picture", "data" => %{"alt" => "Hund"}}
      }

      {:ok, source} =
        SyncTest.create_article(%{title: "Bilde", slug: "bilde", language: "no", status: "published"}, user)

      add_block(c, source, %{"refs" => [ref]}, 0)
      {:ok, target} = Translations.create_target(Article, source.id, :en, user)
      set_alt(target.id, image.id, "Dog")

      set_alt(source.id, other.id, "Katt")
      Translations.source_saved(load(source.id))
      version = Translations.get_pending_version(Article, target.id)
      [item] = Enum.filter(version.work_items, &String.ends_with?(&1.path, "/refs/photo/alt"))

      {view, _html} = live_form(conn, "/admin/articles/update/#{target.id}/no-blocks", "article_form")
      await_selector(view, "input[name='translation_review[version_id]'][value='#{version.id}']")

      view
      |> element("#article_form_form")
      |> render_change(%{"translation_review" => %{"acknowledged" => [item.path]}})

      save_without_blocks(view, %{"article" => %{"title" => "Title"}})

      assert [%{image_id: image_id}] = picture_refs(target.id)
      assert image_id == image.id
      assert %{work_items: items} = Translations.get_pending_version(Article, target.id)
      assert Enum.any?(items, &(&1.path == item.path and is_nil(&1.resolved_at)))
    end

    test "a translation takes the source's new cover", %{conn: conn, current_user: user} = c do
      cover = Factory.insert(:image, creator: user, focal: %Brando.Images.Focal{x: 50, y: 50}, status: :processed)
      {:ok, _} = SyncTest.update_article(c.source.id, %{cover_id: cover.id}, user)
      version = Translations.get_pending_version(Article, c.target.id)
      {view, _html} = live_form(conn, "/admin/articles/update/#{c.target.id}/elsewhere", "article_form")
      await_selector(view, "input[name='translation_review[version_id]'][value='#{version.id}']")

      save_without_blocks(view, %{"article" => %{"title" => "Title"}})

      saved = load(c.target.id)
      assert saved.title == "Title"
      assert saved.cover_id == cover.id
    end
  end

  describe "synchronization controls" do
    defp choose_minor_save(view) do
      button = view |> element("button", "Save minor text corrections") |> render() |> Floki.parse_fragment!()
      [click] = Floki.attribute(button, "button", "phx-click")

      assert [["dispatch", %{"event" => "brando:save-entry", "detail" => %{"mode" => "minor"} = options}]] =
               Jason.decode!(click)

      options
    end

    defp save_source(view, options) do
      push_save(view, "article_form", options)
      assert_push_event(view, "b:submit", %{token: token})
      push_save(view, "article_form", %{"token" => token})
      settle(view)
    end

    test "cancelling a minor save leaves translation review on for the next save", %{conn: conn} = c do
      [join] = load(c.source.id).entry_blocks
      set_text(join.block, "Første avsnitt, omskrevet")
      view = open(conn, c.source.id)
      await_selector(view, ".translation-panel.is-source")

      # A pending text edit cancels this request before the browser sends the form.
      choose_minor_save(view)
      save_source(view, %{"stay" => true})
      assert %{work_items: [%{kind: :review}]} = Translations.get_pending_version(Article, c.target.id)
    end

    test "a refused recovery copy's minor save leaves translation review on for a reviewed save", c do
      view = open(c.conn, c.source.id)
      params = view |> render() |> form_params("#article_form_form") |> put_in(~w(article title), "Ny tittel")
      main = Plug.Conn.Query.encode(params)

      view
      |> with_target(cid_of(view, "#article_form-el"))
      |> render_hook("draft_capture", %{"main" => main, "blocks" => %{}, "generation" => 1, "request_id" => 1})

      assert_push_event(view, "b:draft-saved", %{id: "article_form"})
      kill_live(view)

      view = open(c.conn, c.source.id)
      view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
      view |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
      refute has_element?(view, "[data-testid=draft-panel]")
      {:ok, _} = Brando.Content.update_module(c.module, %{multi: true, help_text: %{"en" => "Help"}}, c.current_user)
      save_source(view, choose_minor_save(view))
      assert has_element?(view, "[data-testid=draft-panel] [role=alert]")
      assert load(c.source.id).title == "Tittel"

      view |> element("[data-testid=draft-panel] button[phx-click=draft_discard]") |> render_click()
      view |> element("button[phx-click*='review_entry']") |> render_click()
      accept = "#article_form-impact [phx-value-mode=push_submit]"
      await_selector(view, accept)
      view |> element(accept) |> render_click()
      assert_push_event(view, "b:submit", %{token: token, collect: true})
      save_source(view, %{"token" => token})
      assert load(c.source.id).title == "Ny tittel"
      assert %{work_items: [%{kind: :review}]} = Translations.get_pending_version(Article, c.target.id)
    end

    test "a minor save of the source asks for no review of changed text", %{conn: conn} = c do
      [join] = load(c.source.id).entry_blocks
      set_text(join.block, "Første avsnitt, rettet")
      view = open(conn, c.source.id)
      await_selector(view, ".translation-panel.is-source")
      save_source(view, choose_minor_save(view))

      assert Translations.get_pending_version(Article, c.target.id) == nil

      # The next ordinary save only raises review for what changes after it.
      set_text(join.block, "Første avsnitt, omskrevet")
      Translations.source_saved(load(c.source.id))
      assert %{work_items: [%{kind: :review}]} = Translations.get_pending_version(Article, c.target.id)
    end

    test "make independent keeps the unsaved changes in the form", %{conn: conn} = c do
      change_source(c)
      view = open(conn, c.target.id)
      await_selector(view, "input[name='article[year]'][value='2024']")

      view |> element("button", "Make independent") |> render_click()

      assert %{synchronized: false} = Translations.get_member(Article, c.target.id)
      assert has_element?(view, ".translation-panel.is-independent")
      refute has_element?(view, ".blocks-wrapper.is-source-locked")
      assert has_element?(view, "input[name='article[year]'][value='2024']")

      save(view)
      saved = load(c.target.id)
      assert saved.year == 2024
      assert saved.status == c.target.status
    end

    # What the source had changed is the translation's from there on, for whoever has it open
    for {name, button} <- [{"independent", "Make independent"}, {"the source", "Make source"}] do
      @tag button: button
      test "made #{name}, a translation keeps the source's unsaved blocks through a write from elsewhere", c do
        change_source(c)
        view = open(c.conn, c.target.id)
        await_selector(view, "input[name='article[year]'][value='2024']")
        view |> element("button", c.button) |> render_click()

        c.target.id |> load() |> Brando.EditSession.sync_saved()
        settle(view)
        save(view)
        assert texts(load(c.target.id)) == ["First paragraph", "Nytt avsnitt"]
      end
    end

    test "make source hands the role to the translation", %{conn: conn} = c do
      view = open(conn, c.target.id)
      await_selector(view, ".translation-panel.is-target")

      view |> element("button", "Make source") |> render_click()

      assert %{role: :source} = Translations.get_member(Article, c.target.id)
      assert %{role: :target, synchronized: true} = Translations.get_member(Article, c.source.id)
      assert has_element?(view, ".translation-panel.is-source")
    end

    test "a translation is created on demand as a linked draft", %{conn: conn, current_user: user} do
      {:ok, entry} =
        SyncTest.create_article(%{title: "Alene", slug: "alene", language: "no", status: "published"}, user)

      view = open(conn, entry.id)
      await_selector(view, ".translation-panel.is-unlinked")
      view |> element(".translation-create button[phx-value-language='en']") |> render_click()

      {path, _flash} = assert_redirect(view)
      [_, id] = Regex.run(~r{/admin/articles/update/(\d+)}, path)
      created = load(String.to_integer(id))

      assert created.language == :en
      assert created.status == :draft
      assert %{role: :target} = Translations.get_member(Article, created.id)
      assert %{role: :source} = Translations.get_member(Article, entry.id)
    end
  end

  describe "listing" do
    test "shows each language version and its open work, linking to it", %{conn: conn} = c do
      change_source(c)
      {:ok, view, _html} = live(conn, "/admin/articles")
      html = await_selector(view, ".listing-translations")

      assert has_element?(view, "a.listing-translation.is-source[href='/admin/articles/update/#{c.source.id}']", "Source")

      assert has_element?(
               view,
               "a.listing-translation.is-work[href='/admin/articles/update/#{c.target.id}']",
               "1 to translate"
             )

      assert html =~ "EN"

      # The chips list the language versions; the alternates button would repeat them.
      refute has_element?(view, ".listing-alternates")
    end

    test "a row's menu creates a translation in the group, not a copy beside it", %{conn: conn, current_user: user} = c do
      {:ok, alone} = SyncTest.create_article(%{title: "Alone", slug: "alone", language: "en", status: "draft"}, user)
      {:ok, view, _html} = live(conn, "/admin/articles")
      await_selector(view, ".listing-translations")

      refute has_element?(view, "[phx-click='duplicate_entry_to_language']")
      refute has_element?(view, "[phx-click='translate_entry_to_language']")
      # The translated entry has every language already.
      refute has_element?(view, "[id$='_create_translation_#{c.target.id}_lang_no']")

      view |> element("[id$='_create_translation_#{alone.id}_lang_no']") |> render_click()

      assert %{role: :source, group_id: group_id} = Translations.get_member(Article, alone.id)

      assert [%{language: "no", role: :target, entry_id: target_id}] =
               group_id |> Translations.list_members() |> Enum.filter(&(&1.language == "no"))

      # It opens the new translation, as the form's button does.
      assert_redirect(view, "/admin/articles/update/#{target_id}")
    end

    test "is refreshed when the source is synchronized", %{conn: conn} = c do
      {:ok, view, _html} = live(conn, "/admin/articles")
      await_selector(view, "a.listing-translation.is-current")

      change_source(c)
      await_selector(view, "a.listing-translation.is-work")
    end

    test "decorates every page", %{conn: conn, current_user: user} = c do
      for n <- 1..26 do
        SyncTest.create_article(%{title: "Filler #{n}", slug: "filler-#{n}", language: "en", status: "draft"}, user)
      end

      {:ok, last} = SyncTest.create_article(%{title: "Last", slug: "last", language: "no", status: "draft"}, user)
      {:ok, last_en} = Translations.create_target(Article, last.id, :en, user)

      # The listing shows the content language, English: the first and the
      # last English article are translations, one on each page.
      for page <- ["1", "2"] do
        {:ok, view, _html} = live(conn, "/admin/articles?page=#{page}")
        html = await_selector(view, ".listing-translations")
        assert html =~ "/admin/articles/update/#{c.target.id}" or html =~ "/admin/articles/update/#{last_en.id}"
      end
    end
  end

  test "the source shows its translations", %{conn: conn} = c do
    view = open(conn, c.source.id)
    await_selector(view, ".translation-panel.is-source")
    assert has_element?(view, ".translation-members a[href='/admin/articles/update/#{c.target.id}']")
    refute has_element?(view, "input[name='translation_review[version_id]']")
  end

  # The source drops blocks and adds others: the pending version holds the
  # field as the source has it, and the translation's form saves it as it
  # opened it. The pending version leaves the dropped rows out, so the
  # changeset it is loaded from marks them `:replace` (#3756).
  describe "the source dropped a block and added another" do
    def drop_block(join) do
      Repo.delete!(join)
      Repo.delete!(join.block)
    end

    # The source's next save makes the pending version.
    def source_saved(c) do
      {:ok, _} = SyncTest.update_article(c.source.id, %{year: 2024}, c.current_user)
      Translations.get_pending_version(Article, c.target.id)
    end

    def open_version(conn, id, version) do
      view = open(conn, id)
      await_selector(view, "input[name='translation_review[version_id]'][value='#{version.id}']")
      view
    end

    def assert_follows_source(c, version) do
      assert Repo.get!(PendingVersion, version.id).status == :applied
      saved = load(c.target.id)
      assert block_ids(saved) == block_ids(load(c.source.id))
      saved
    end

    # Each block's identity, with its children's, in order.
    defp block_ids(entry), do: Enum.map(entry.entry_blocks, &block_id(&1.block))

    defp block_id(block) do
      children = block.children |> Enum.sort_by(&{&1.sequence, &1.id}) |> Enum.map(&block_id/1)
      rows = block.table_rows |> Enum.sort_by(&{&1.sequence, &1.id}) |> Enum.map(& &1.sync_uid)
      {block.sync_uid, children, rows}
    end

    test "a translation saves it", %{conn: conn} = c do
      [join] = load(c.source.id).entry_blocks
      drop_block(join)
      TranslationFixtures.add_block(c.source, c.module, c.current_user, "Nytt avsnitt", 0)
      version = source_saved(c)

      conn |> open_version(c.target.id, version) |> save()

      saved = assert_follows_source(c, version)
      assert {saved.year, texts(saved)} == {2024, ["Nytt avsnitt"]}
    end

    test "a drop alone leaves the block out", %{conn: conn} = c do
      c = pair(c, &TranslationFixtures.add_block(&1, c.module, c.current_user, "Andre avsnitt", 1))
      translate(c.target, ["First paragraph", "Second paragraph"])

      [first, _second] = load(c.source.id).entry_blocks
      drop_block(first)
      version = source_saved(c)

      conn |> open_version(c.target.id, version) |> save()

      saved = assert_follows_source(c, version)
      assert texts(saved) == ["Second paragraph"]
    end

    test "several dropped and several added", %{conn: conn} = c do
      c =
        pair(c, fn source ->
          TranslationFixtures.add_block(source, c.module, c.current_user, "Andre", 1)
          TranslationFixtures.add_block(source, c.module, c.current_user, "Tredje", 2)
        end)

      [first, _second, third] = load(c.source.id).entry_blocks
      drop_block(first)
      drop_block(third)
      TranslationFixtures.add_block(c.source, c.module, c.current_user, "Fjerde", 0)
      TranslationFixtures.add_block(c.source, c.module, c.current_user, "Femte", 3)
      version = source_saved(c)

      conn |> open_version(c.target.id, version) |> save()

      saved = assert_follows_source(c, version)
      assert texts(saved) == ["Fjerde", "Andre", "Femte"]
    end

    test "a container's child dropped while a sibling is added", %{conn: conn} = c do
      c = pair(c, &add_container(c, &1, ["Første barn", "Andre barn"]))
      [_, %{block: container}] = load(c.source.id).entry_blocks

      [first_child, _] = Repo.preload(container, :children).children |> Enum.sort_by(& &1.sequence)
      Repo.delete!(first_child)
      add_child(c, container, "Tredje barn", 2)
      version = source_saved(c)

      conn |> open_version(c.target.id, version) |> save()

      saved = assert_follows_source(c, version)
      [_, %{block: shown}] = saved.entry_blocks
      assert length(shown.children) == 2
    end

    test "a table row dropped while another is added", %{conn: conn} = c do
      c = pair(c, &add_table_block(c, &1, ["r1", "r2"]))
      [_, %{block: block}] = load(c.source.id).entry_blocks

      [r1, _] = Repo.preload(block, :table_rows).table_rows |> Enum.sort_by(& &1.sequence)
      Repo.delete!(r1)
      insert_row(block, "r3", 2)
      version = source_saved(c)

      conn |> open_version(c.target.id, version) |> save()

      saved = assert_follows_source(c, version)
      [_, %{block: table}] = saved.entry_blocks
      assert Enum.map(Enum.sort_by(table.table_rows, & &1.sequence), & &1.sync_uid) == ["r2", "r3"]
    end

    test "a second editor in the entry saves it", %{conn: conn} = c do
      [join] = load(c.source.id).entry_blocks
      drop_block(join)
      TranslationFixtures.add_block(c.source, c.module, c.current_user, "Nytt avsnitt", 0)
      version = source_saved(c)

      _first = open_version(conn, c.target.id, version)
      other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
      other_conn = log_in_user(Phoenix.ConnTest.build_conn(), other)
      other_conn |> open_version(c.target.id, version) |> save()

      saved = assert_follows_source(c, version)
      assert texts(saved) == ["Nytt avsnitt"]
    end

    test "a reconnect saves it", %{conn: conn} = c do
      [join] = load(c.source.id).entry_blocks
      drop_block(join)
      TranslationFixtures.add_block(c.source, c.module, c.current_user, "Nytt avsnitt", 0)
      version = source_saved(c)

      view = open_version(conn, c.target.id, version)
      params = view |> render() |> form_params("#article_form_form")
      kill_live(view)

      # LiveView's recovery replays the form's last params into the new process.
      view = open_version(conn, c.target.id, version)
      view |> element("#article_form_form") |> render_change(params)
      save(view)

      saved = assert_follows_source(c, version)
      assert texts(saved) == ["Nytt avsnitt"]
    end

    test "a source change while the form is open saves after the form takes it", %{conn: conn} = c do
      first = change_year(c, 2024)
      view = open_version(conn, c.target.id, first)

      [join] = load(c.source.id).entry_blocks
      drop_block(join)
      TranslationFixtures.add_block(c.source, c.module, c.current_user, "Nytt avsnitt", 0)
      change_year(c, 2030)

      # The save writes the version the form opened with, then takes the new one.
      save_and_stay(view)
      await_selector(view, "input[name='article[year]'][value='2030']")
      second = Translations.get_pending_version(Article, c.target.id)

      save_and_stay(view)

      Brando.EditSessionEditors.await(fn -> Repo.get!(PendingVersion, second.id).status == :applied end)
      saved = load(c.target.id)
      assert block_ids(saved) == block_ids(load(c.source.id))
      assert {saved.year, texts(saved)} == {2030, ["Nytt avsnitt"]}
    end

    # The source moves a container's child into another container.
    defp move_child(c) do
      c =
        pair(c, fn source ->
          add_container(c, source, ["Første barn", "Andre barn"])
          add_container(c, source, ["Tredje barn"], 2)
        end)

      [_, %{block: from}, %{block: to}] = load(c.source.id).entry_blocks
      [moved, _] = Repo.preload(from, :children).children |> Enum.sort_by(& &1.sequence)
      moved |> Ecto.Changeset.change(parent_id: to.id, sequence: 1) |> Repo.update!()
      {c, source_saved(c)}
    end

    defp assert_moved(c, version) do
      saved = assert_follows_source(c, version)
      [_, %{block: from}, %{block: to}] = saved.entry_blocks
      assert {length(from.children), length(to.children)} == {1, 2}
    end

    test "a child the source moved to another container", %{conn: conn} = c do
      {c, version} = move_child(c)

      conn |> open_version(c.target.id, version) |> save()

      assert_moved(c, version)
    end

    test "a child the source moved to another container, with a second editor in the entry", %{conn: conn} = c do
      {c, version} = move_child(c)

      # the translation's copy of the moved child, still in the first container
      [_, %{block: from}, %{block: to}] = load(c.target.id).entry_blocks
      [moved | _] = Enum.sort_by(from.children, & &1.sequence)

      first = open_version(conn, c.target.id, version)
      other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
      other_conn = log_in_user(Phoenix.ConnTest.build_conn(), other)
      second = open_version(other_conn, c.target.id, version)

      # each shows the moved child once, in the container the source has it in
      for view <- [first, second] do
        assert view |> element("#child-#{moved.uid}") |> render() =~ ~s(data-parent_uid="#{to.uid}")
      end

      save(second)

      assert_moved(c, version)
    end

    # Review: the roots take their forms one update at a time, so a child
    # moving into a root drawn before the one it leaves showed in both in
    # between (a duplicate DOM id) unless its parent let go of it first.
    defp children(block), do: Repo.preload(block, :children, force: true).children |> Enum.sort_by(& &1.sequence)

    defp move_to!(child, parent, sequence),
      do: child |> Ecto.Changeset.change(parent_id: parent.id, sequence: sequence) |> Repo.update!()

    defp assert_shown_under(view, child, parent),
      do: assert(view |> element("#child-#{child.uid}") |> render() =~ ~s(data-parent_uid="#{parent.uid}"))

    test "a child the source moved to an earlier container", %{conn: conn} = c do
      c =
        pair(c, fn source ->
          add_container(c, source, ["Første barn"])
          add_container(c, source, ["Andre barn", "Tredje barn"], 2)
        end)

      [_, %{block: to}, %{block: from}] = load(c.source.id).entry_blocks
      [moved, _] = children(from)
      move_to!(moved, to, 1)
      version = source_saved(c)

      [_, %{block: shown_to}, %{block: shown_from}] = load(c.target.id).entry_blocks
      [shown_moved, _] = Enum.sort_by(shown_from.children, & &1.sequence)

      view = open_version(conn, c.target.id, version)
      assert_shown_under(view, shown_moved, shown_to)
      save(view)

      saved = assert_follows_source(c, version)
      [_, %{block: to}, %{block: from}] = saved.entry_blocks
      assert {length(to.children), length(from.children)} == {2, 1}
    end

    test "a child the source moved out of a nested container into an earlier one", %{conn: conn} = c do
      c =
        pair(c, fn source ->
          add_container(c, source, ["Første barn"])
          outer = add_container(c, source, [], 2)
          inner = add_child(c, outer, "Indre", 0)
          inner |> Ecto.Changeset.change(type: :container, module_id: nil) |> Repo.update!()
          add_child(c, inner, "Indre barn", 0)
          add_child(c, inner, "Andre indre barn", 1)
        end)

      [_, %{block: to}, %{block: outer}] = load(c.source.id).entry_blocks
      [inner] = children(outer)
      [moved, _] = children(inner)
      move_to!(moved, to, 1)
      version = source_saved(c)

      [_, %{block: shown_to}, %{block: shown_outer}] = load(c.target.id).entry_blocks
      [shown_inner] = shown_outer.children
      shown_moved = Enum.find(shown_inner.children, &(&1.sync_uid == moved.sync_uid))

      view = open_version(conn, c.target.id, version)
      assert_shown_under(view, shown_moved, shown_to)
      save(view)

      assert_follows_source(c, version)
    end

    test "two children the source swapped between containers", %{conn: conn} = c do
      c =
        pair(c, fn source ->
          add_container(c, source, ["Første barn"])
          add_container(c, source, ["Andre barn"], 2)
        end)

      [_, %{block: a}, %{block: b}] = load(c.source.id).entry_blocks
      [first] = children(a)
      [second] = children(b)
      move_to!(first, b, 1)
      move_to!(second, a, 1)
      version = source_saved(c)

      [_, %{block: shown_a}, %{block: shown_b}] = load(c.target.id).entry_blocks
      [shown_first] = shown_a.children
      [shown_second] = shown_b.children

      view = open_version(conn, c.target.id, version)
      assert_shown_under(view, shown_first, shown_b)
      assert_shown_under(view, shown_second, shown_a)
      save(view)

      assert_follows_source(c, version)
    end

    # They are new rows, which the source's are still translated in
    test "a working copy brings back blocks, with the ones and the rows in them, as the source's", %{conn: conn} = c do
      c =
        pair(c, fn source ->
          add_container(c, source, ["Første barn"])
          add_table_block(c, source, ["r1", "r2"])
        end)

      %{entry_blocks: [_ | gone]} = translation = load(c.target.id)
      {:ok, %{revision: number}} = Brando.Revisions.create_revision(translation, c.current_user, false)
      Enum.each(gone, &drop_block/1)
      address = "/admin/articles/update/#{c.target.id}?revision=#{number}&copy=#{Ecto.UUID.generate()}"
      {view, _html} = live_form(conn, address, "article_form")
      save(view)

      assert %{entry_blocks: [_ | back]} = saved = load(c.target.id)
      assert block_ids(saved) == block_ids(translation)
      assert Enum.map(back, & &1.block.uid) -- Enum.map(gone, & &1.block.uid) == Enum.map(back, & &1.block.uid)
    end

    test "a container whose only child the source moved out shows as empty to a second editor", %{conn: conn} = c do
      c =
        pair(c, fn source ->
          add_container(c, source, ["Første barn"])
          add_container(c, source, ["Andre barn"], 2)
        end)

      [_, %{block: from}, %{block: to}] = load(c.source.id).entry_blocks
      [moved] = Repo.preload(from, :children).children
      moved |> Ecto.Changeset.change(parent_id: to.id, sequence: 1) |> Repo.update!()
      version = source_saved(c)

      [_, %{block: emptied}, _] = load(c.target.id).entry_blocks

      _first = open_version(conn, c.target.id, version)
      other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
      second = log_in_user(Phoenix.ConnTest.build_conn(), other) |> open_version(c.target.id, version)

      # its only child is in the other container: it holds none, so it shows the empty hint
      assert has_element?(second, "[data-block-uid='#{emptied.uid}'] .blocks-empty-instructions")
      refute has_element?(second, "[data-block-uid='#{emptied.uid}'] .block-children")
    end

    # A block on an older version of its module: it keeps a variable the
    # module no longer defines (`Brando.Content.StaleBlocks`), written past
    # the changeset as a module save leaves it. The pending version holds it;
    # the restore cannot carry it (`Brando.Drafts.Modules`), so it stays in
    # the form as the translation has it.
    defp make_stale(block) do
      Repo.insert!(%Brando.Content.Var{
        block_id: block.id,
        type: :string,
        key: "old",
        label: %{"en" => "Old"},
        value: "left over",
        sequence: 0
      })

      block
    end

    defp add_stale_block(c, source, text, sequence),
      do: source |> TranslationFixtures.add_block(c.module, c.current_user, text, sequence) |> make_stale()

    defp add_stale_child_container(c, source) do
      container = add_container(c, source, ["Første barn", "Gammelt barn"])
      [_, stale] = Repo.preload(container, :children).children |> Enum.sort_by(& &1.sequence)
      make_stale(stale)
      container
    end

    defp child_texts(entry) do
      for %{block: %{type: :container} = container} <- entry.entry_blocks,
          child <- Enum.sort_by(container.children, &{&1.sequence, &1.id}),
          do: hd(child.refs).data.data.text
    end

    # A module's save gives its blocks' variables the type they have in it, so this is one
    # that was written past that. It counts as reset (`VarGuard.redefined?/2`).
    test "a variable the source has of another type is saved with the source's", %{conn: conn} = c do
      vars = [%{type: "text", key: "tone", label: %{"en" => "Tone"}, sequence: 0, value: "Default"}]
      {:ok, _} = Brando.Content.update_module(c.module.id, %{help_text: "Text", vars: vars}, c.current_user)
      # The save gave both blocks the variable
      [%{id: id} = theirs, block] =
        for article <- [c.target, c.source], [%{block: block}] = load(article.id).entry_blocks, do: hd(block.vars)

      Repo.update!(Ecto.Changeset.change(theirs, type: :string, value: "Warm"))
      Repo.update!(Ecto.Changeset.change(block, value: "Varm"))

      {:ok, _} = SyncTest.update_article(c.source.id, %{year: 2024}, c.current_user)
      version = Translations.get_pending_version(Article, c.target.id)
      conn |> open_version(c.target.id, version) |> save()

      [%{block: saved}] = assert_follows_source(c, version).entry_blocks
      assert [%{id: ^id, key: "tone", type: :text, value: "Varm"}] = Repo.preload(saved, :vars, force: true).vars
    end

    test "a stale block the source kept stays and saves", %{conn: conn} = c do
      c = pair(c, &add_stale_block(c, &1, "Gammelt avsnitt", 1))
      translate(c.target, ["First paragraph", "Old paragraph"])
      version = source_saved(c)

      conn |> open_version(c.target.id, version) |> save()

      saved = assert_follows_source(c, version)
      assert {saved.year, texts(saved)} == {2024, ["First paragraph", "Old paragraph"]}
      [_, %{block: stale}] = saved.entry_blocks
      assert Enum.map(Repo.preload(stale, :vars, force: true).vars, & &1.key) == ["old"]
    end

    test "a stale block the source kept stays while another is dropped and added", %{conn: conn} = c do
      c = pair(c, &add_stale_block(c, &1, "Gammelt avsnitt", 1))
      translate(c.target, ["First paragraph", "Old paragraph"])

      [first, _stale] = load(c.source.id).entry_blocks
      drop_block(first)
      TranslationFixtures.add_block(c.source, c.module, c.current_user, "Nytt avsnitt", 2)
      version = source_saved(c)

      conn |> open_version(c.target.id, version) |> save()

      saved = assert_follows_source(c, version)
      assert texts(saved) == ["Old paragraph", "Nytt avsnitt"]
    end

    test "a stale child the source kept stays and saves", %{conn: conn} = c do
      c = pair(c, &add_stale_child_container(c, &1))
      version = source_saved(c)

      conn |> open_version(c.target.id, version) |> save()

      saved = assert_follows_source(c, version)
      assert child_texts(saved) == ["Første barn", "Gammelt barn"]
    end

    test "a stale child the source kept stays while a sibling is dropped and another added", %{conn: conn} = c do
      c = pair(c, &add_stale_child_container(c, &1))
      [_, %{block: container}] = load(c.source.id).entry_blocks
      [first_child, _] = Repo.preload(container, :children).children |> Enum.sort_by(& &1.sequence)
      Repo.delete!(first_child)
      add_child(c, container, "Tredje barn", 2)
      version = source_saved(c)

      conn |> open_version(c.target.id, version) |> save()

      saved = assert_follows_source(c, version)
      assert child_texts(saved) == ["Gammelt barn", "Tredje barn"]
    end

    # A stale multi module block, its entries below it.
    defp add_stale_multi_block(c, source) do
      {:ok, multi} =
        Brando.Content.create_module(
          Factory.params_for(:module,
            name: %{"en" => "List"},
            namespace: %{"en" => "Content"},
            help_text: %{},
            code: "<ul>{{ content }}</ul>",
            multi: true,
            refs: [],
            vars: []
          ),
          c.current_user
        )

      entries =
        for {text, i} <- Enum.with_index(["Første punkt", "Andre punkt"]),
            do: c |> module_block(text, i) |> Map.put("type", "module_entry")

      params = %{
        "uid" => Brando.Utils.generate_uid(),
        "type" => "module",
        "multi" => true,
        "module_id" => multi.id,
        "creator_id" => c.current_user.id,
        "source" => to_string(Article.Blocks),
        "children" => entries
      }

      block = %Block{} |> Block.recursive_block_changeset(params, c.current_user) |> Repo.insert!()
      struct(Article.Blocks, %{entry_id: source.id, block_id: block.id, sequence: 1}) |> Repo.insert!()
      make_stale(block)
    end

    # A stale block holding a region slot, a block in the slot.
    defp add_stale_slot_block(c, source) do
      block = add_stale_block(c, source, "Med område", 1)

      uid = Brando.Utils.generate_uid()

      slot =
        Repo.insert!(%Block{
          uid: uid,
          sync_uid: uid,
          type: :slot,
          slot_kind: :region,
          slot_name: "sidebar",
          slot_module_set: "all",
          source: Article.Blocks,
          creator_id: c.current_user.id,
          parent_id: block.id
        })

      add_child(c, slot, "I området", 0)
      block
    end

    # The texts of a block's descendants, depth first, as saved.
    defp subtree_texts(block) do
      block
      |> Repo.preload([children: :refs], force: true)
      |> Map.fetch!(:children)
      |> Enum.sort_by(&{&1.sequence, &1.id})
      |> Enum.flat_map(fn child ->
        Enum.map(child.refs, & &1.data.data.text) ++ subtree_texts(child)
      end)
    end

    defp stale_subtree(entry),
      do: entry.entry_blocks |> Enum.find(&(&1.block.vars != [])) |> then(&subtree_texts(&1.block))

    defp add_stale_owner(c, source, :multi), do: add_stale_multi_block(c, source)
    defp add_stale_owner(c, source, :slot), do: add_stale_slot_block(c, source)

    defp drop_first_and_add(c) do
      [first | _] = load(c.source.id).entry_blocks
      drop_block(first)
      TranslationFixtures.add_block(c.source, c.module, c.current_user, "Nytt avsnitt", 2)
    end

    for {name, build, texts} <- [
          {"a stale multi block keeps its entries", :multi, ["Første punkt", "Andre punkt"]},
          {"a stale block keeps the blocks in its slot", :slot, ["I området"]}
        ] do
      test name, %{conn: conn} = c do
        c = pair(c, &add_stale_owner(c, &1, unquote(build)))
        version = source_saved(c)

        conn |> open_version(c.target.id, version) |> save()

        saved = assert_follows_source(c, version)
        assert stale_subtree(saved) == unquote(texts)
      end

      test "#{name} while another is dropped and added", %{conn: conn} = c do
        c = pair(c, &add_stale_owner(c, &1, unquote(build)))
        drop_first_and_add(c)
        version = source_saved(c)

        conn |> open_version(c.target.id, version) |> save()

        saved = assert_follows_source(c, version)
        assert stale_subtree(saved) == unquote(texts)
      end
    end

    def change_year(c, year) do
      {:ok, _} = SyncTest.update_article(c.source.id, %{year: year}, c.current_user)
      Translations.get_pending_version(Article, c.target.id)
    end

    defp module_block(c, text, sequence) do
      %{
        "uid" => Brando.Utils.generate_uid(),
        "type" => "module",
        "module_id" => c.module.id,
        "creator_id" => c.current_user.id,
        "sequence" => sequence,
        "source" => to_string(Article.Blocks),
        "refs" => [
          %{
            "uid" => Brando.Utils.generate_uid(),
            "name" => "body",
            "data" => %{"type" => "text", "data" => %{"text" => text}}
          }
        ]
      }
    end

    # A source with the setup's block and what `build` adds, and its
    # translation, translated.
    def pair(c, build) do
      slug = "kilde-#{System.unique_integer([:positive])}"

      {:ok, source} =
        SyncTest.create_article(
          %{title: "Kilde", slug: slug, language: "no", status: "published", year: 2020},
          c.current_user
        )

      TranslationFixtures.add_block(source, c.module, c.current_user, "Første avsnitt", 0)
      build.(source)
      {:ok, target} = Translations.create_target(Article, source.id, :en, c.current_user, mark_translate: false)
      %{c | source: source, target: target}
    end

    defp add_container(c, source, texts, sequence \\ 1) do
      params = %{
        "uid" => Brando.Utils.generate_uid(),
        "type" => "container",
        "creator_id" => c.current_user.id,
        "source" => to_string(Article.Blocks),
        "children" => texts |> Enum.with_index() |> Enum.map(fn {text, i} -> module_block(c, text, i) end)
      }

      container = %Block{} |> Block.recursive_block_changeset(params, c.current_user) |> Repo.insert!()
      struct(Article.Blocks, %{entry_id: source.id, block_id: container.id, sequence: sequence}) |> Repo.insert!()
      container
    end

    defp add_child(c, container, text, sequence) do
      params = Map.put(module_block(c, text, sequence), "parent_id", container.id)
      %Block{} |> Block.recursive_block_changeset(params, c.current_user) |> Repo.insert!()
    end

    defp add_table_block(c, source, row_ids) do
      template = Repo.insert!(%Brando.Content.TableTemplate{uid: Brando.Utils.generate_uid(), name: "Rows"})

      Repo.insert!(%Brando.Content.Var{
        type: :string,
        key: "cell",
        label: %{"en" => "Cell"},
        table_template_id: template.id
      })

      {:ok, module} =
        Brando.Content.create_module(
          Factory.params_for(:module,
            name: %{"en" => "Table"},
            namespace: %{"en" => "Content"},
            help_text: %{},
            code: "<table></table>",
            refs: [],
            vars: [],
            table_template_id: template.id
          ),
          c.current_user
        )

      params = %{
        "uid" => Brando.Utils.generate_uid(),
        "type" => "module",
        "module_id" => module.id,
        "creator_id" => c.current_user.id,
        "source" => to_string(Article.Blocks)
      }

      block = %Block{} |> Block.recursive_block_changeset(params, c.current_user) |> Repo.insert!()
      struct(Article.Blocks, %{entry_id: source.id, block_id: block.id, sequence: 1}) |> Repo.insert!()
      row_ids |> Enum.with_index() |> Enum.each(fn {id, i} -> insert_row(block, id, i) end)
      block
    end

    defp insert_row(block, sync_uid, sequence) do
      Repo.insert!(%Brando.Content.TableRow{
        block_id: block.id,
        sync_uid: sync_uid,
        sequence: sequence,
        vars: [%Brando.Content.Var{type: :string, key: "cell", label: %{"en" => "Cell"}, value: sync_uid, sequence: 0}]
      })
    end
  end

  # A synchronized translation's form (its entry fields) and its block fields
  # (the shared edit session) load one pending version: the session's
  # (`Brando.EditSession.version/1`). The form decides at mount, at a
  # reconnect and after its own save, never on a parent update (#3760).
  describe "one pending version for the form and its block fields" do
    def held_version(view),
      do: view |> render() |> form_params("#article_form_form") |> get_in(["translation_review", "version_id"])

    defp shown_blocks(view),
      do: view |> render() |> Floki.parse_document!() |> Floki.find("form[id^='entry_block_form-']")

    def shown_year(view), do: view |> render() |> form_params("#article_form_form") |> get_in(["article", "year"])
    def shown_title(view), do: view |> render() |> form_params("#article_form_form") |> get_in(["article", "title"])

    def type_title(view, title) do
      params = view |> render() |> form_params("#article_form_form") |> put_in(["article", "title"], title)
      view |> element("#article_form_form") |> render_change(Map.put(params, "_target", ["article", "title"]))
    end

    def waiting?(view), do: has_element?(view, "#translation-panel [data-translation-waiting]")

    # Save and continue editing: the form stays, and loads what the save
    # leaves pending.
    def save_and_stay(view) do
      push_save(view, "article_form", %{"stay" => true})
      assert_push_event(view, "b:submit", %{token: token})
      push_save(view, "article_form", %{"token" => token})
    end

    def other_conn do
      other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
      {other, log_in_user(Phoenix.ConnTest.build_conn(), other)}
    end

    def first_block_uid(c), do: hd(load(c.target.id).entry_blocks).block.uid

    # It can be ending by itself
    def stop_session(c) do
      if pid = Brando.EditSession.whereis(Brando.EditSession.ref(Article, c.target.id, "en")),
        do: DynamicSupervisor.terminate_child(Brando.EditSession.Supervisor, pid)
    end

    # The source adds another block and changes the year again.
    def change_source_again(c, year) do
      TranslationFixtures.add_block(c.source, c.module, c.current_user, "Tredje avsnitt", 2)
      change_year(c, year)
    end

    # 3. The second editor's entry fields load the version the session's
    # blocks are built on, not the newer one; each save is accepted.
    test "a second editor opening after a second source save gets the session's version; both save",
         %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      uid = first_block_uid(c)
      Brando.EditSessionEditors.type(view, uid, "Typed paragraph")

      second = change_source_again(c, 2030)
      refute second.id == first.id

      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, first)
      assert shown_year(other) == "2024"
      assert Brando.EditSessionEditors.shown_text(other, uid) == "Typed paragraph"
      assert waiting?(other)

      # the second editor saves and closes; the first gets the newer one, and is told
      save(other)
      assert load(c.target.id).year == 2024
      Brando.EditSessionEditors.await(fn -> Brando.EditSessionEditors.shows_saved?(view, uid) end)
      await_selector(view, "input[name='article[year]'][value='2030']")
      assert has_element?(view, "#translation-panel [data-translation-caught-up]")

      save(view)
      saved = load(c.target.id)
      assert {saved.year, hd(texts(saved))} == {2030, "Typed paragraph"}
    end

    # The translation has pictures and texts from before they had names
    test "a picture's text that is typed over it is saved", %{conn: conn, current_user: user} = c do
      refs = [Fixtures.ref("photos", %{type: "gallery", data: %{}})]
      module = Fixtures.module!(user, "Photos", "{% ref refs.photos %}", refs: refs)
      images = for _ <- 1..2, do: Factory.insert(:image, creator_id: user.id, status: :processed).id

      texts =
        for id <- images,
            do: %{"object_id" => to_string(id), "object_type" => "image", "title" => "Kyst", "use_default_title" => false}

      ref = %{
        "uid" => Brando.Utils.generate_uid(),
        "name" => "photos",
        "data" => %{"type" => "gallery", "data" => %{"gallery_object_overrides" => texts}},
        "gallery" => %{"config_target" => "default", "gallery_objects" => Enum.map(images, &%{"image_id" => &1})}
      }

      add_block(c, c.source, %{"module_id" => module.id, "refs" => [ref]}, 1)
      conn |> open_version(c.target.id, change_source(c)) |> save()
      Repo.update_all(GalleryObject, set: [uid: nil])

      BrandoIntegration.Repo.query!("""
      UPDATE content_refs SET data = jsonb_set(data, '{data,gallery_object_overrides}',
        (SELECT jsonb_agg(text - 'uid') FROM jsonb_array_elements(data->'data'->'gallery_object_overrides') text))
      WHERE block_id IS NOT NULL AND name = 'photos'
      """)

      view = open_version(conn, c.target.id, change_source_again(c, 2030))
      gallery = fn -> Enum.find(load(c.target.id).entry_blocks, &(hd(&1.block.refs).name == "photos")) end
      uid = gallery.().block.uid
      await_selector(view, "#block-#{uid} .gallery-object")
      captions = ~w(entry_block block refs 0 data data gallery_object_overrides)
      second = to_string(List.last(images))
      posted = view |> render() |> form_params("#entry_block_form-#{uid}") |> get_in(captions)
      [caption] = for {name, %{"object_id" => ^second}} <- posted, do: name
      Brando.EditSessionEditors.set(view, uid, captions ++ [caption, "title"], "Coast")
      save(view)

      assert [%{data: %{data: %{gallery_object_overrides: texts}}}] = gallery.().block.refs
      assert Enum.map(texts, &{&1.object_id, &1.title}) == Enum.zip(Enum.map(images, &to_string/1), ["Kyst", "Coast"])
    end

    test "the version is nobody's work, and what is typed over it its editor's", %{conn: conn} = c do
      version = change_source(c)
      view = open_version(conn, c.target.id, version)
      uid = first_block_uid(c)

      authors = fn ->
        {:ok, %{state: state}} =
          Article
          |> Brando.EditSession.ref(c.target.id)
          |> Brando.EditSession.whereis()
          |> Brando.EditSession.fetch(:blocks)

        for {uid, marks} <- state.authors, do: {uid, marks |> Authors.accounts() |> Enum.to_list()}
      end

      assert [_ | _] = authors.()
      assert Enum.all?(authors.(), fn {_uid, accounts} -> accounts == [] end)

      Brando.EditSessionEditors.type(view, uid, "Typed paragraph")
      Brando.EditSessionEditors.await(fn -> List.keyfind(authors.(), uid, 0) == {uid, [c.current_user.id]} end)
    end

    # The session's version was computed before the translation was written
    # from outside the session (the listing, a proposal). A form that joins
    # keeps that version for its blocks, and shows the entry's fields as they
    # are saved: the version's older copy would take the write back.
    # It opens on what is saved, and has the newer blocks once somebody in the form has them
    test "an editor on the website saves beside a form with a newer version, and its work stays", %{conn: conn} = c do
      put_test_env(Brando.FrontendEdit, enabled: true)
      uid = first_block_uid(c)
      version = change_source(c)
      {_other, other_conn} = other_conn()
      {web, _html} = live_form(other_conn, "/admin/frontend-edit?uid=#{uid}", "article_form")
      await_selector(web, "#base-#{uid}")
      assert session_blocks(c) == [uid]

      view = open_version(conn, c.target.id, version)
      assert [^uid, added] = session_blocks(c)
      Brando.EditSessionEditors.type(view, added, "Typed in the new one")
      Brando.EditSessionEditors.type(web, uid, "From the website")
      for _submit <- 1..2, do: web |> form("#article_form_form") |> render_submit()
      await(fn -> texts(load(c.target.id)) == ["From the website", "Typed in the new one"] end)

      open =
        for %{resolved_at: nil} = item <- Translations.get_pending_version(Article, c.target.id).work_items, do: item.kind

      assert :translate in open
    end

    defp session_blocks(c) do
      session = Brando.EditSession.whereis(Brando.EditSession.ref(Article, c.target.id, "en"))
      Brando.EditSession.Data.state(:sys.get_state(session).data, :blocks).order
    end

    test "a form joining after the translation was written elsewhere does not bring the older values back",
         %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      uid = first_block_uid(c)
      Brando.EditSessionEditors.type(view, uid, "Typed paragraph")

      {:ok, _} = SyncTest.update_article(c.target.id, %{slug: "written-elsewhere"}, c.current_user)

      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, first)
      await_selector(other, "input[name='article[slug]'][value='written-elsewhere']")
      assert Brando.EditSessionEditors.shown_text(other, uid) == "Typed paragraph"

      save(other)
      saved = load(c.target.id)
      assert {saved.slug, hd(texts(saved))} == {"written-elsewhere", "Typed paragraph"}
    end

    # A version's payload holds the translation's status from when it was
    # computed, and a status change does not make a new version: loading the
    # version must not take the status back.
    test "a form loading a version computed before the translation was published keeps it published",
         %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      uid = first_block_uid(c)
      Brando.EditSessionEditors.type(view, uid, "Typed paragraph")

      {:ok, _} = SyncTest.update_article(c.target.id, %{status: :published}, c.current_user)

      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, first)
      save(other)
      assert load(c.target.id).status == :published
    end

    defp caught_up?(view), do: has_element?(view, "#translation-panel [data-translation-caught-up]")

    def load_session_version(view),
      do: view |> element("#translation-panel [data-testid=translation-load-version]") |> render_click()

    # 5. One editor's save takes the newer version into the session: the
    # other's block fields hold its blocks, its form the older version. A
    # form with no unsaved typing in its entry fields loads the session's
    # version into them in place, as a reload would, and says so.
    test "after one editor's save takes the newer version, the other's form loads it in place and saves",
         %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, first)

      change_source_again(c, 2030)
      save_and_stay(view)
      await_selector(view, "input[name='article[year]'][value='2030']")
      third = Translations.get_pending_version(Article, c.target.id)
      assert held_version(view) == to_string(third.id)

      await_selector(other, "input[name='translation_review[version_id]'][value='#{third.id}']")
      assert shown_year(other) == "2030"
      assert caught_up?(other)
      refute behind?(other)

      save(other)
      saved = assert_follows_source(c, third)
      assert saved.year == 2030
    end

    # The session has one version, so a block field that only the second form has can't bring
    # it another for itself alone
    test "a form with another block field that opens after a second source save takes the others along",
         %{conn: conn} = c do
      view = open_version(conn, c.target.id, change_source(c))

      [_first, added] = load(c.source.id).entry_blocks
      drop_block(added)
      {:ok, _} = SyncTest.update_article(c.source.id, %{year: 2030}, c.current_user)
      second = Translations.get_pending_version(Article, c.target.id)

      {_other, other_conn} = other_conn()
      {notes, _html} = live_form(other_conn, "/admin/articles/update/#{c.target.id}/notes", "article_form")
      held? = "input[name='translation_review[version_id]'][value='#{second.id}']"
      for form <- [notes, view], do: await_selector(form, held?)
      for form <- [notes, view], do: assert(length(shown_blocks(form)) == 1)

      save(view)
      assert assert_follows_source(c, second).year == 2030
    end

    # Ann's form has the blocks, and Bob's the notes too
    test "a form that saves takes a block field it hasn't along to the new version", %{conn: conn} = c do
      note = add_note(c)
      first = source_saved(c)
      ann = open_version(conn, c.target.id, first)
      {_other, other_conn} = other_conn()
      {bob, _html} = live_form(other_conn, "/admin/articles/update/#{c.target.id}/notes", "article_form")
      await_selector(bob, "input[name='translation_review[version_id]'][value='#{first.id}']")
      assert length(shown_blocks(bob)) == 2

      drop_block(note)
      change_year(c, 2030)
      save_and_stay(ann)
      await_selector(ann, "input[name='article[year]'][value='2030']")
      await(fn -> length(shown_blocks(bob)) == 1 end)

      save(bob)
      assert Brando.EditSession.saved_rows(Article, c.target.id).notes == []
    end

    defp add_note(c) do
      block = TranslationFixtures.add_block(c.source, c.module, c.current_user, "Et notat", 5)
      Repo.delete!(Repo.get_by!(Article.Blocks, block_id: block.id))

      Repo.insert!(struct!(Article.Notes, entry_id: c.source.id, block_id: block.id, sequence: 0))
      |> Map.put(:block, block)
    end

    # Typing in a focused field arrives just after the session moves
    # on. The form stays behind and refuses to submit. The panel's button loads the
    # session's version, which replaces the typing in the entry fields and
    # keeps the block edits (they are the session's); then it saves.
    test "a form behind with typing in its fields refuses to save until its button loads the session's version",
         %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, first)
      uid = first_block_uid(c)
      focus_field(other, "title")

      change_source_again(c, 2030)
      save_and_stay(view)
      await_selector(view, "input[name='article[year]'][value='2030']")
      third = Translations.get_pending_version(Article, c.target.id)
      saved_at = load(c.target.id).updated_at

      await_selector(other, "#translation-panel [data-translation-behind]")
      type_title(other, "Typed title")
      assert shown_title(other) == "Typed title"
      assert held_version(other) == to_string(first.id)

      push_save(other, "article_form", %{"stay" => true})
      assert_push_event(other, "b:alert", %{type: "error"})
      refute_push_event(other, "b:submit", %{}, 200)
      assert load(c.target.id).updated_at == saved_at

      # a block edit while behind goes to the session, and stays
      Brando.EditSessionEditors.type(other, uid, "Typed paragraph")
      load_session_version(other)

      await_selector(other, "input[name='translation_review[version_id]'][value='#{third.id}']")
      refute behind?(other)
      assert {shown_year(other), shown_title(other)} == {"2030", "Tittel"}
      assert Brando.EditSessionEditors.shown_text(other, uid) == "Typed paragraph"

      # Save and continue editing, as chosen for the refused save
      save_and_stay(other)
      await(fn -> Repo.get!(PendingVersion, third.id).status == :applied end)
      saved = assert_follows_source(c, third)
      assert {saved.year, saved.title, hd(texts(saved))} == {2030, "Tittel", "Typed paragraph"}
    end

    test "a reviewed submit refused after the session advances releases its blocks for the next save",
         %{conn: conn} = c do
      view = open(conn, c.target.id)
      await(fn -> form_assigns(view).translation.decided? end)
      uid = first_block_uid(c)
      type_title(view, "Typed title")
      view |> element("button[phx-click*='review_entry']") |> render_click()
      accept = "#article_form-impact [phx-value-mode=push_submit]"
      await_selector(view, accept)
      view |> element(accept) |> render_click()
      assert_push_event(view, "b:submit", %{token: token})
      submit_review(view, token)
      assert_push_event(view, "b:submit", %{token: continuation})

      change_year(c, 2030)
      Brando.EditSession.sync_saved(load(c.target.id))
      await_selector(view, "#translation-panel [data-translation-behind]")
      submit_review(view, continuation)
      assert_push_event(view, "b:alert", %{type: "error"})
      load_session_version(view)
      await_selector(view, "input[name='article[year]'][value='2030']")
      Brando.EditSessionEditors.type(view, uid, "After catching up")

      push_save(view, "article_form", %{})
      assert_push_event(view, "b:submit", %{token: token})
      push_save(view, "article_form", %{"token" => token})
      assert_redirect(view)
      saved = load(c.target.id)
      assert {saved.year, hd(texts(saved))} == {2030, "After catching up"}
    end

    defp submit_review(view, token) do
      form = view |> render() |> form_params("#article_form_form") |> Plug.Conn.Query.encode()
      view |> with_target(cid_of(view, "#article_form-el")) |> render_hook("save_form", %{form: form, token: token})
    end

    defp quote_params(view), do: view |> render() |> form_params("#article_form_form")
    defp shown_quotes(view), do: for(row <- FormRows.rows(quote_params(view)["article"], "quotes"), do: row["text"])

    # A quote is told by its place
    defp type_quote(view, place, text) do
      form = with_target(view, cid_of(view, "#article_form-el"))

      %{"_target" => [_, _, index, _]} =
        event = FormRows.change(quote_params(view), ["article", "quotes", "#{place}", "text"], text)

      form |> render_hook("focus", %{"field" => "article[quotes][#{index}][text]"})
      view |> element("#article_form_form") |> render_change(event)
    end

    # The form is behind with typing in a quote when the other editor saves
    # the quotes, that typing with them. The button loads the session's
    # version with the quotes as saved, and leaving them later changes nothing.
    test "a form behind in the quotes loads the session's version with the saved quotes", %{conn: conn} = c do
      {:ok, source} =
        SyncTest.create_article(
          %{
            title: "Sitater",
            slug: "sitater",
            language: "no",
            status: "published",
            year: 2020,
            quotes: [%{text: "En"}, %{text: "To"}]
          },
          c.current_user
        )

      TranslationFixtures.add_block(source, c.module, c.current_user, "Første avsnitt", 0)
      {:ok, target} = Translations.create_target(Article, source.id, :en, c.current_user, mark_translate: false)
      translate(target, ["First paragraph"])
      c = %{c | source: source, target: target}

      first = change_source(c)
      view = open_version(conn, target.id, first)
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, target.id, first)
      type_quote(other, 0, "One by other")

      type_quote(view, 1, "Two by view")
      change_source_again(c, 2030)
      save_and_stay(view)
      await_selector(view, "input[name='article[year]'][value='2030']")
      third = Translations.get_pending_version(Article, target.id)
      await_selector(other, "#translation-panel [data-translation-behind]")
      assert shown_quotes(other) == ["One by other", "Two by view"]
      type_quote(other, 0, "One by other, on")

      load_session_version(other)
      await_selector(other, "input[name='translation_review[version_id]'][value='#{third.id}']")
      assert shown_quotes(other) == ["One by other", "Two by view"]

      other |> with_target(cid_of(other, "#article_form-el")) |> render_hook("blur", %{})
      assert shown_quotes(other) == ["One by other", "Two by view"]
    end

    # A version's rows are named by their place in it, so the first new row of
    # two lists has one name (`EntryRows.saved_keys/2`)
    test "the new rows of two lists keep their own notes and uploads once they are saved", %{conn: conn} = c do
      %{current_user: user} = c
      rows = %{items: [%{label: "Ny rad"}], quotes: [%{text: "Nytt sitat"}]}
      c.source.id |> load() |> Article.changeset(rows, user) |> Repo.update!()
      view = open_version(conn, c.target.id, change_source(c))
      article = quote_params(view)["article"]
      assert [%{"_key" => key}] = FormRows.rows(article, "items")
      assert [%{"_key" => ^key}] = FormRows.rows(article, "quotes")

      [on_item, on_quote] =
        for path <- ["items.#{key}.label", "quotes.#{key}.text"] do
          {:ok, note, _} = Brando.Notes.create_thread(Article, c.target.id, user, %{body: "Shorter?", field_path: path})
          note
        end

      save_and_stay(view)
      %{items: [item], quotes: [quote]} = load(c.target.id)
      assert Repo.reload!(on_item).field_path == "items.id-#{item.id}.label"
      assert Repo.reload!(on_quote).field_path == "quotes.id-#{quote.id}.text"

      # It was under way during the save
      image = Factory.insert(:image, creator: user, status: :processed, path: "images/ferry.jpg")

      upload = %{
        "kind" => "entry_field",
        "singular" => "article",
        "field" => "cover",
        "path" => ["items", 0],
        "row_key" => key,
        "expected_asset_id" => "none"
      }

      send(view.pid, {:asset_ready, upload, image})
      save_and_stay(view)
      assert [%{cover_id: cover_id}] = load(c.target.id).items
      assert cover_id == image.id
    end

    # `other` has typed in the first of three quotes when `view` saves, and is
    # behind the version `third` since
    defp open_behind_in_quotes(%{conn: conn} = c) do
      quotes = for text <- ["En", "To", "Tre"], do: %{text: text}
      attrs = %{title: "Sitater", slug: "sitater", language: "no", status: "published", year: 2020, quotes: quotes}
      {:ok, source} = SyncTest.create_article(attrs, c.current_user)
      TranslationFixtures.add_block(source, c.module, c.current_user, "Første avsnitt", 0)
      {:ok, target} = Translations.create_target(Article, source.id, :en, c.current_user, mark_translate: false)
      translate(target, ["First paragraph"])
      c = %{c | source: source, target: target}

      first = change_source(c)
      view = open_version(conn, target.id, first)
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, target.id, first)
      type_quote(other, 0, "One by other")
      change_source_again(c, 2030)
      save_and_stay(view)
      await_selector(view, "input[name='article[year]'][value='2030']")
      third = Translations.get_pending_version(Article, target.id)
      await_selector(other, "#translation-panel [data-translation-behind]")
      {view, other, third}
    end

    defp remove_quote(view, place),
      do: control_quotes(view, FormRows.remove(quote_params(view), ["article", "quotes"], place))

    defp move_quotes(view, order),
      do: control_quotes(view, FormRows.reorder(quote_params(view), ["article", "quotes"], order))

    defp control_quotes(view, event) do
      form = with_target(view, cid_of(view, "#article_form-el"))
      render_hook(form, "validate", with_operation(event, view))
    end

    # Which quotes there are and their order go back as what was typed does
    test "loading the session's version takes back the quotes the editor added, removed and moved, and only those", c do
      {view, other, third} = open_behind_in_quotes(c)

      # The colleague moves the last quote to the top, before and after which
      # the other editor changes the list
      remove_quote(other, 1)
      await(fn -> shown_quotes(view) == ["One by other", "Tre"] end)
      move_quotes(view, [1, 0])
      await(fn -> shown_quotes(other) == ["Tre", "One by other"] end)
      other |> element("#article_quotes-table .add-entry-button") |> render_click()
      type_quote(other, 2, "Four by other")
      move_quotes(other, [2, 0, 1])
      await(fn -> shown_quotes(view) == ["Four by other", "Tre", "One by other"] end)

      load_session_version(other)
      await_selector(other, "input[name='translation_review[version_id]'][value='#{third.id}']")
      for view <- [view, other], do: await(fn -> shown_quotes(view) == ["Tre", "One by other", "To"] end)
    end

    test "loading the session's version takes back the editor's move though a colleague has moved another quote since",
         c do
      {view, other, third} = open_behind_in_quotes(c)
      move_quotes(other, [1, 0, 2])
      await(fn -> shown_quotes(view) == ["To", "One by other", "Tre"] end)
      move_quotes(view, [2, 0, 1])
      await(fn -> shown_quotes(other) == ["Tre", "To", "One by other"] end)

      load_session_version(other)
      await_selector(other, "input[name='translation_review[version_id]'][value='#{third.id}']")
      for view <- [view, other], do: await(fn -> shown_quotes(view) == ["Tre", "One by other", "To"] end)
    end

    defp form_assigns(view) do
      {components, _, _} = :sys.get_state(view.pid).components

      Enum.find_value(components, fn
        {_cid, {BrandoAdmin.Components.Form, _id, assigns, _private, _prints}} -> assigns
        _ -> nil
      end)
    end

    # The session moves on twice while the form is behind: the button loads
    # the latest version.
    test "a form behind twice in a row loads the latest version", %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, first)
      focus_field(other, "title")

      change_source_again(c, 2030)
      save_and_stay(view)
      await_selector(view, "input[name='article[year]'][value='2030']")
      await_selector(other, "#translation-panel [data-translation-behind]")
      type_title(other, "Typed title")

      change_year(c, 2031)
      save_and_stay(view)
      await_selector(view, "input[name='article[year]'][value='2031']")
      fifth = Translations.get_pending_version(Article, c.target.id)
      render(other)
      assert behind?(other)
      assert shown_title(other) == "Typed title"

      load_session_version(other)
      await_selector(other, "input[name='translation_review[version_id]'][value='#{fifth.id}']")
      assert shown_year(other) == "2031"

      save(other)
      saved = assert_follows_source(c, fifth)
      assert saved.year == 2031
    end

    test "a form without typing behind twice in a row loads each version in place", %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, first)

      change_source_again(c, 2030)
      save_and_stay(view)
      await_selector(view, "input[name='article[year]'][value='2030']")
      await_selector(other, "input[name='article[year]'][value='2030']")

      change_year(c, 2031)
      save_and_stay(view)
      await_selector(view, "input[name='article[year]'][value='2031']")
      fifth = Translations.get_pending_version(Article, c.target.id)
      await_selector(other, "input[name='translation_review[version_id]'][value='#{fifth.id}']")
      assert shown_year(other) == "2031"
      refute behind?(other)

      save(other)
      assert load(c.target.id).year == 2031
    end

    # The translation is written from the listing while the form is behind:
    # the session keeps the version its blocks are built on, computed before
    # that write. Loading it does what a form joining with it does: the
    # blocks are the session's, the entry fields as saved, since the
    # version's older copy would take the write back.
    test "a form behind a version computed before the translation's last save shows its fields as saved",
         %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, first)
      focus_field(other, "title")

      change_source_again(c, 2030)
      save_and_stay(view)
      await_selector(view, "input[name='article[year]'][value='2030']")
      third = Translations.get_pending_version(Article, c.target.id)
      await_selector(other, "#translation-panel [data-translation-behind]")
      type_title(other, "Typed title")

      {:ok, _} = SyncTest.update_article(c.target.id, %{slug: "written-elsewhere"}, c.current_user)
      refute Translations.get_pending_version(Article, c.target.id).base_fingerprint == third.base_fingerprint

      load_session_version(other)
      await_selector(other, "input[name='translation_review[version_id]'][value='#{third.id}']")
      refute behind?(other)
      # the source-controlled values the version holds arrive after the next save
      assert {shown_title(other), shown_year(other)} == {"Tittel", "2024"}
      await_selector(other, "input[name='article[slug]'][value='written-elsewhere']")

      save(other)
      saved = load(c.target.id)
      assert {saved.slug, saved.year} == {"written-elsewhere", 2024}
    end

    # Typing as the browser sends it: the field takes the focus, the value
    # changes, and leaving the field ships it to the other editors.
    defp type_and_leave(view, field, value) do
      name = "article[#{field}]"
      view |> with_target(cid_of(view, "#article_form-el")) |> render_hook("focus", %{"field" => name})
      params = view |> render() |> form_params("#article_form_form") |> put_in(["article", field], value)
      view |> element("#article_form_form") |> render_change(Map.put(params, "_target", ["article", field]))
      view |> with_target(cid_of(view, "#article_form-el")) |> render_hook("blur", %{"field" => name})
    end

    defp type_field(view, field, value) do
      params = view |> render() |> form_params("#article_form_form") |> put_in(["article", field], value)
      view |> element("#article_form_form") |> render_change(Map.put(params, "_target", ["article", field]))
    end

    defp click_through(view, field) do
      name = "article[#{field}]"
      view |> with_target(cid_of(view, "#article_form-el")) |> render_hook("focus", %{"field" => name})
      view |> with_target(cid_of(view, "#article_form-el")) |> render_hook("blur", %{"field" => name})
    end

    # Another editor typed a title after their save and shipped it; the form
    # behind, with its own typing elsewhere, loads the version with its
    # button. The title it received is theirs: it stays in the form, does not
    # ship back as this editor's, and is what this editor's save stores.
    test "a value another editor typed survives the button's load and is not shipped back", %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, first)
      # The final input arrives after the first editor's save.
      focus_field(other, "subtitle")

      change_source_again(c, 2030)
      save_and_stay(view)
      await_selector(view, "input[name='article[year]'][value='2030']")
      third = Translations.get_pending_version(Article, c.target.id)
      await_selector(other, "#translation-panel [data-translation-behind]")
      type_field(other, "subtitle", "Typed subtitle")

      type_and_leave(view, "title", "Title from the first")
      await_selector(other, "input[name='article[title]'][value='Title from the first']")

      load_session_version(other)
      await_selector(other, "input[name='translation_review[version_id]'][value='#{third.id}']")
      assert {shown_title(other), shown_year(other)} == {"Title from the first", "2030"}

      click_through(other, "slug")
      render(view)
      assert shown_title(view) == "Title from the first"

      save(other)
      assert load(c.target.id).title == "Title from the first"
    end

    test "loading a synchronized version keeps the peer's shared text on the new version", %{conn: conn} = c do
      Brando.Test.Support.put_test_env(:collaborative_text, true)
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      {_, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, first)
      focus_field(other, "subtitle")
      change_source_again(c, 2030)
      save_and_stay(view)
      await_selector(other, "#translation-panel [data-translation-behind]")
      type_field(other, "subtitle", "Local subtitle")

      target = with_target(view, cid_of(view, "#article_form-el"))
      path = ~w(article title)
      render_hook(target, "shared_text", %{path: path, bind: true})
      assert_reply(view, %{name: name, snapshot: snapshot})
      doc = Yex.Doc.new()
      :ok = Yex.apply_update(doc, Base.decode64!(snapshot))
      Yex.Text.insert(Yex.Doc.get_text(doc, name), 0, "New ")
      update = Base.encode64(Yex.encode_state_as_update!(doc))
      render_hook(target, "shared_text", %{path: path, name: name, update: update})
      assert_reply(view, %{ok: true})
      await(fn -> shown_title(other) == "New Tittel" end)

      load_session_version(other)
      await(fn -> shown_year(other) == "2030" end)
      assert shown_title(other) == "New Tittel"
      save(other)
      assert load(c.target.id).title == "New Tittel"
    end

    # A form that joins gets the other editors' unsaved values, then loads
    # the session's version (`{:keep, …}`): the values stay theirs.
    test "a form joining keeps the values other editors typed when it loads the session's version",
         %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      type_and_leave(view, "title", "Title from the first")

      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, first)
      await_selector(other, "input[name='article[title]'][value='Title from the first']")

      click_through(other, "slug")
      render(view)
      assert shown_title(view) == "Title from the first"
      assert shown_title(other) == "Title from the first"
    end

    def focus_field(view, field),
      do: view |> with_target(cid_of(view, "#article_form-el")) |> render_hook("focus", %{"field" => "article[#{field}]"})

    defp blur_field(view, field),
      do: view |> with_target(cid_of(view, "#article_form-el")) |> render_hook("blur", %{"field" => "article[#{field}]"})

    # The editor is in a field when the session moves on: what they type
    # there may not have reached the form yet (a rich text commits after a
    # pause), so the form waits. Leaving the field without typing, it
    # catches up then.
    test "a form whose editor is in a field catches up when they leave it untyped", %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, first)
      focus_field(other, "title")

      change_source_again(c, 2030)
      save_and_stay(view)
      await_selector(view, "input[name='article[year]'][value='2030']")
      third = Translations.get_pending_version(Article, c.target.id)
      await_selector(other, "#translation-panel [data-translation-behind]")
      assert held_version(other) == to_string(first.id)

      blur_field(other, "title")
      await_selector(other, "input[name='translation_review[version_id]'][value='#{third.id}']")
      assert caught_up?(other)
      assert shown_year(other) == "2030"
    end

    # The editor was typing in a rich text when the session moved on: its
    # last words commit as they leave it (the debounce flushes on blur), so
    # the form is behind with typing, and offers the button.
    test "a form whose editor typed in a field before leaving it stays behind with the button", %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, first)
      focus_field(other, "subtitle")

      change_source_again(c, 2030)
      save_and_stay(view)
      await_selector(view, "input[name='article[year]'][value='2030']")
      await_selector(other, "#translation-panel [data-translation-behind]")

      type_field(other, "subtitle", "Typed before the pause")
      blur_field(other, "subtitle")
      render(other)
      assert behind?(other)
      assert has_element?(other, "#translation-panel [data-testid=translation-load-version]")
      assert held_version(other) == to_string(first.id)
      assert shown_subtitle(other) == "Typed before the pause"
    end

    defp tick(view, path) do
      params =
        view
        |> render()
        |> form_params("#article_form_form")
        |> Map.put("translation_review", %{"acknowledged" => [path]})

      view |> element("#article_form_form") |> render_change(params)
    end

    defp ticked?(view, path),
      do: has_element?(view, "input[name='translation_review[acknowledged][]'][value='#{path}'][checked]")

    defp translate_item(version), do: Enum.find(version.work_items, &(&1.kind == :translate))

    # A tick is for the source text the editor reviewed. The form catches up
    # to a version where the source changed that text again: the tick goes.
    test "a review tick on a text the source changed again does not carry onto the version caught up with",
         %{conn: conn} = c do
      first = change_source(c)
      item = translate_item(first)
      view = open_version(conn, c.target.id, first)
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, first)
      tick(other, item.path)
      assert ticked?(other, item.path)

      [_, join] = load(c.source.id).entry_blocks
      set_text(join.block, "Endret avsnitt")
      change_year(c, 2030)
      save_and_stay(view)
      await_selector(view, "input[name='article[year]'][value='2030']")
      third = Translations.get_pending_version(Article, c.target.id)
      assert Enum.any?(third.work_items, &(&1.path == item.path and &1.source_digest != item.source_digest))

      await_selector(other, "input[name='translation_review[version_id]'][value='#{third.id}']")
      refute ticked?(other, item.path)
    end

    # The same text, unchanged in the newer version: the tick stays.
    test "a review tick on a text the source left alone stays on the version caught up with", %{conn: conn} = c do
      first = change_source(c)
      item = translate_item(first)
      view = open_version(conn, c.target.id, first)
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, first)
      tick(other, item.path)

      change_source_again(c, 2030)
      save_and_stay(view)
      await_selector(view, "input[name='article[year]'][value='2030']")
      third = Translations.get_pending_version(Article, c.target.id)
      assert Enum.any?(third.work_items, &(&1.path == item.path and &1.source_digest == item.source_digest))

      await_selector(other, "input[name='translation_review[version_id]'][value='#{third.id}']")
      assert ticked?(other, item.path)
    end

    # The page of a revision's working copy has nothing of a pending version, and is
    # not to get it: it is what its revision was.
    test "a revision's working copy offers no button for a newer version, and ignores a click", %{conn: conn} = c do
      {:ok, %{revision: number}} = Brando.Revisions.create_revision(load(c.target.id), c.current_user, false)
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      {_other, other_conn} = other_conn()
      other = other_conn |> open_version(c.target.id, first) |> open_revision(number)
      year = fn -> other |> render() |> form_params("#article_form_form") |> get_in(~w(article year)) end
      was = year.()
      refute was == "2030"

      change_source_again(c, 2030)
      settle(view)
      settle(other)
      refute has_element?(other, "#translation-panel [data-testid=translation-load-version]")
      other |> with_target(cid_of(other, "#article_form-el")) |> render_click("load_session_version", %{})
      assert year.() == was
      refute held_version(other) == to_string(first.id)
    end

    # The session moves on while the form's save collects its blocks: the
    # button waits. The save is refused once it runs, and the button is back.
    test "a form behind while its save is collecting offers no button and ignores a click", %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, first)
      type_title(other, "Typed title")

      push_save(other, "article_form", %{"stay" => true})

      change_source_again(c, 2030)
      save_and_stay(view)
      await_selector(view, "input[name='article[year]'][value='2030']")
      await_selector(other, "#translation-panel [data-translation-behind]")
      refute has_element?(other, "#translation-panel [data-testid=translation-load-version]")
      other |> with_target(cid_of(other, "#article_form-el")) |> render_click("load_session_version", %{})
      assert held_version(other) == to_string(first.id)
      assert shown_title(other) == "Typed title"

      assert_push_event(other, "b:submit", %{token: token})
      push_save(other, "article_form", %{"token" => token})
      assert_push_event(other, "b:alert", %{type: "error"})
      assert has_element?(other, "#translation-panel [data-testid=translation-load-version]")
    end

    # A keystroke the browser sent before the caught-up form reached it
    # carries the older version's values (inert inputs submit too): they are
    # the browser's old form, not this editor's edits, and do not ship.
    test "a keystroke sent before the caught-up version reached the browser does not take it back",
         %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, first)
      before = other |> render() |> form_params("#article_form_form")

      change_source_again(c, 2030)
      save_and_stay(view)
      await_selector(view, "input[name='article[year]'][value='2030']")
      third = Translations.get_pending_version(Article, c.target.id)
      await_selector(other, "input[name='translation_review[version_id]'][value='#{third.id}']")

      params = before |> put_in(["article", "subtitle"], "Typed") |> Map.put("_target", ["article", "subtitle"])
      other |> element("#article_form_form") |> render_change(params)
      assert shown_year(other) == "2030"

      blur_field(other, "subtitle")
      render(view)
      assert shown_year(view) == "2030"
      assert shown_subtitle(view) == "Typed"
    end

    defp shown_subtitle(view),
      do: view |> render() |> form_params("#article_form_form") |> get_in(["article", "subtitle"])

    # A form without block fields has no edit session, so another editor's
    # save never puts it behind: nothing of this applies to it. It holds its
    # version until its own save, as before.
    test "a form without block fields is never behind another editor's save", %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      {_other, other_conn} = other_conn()
      {other, _} = live_form(other_conn, "/admin/articles/update/#{c.target.id}/no-blocks", "article_form")
      await_selector(other, "input[name='translation_review[version_id]'][value='#{first.id}']")

      change_source_again(c, 2030)
      save_and_stay(view)
      await_selector(view, "input[name='article[year]'][value='2030']")
      render(other)

      refute behind?(other) or caught_up?(other)
      refute has_element?(other, "#translation-panel [data-testid=translation-load-version]")
      assert held_version(other) == to_string(first.id)
    end

    # 6. The second reverted attempt kept a flag no version consumed: a
    # version with only work items left it set, and the next version's
    # blocks were skipped while its entry fields loaded.
    test "a version with only work items, then one with structure", %{conn: conn, current_user: user} = c do
      {:ok, source} =
        SyncTest.create_article(
          %{
            title: "Ny kilde",
            slug: "ny-kilde-#{System.unique_integer([:positive])}",
            language: "no",
            status: "published",
            year: 2020
          },
          user
        )

      TranslationFixtures.add_block(source, c.module, user, "Avsnitt", 0)
      {:ok, target} = Translations.create_target(Article, source.id, :en, user)
      c = %{c | source: source, target: target}
      work = Translations.get_pending_version(Article, target.id)

      view = open_version(conn, target.id, work)
      uid = first_block_uid(c)
      Brando.EditSessionEditors.type(view, uid, "Paragraph")

      TranslationFixtures.add_block(source, c.module, user, "Nytt avsnitt", 1)
      change_year(c, 2024)
      save_and_stay(view)

      await_selector(view, "input[name='article[year]'][value='2024']")
      structure = Translations.get_pending_version(Article, target.id)
      # the version's new block, in the block field
      await(fn -> length(Regex.scan(~r/<form[^>]*id="entry_block_form-/, render(view))) == 2 end)
      assert has_element?(view, "#translation-panel .translation-structure")
      save(view)

      saved = assert_follows_source(c, structure)
      assert {saved.year, texts(saved)} == {2024, ["Paragraph", "Nytt avsnitt"]}
    end

    # 7. The first reverted attempt kept the held version by copying the
    # previous state: a read with no pending version in between lost it.
    test "a read with no pending version in between does not hide a waiting one", %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)

      Repo.update!(Ecto.Changeset.change(Repo.get!(PendingVersion, first.id), status: :superseded))
      Phoenix.LiveView.send_update(view.pid, BrandoAdmin.Components.Form, id: "article_form")
      render(view)
      refute waiting?(view)
      assert held_version(view) == to_string(first.id)

      change_year(c, 2030)
      Phoenix.LiveView.send_update(view.pid, BrandoAdmin.Components.Form, id: "article_form")
      await_selector(view, "#translation-panel [data-translation-waiting]")
      assert held_version(view) == to_string(first.id)
      assert shown_year(view) == "2024"
    end

    # 9. Applying a translate proposal writes the translation outside the
    # form (`Translations.save_work/5`, then `EditSession.sync_saved/1`, as
    # `Proposals.announce/2` does). The open form is not told as of
    # another editor's save: its blocks take the written rows through the
    # session, and its save still passes against the version it holds.
    test "a translate proposal applied while the form is open", %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      [item] = Enum.filter(first.work_items, &(&1.kind == :translate))

      {:ok, %{entry: entry}} =
        Translations.save_work(Article, c.target.id, %{texts: %{item.path => "New paragraph"}}, c.current_user,
          mutation: [show_notification: false, pubsub: false]
        )

      Brando.EditSession.sync_saved(entry)
      [_, %{block: %{uid: new_uid}}] = load(c.target.id).entry_blocks
      await(fn -> Brando.EditSessionEditors.shown_text(view, new_uid) == "New paragraph" end)
      refute has_element?(view, "#translation-panel [data-translation-behind]")

      save(view)
      saved = load(c.target.id)
      assert {saved.year, texts(saved)} == {2024, ["First paragraph", "New paragraph"]}
    end

    # 13. The session crashes and the editors rejoin
    # (`Brando.EditSessionRejoin`): the first form back tells the new
    # session the version it holds, unless it is behind it.
    defp session_version(c) do
      pid = Brando.EditSession.whereis(Brando.EditSession.ref(Article, c.target.id, "en"))
      :sys.get_state(pid).data.version
    end

    defp behind?(view), do: has_element?(view, "#translation-panel [data-translation-behind]")

    test "after a crash, the first form back puts back the version both hold", %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, first)
      target = load(c.target.id)

      Brando.EditSessionRejoin.hold(view)
      Brando.EditSessionRejoin.kill_session(target)
      Brando.EditSessionRejoin.await_joined(other, target)
      await(fn -> session_version(c) == first.id end)
      Brando.EditSessionRejoin.release(view)
      Brando.EditSessionRejoin.await_joined(view, target)
      render(view)

      assert session_version(c) == first.id
      refute behind?(view) or behind?(other)
    end

    test "after a crash, a form behind the session does not put back its older version", %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, first)
      # The focused field waits for its last input across the save.
      focus_field(other, "title")

      change_source_again(c, 2030)
      save_and_stay(view)
      await_selector(view, "input[name='article[year]'][value='2030']")
      third = Translations.get_pending_version(Article, c.target.id)
      await_selector(other, "#translation-panel [data-translation-behind]")
      type_title(other, "Typed title")
      target = load(c.target.id)

      Brando.EditSessionRejoin.hold(view)
      Brando.EditSessionRejoin.kill_session(target)
      Brando.EditSessionRejoin.await_joined(other, target)
      render(other)
      Brando.EditSessionRejoin.release(view)
      Brando.EditSessionRejoin.await_joined(view, target)
      await(fn -> session_version(c) == third.id end)
      render(view)

      refute behind?(view)
      assert behind?(other)
      assert held_version(view) == to_string(third.id)
    end

    # 12. Someone who may not change the entry shows the version without
    # taking it: their block fields send nothing, so the session's blocks
    # are not built on it. The editor who opens next loads it.
    defp read_only_conn do
      user = Brando.Test.Users.insert_user(role: :user)
      log_in_user(Phoenix.ConnTest.build_conn(), user)
    end

    defp block_count(view), do: length(Regex.scan(~r/<form[^>]*id="entry_block_form-/, render(view)))

    test "a read-only form that opens first leaves the version to the editor", %{conn: conn} = c do
      first = change_source(c)
      viewer = open_version(read_only_conn(), c.target.id, first)
      assert shown_year(viewer) == "2024"
      await(fn -> block_count(viewer) == 2 end)

      view = open_version(conn, c.target.id, first)
      assert shown_year(view) == "2024"
      # the version's new block, in the editor's block field
      await(fn -> block_count(view) == 2 end)
      save(view)

      saved = assert_follows_source(c, first)
      assert {saved.year, texts(saved)} == {2024, ["First paragraph", "Nytt avsnitt"]}
    end

    # The session refuses the change alone: the version stays on the page
    test "a read-only form keeps the version it shows when a change to a block is refused", c do
      viewer = open_version(read_only_conn(), c.target.id, change_source(c))
      await(fn -> block_count(viewer) == 2 end)
      [_, uid] = Regex.run(~r/<form[^>]*id="entry_block_form-([^"]+)"/, render(viewer))
      text = Brando.EditSessionEditors.shown_text(viewer, uid)

      Brando.EditSessionEditors.type(viewer, uid, "<p>Refused</p>")
      await(fn -> Brando.EditSessionEditors.shown_text(viewer, uid) == text end)
      assert block_count(viewer) == 2
    end

    # The version's changes are nobody's own: whoever comes back with them brings them
    test "after a crash, a read-only form that is back first leaves the version to the editor", %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      viewer = open_version(read_only_conn(), c.target.id, first)
      for form <- [view, viewer], do: await(fn -> block_count(form) == 2 end)
      target = load(c.target.id)

      Brando.EditSessionRejoin.hold(view)
      Brando.EditSessionRejoin.kill_session(target)
      Brando.EditSessionRejoin.await_joined(viewer, target)
      Brando.EditSessionRejoin.release(view)
      Brando.EditSessionRejoin.await_joined(view, target)
      await(fn -> session_version(c) == first.id end)

      for form <- [view, viewer], do: await(fn -> block_count(form) == 2 end)
      save(view)
      saved = assert_follows_source(c, first)
      assert {saved.year, texts(saved)} == {2024, ["First paragraph", "Nytt avsnitt"]}
    end

    test "a read-only form that opens after the editor keeps the session's version", %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      await(fn -> block_count(view) == 2 end)

      viewer = open_version(read_only_conn(), c.target.id, first)
      assert shown_year(viewer) == "2024"
      await(fn -> block_count(viewer) == 2 end)

      save(view)
      saved = assert_follows_source(c, first)
      assert {saved.year, texts(saved)} == {2024, ["First paragraph", "Nytt avsnitt"]}
    end

    # 11. The save schedules the form's decision 100 ms later; a parent
    # update (presence) in between rebuilds the state, and the decision
    # still follows the save: the form loads what it left pending.
    test "a parent update between the save and the decision does not keep the version just saved",
         %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      type_title(view, "Typed title")
      second = change_source_again(c, 2030)

      save_and_stay(view)
      Phoenix.LiveView.send_update(view.pid, BrandoAdmin.Components.Form, id: "article_form")

      await_selector(view, "input[name='article[year]'][value='2030']")
      third = Translations.get_pending_version(Article, c.target.id)
      refute third.id == first.id
      assert second.id && held_version(view) == to_string(third.id)
      assert shown_title(view) == "Typed title"
      assert load(c.target.id).title == "Typed title"
    end

    # 10. A type without block fields saves without collecting blocks
    # (`saved_entry/3`): Save and continue decides again all the same, and
    # loads what the save left pending.
    test "a type without block fields loads the newer version after Save and continue", %{conn: conn, current_user: user} do
      {:ok, source} =
        Brando.Forms.create_form(
          %{
            "title" => "Kontakt",
            "key" => "kontakt-#{System.unique_integer([:positive])}",
            "language" => "no",
            "status" => "published",
            "fields" => [%{"key" => "name", "type" => "text", "label" => "Navn"}]
          },
          user
        )

      {:ok, target} = Translations.create_target(Brando.Forms.Form, source.id, :en, user, mark_translate: false)
      {:ok, _} = Brando.Forms.update_form(source.id, %{"retention_days" => 30}, user)
      first = Translations.get_pending_version(Brando.Forms.Form, target.id)

      {view, _html} = live_form(conn, "/admin/config/forms/update/#{target.id}", "form_form")
      await_selector(view, "input[name='translation_review[version_id]'][value='#{first.id}']")

      {:ok, _} = Brando.Forms.update_form(source.id, %{"retention_days" => 90}, user)
      Phoenix.LiveView.send_update(view.pid, BrandoAdmin.Components.Form, id: "form_form")
      await_selector(view, "#translation-panel [data-translation-waiting]")

      push_save(view, "form_form", %{"stay" => true})

      await_selector(view, "input[name='form[retention_days]'][value='90']")
      second = Translations.get_pending_version(Brando.Forms.Form, target.id)
      await_selector(view, "input[name='translation_review[version_id]'][value='#{second.id}']")
      refute waiting?(view)
    end

    def await(fun), do: Brando.EditSessionEditors.await(fun)
  end
end

defmodule BrandoAdmin.TranslationFormTest.SharedStateTest do
  # The tests of TranslationFormTest that share the node's state. Not async:
  # they set the edit session's grace period in the application environment,
  # a module's log level, write
  # groups, which takes the authorization lock, or wait for another editor's
  # presence, whose lookups outlive an async test's sandbox.
  use Brando.LiveCase, async: false

  import BrandoAdmin.TranslationFormTest,
    only: [
      assert_follows_source: 2,
      await: 1,
      drop_block: 1,
      pair: 2,
      source_saved: 1,
      translate: 2,
      load: 1,
      texts: 1,
      change_source: 1,
      open: 2,
      save: 1,
      open_version: 3,
      change_source_again: 2,
      change_year: 2,
      held_version: 1,
      shown_title: 1,
      other_conn: 0,
      first_block_uid: 1,
      stop_session: 1,
      shown_year: 1,
      waiting?: 1,
      save_and_stay: 1,
      focus_field: 2,
      type_title: 2,
      load_session_version: 1
    ]

  alias Brando.Pages.Page
  alias Brando.Repo
  alias Brando.SyncTest
  alias Brando.SyncTest.Article
  alias Brando.TranslationFixtures
  alias Brando.Translations
  alias Brando.Translations.PendingVersion

  @text Brando.EditSessionEditors.text_path()

  setup {BrandoAdmin.TranslationFormTest, :synchronized_article}

  # The blocks the form can't show stay as they were, which the save may
  # do; the forged year is neither the saved nor the pending one, and is
  # the only thing refused.
  test "a forged value it has no input for is still refused", %{conn: conn} = c do
    version = change_source(c)
    {view, _html} = live_form(conn, "/admin/articles/update/#{c.target.id}/no-blocks", "article_form")
    await_selector(view, "input[name='translation_review[version_id]'][value='#{version.id}']")

    Logger.put_module_level(BrandoAdmin.Components.Form, :warning)
    on_exit(fn -> Logger.delete_module_level(BrandoAdmin.Components.Form) end)
    params = %{"article" => %{"title" => "Title", "year" => "1999"}}

    log =
      ExUnit.CaptureLog.capture_log([level: :warning], fn ->
        view |> form("#article_form_form") |> render_submit(params)
        assert_push_event(view, "b:submit", %{})
        view |> form("#article_form_form") |> render_submit(params)
        render(view)
      end)

    assert log =~ ~s(source-controlled content: ["year"])

    saved = load(c.target.id)
    assert saved.title == "Tittel"
    assert saved.year == 2020
  end

  # The form opens an entry in the trash, so a translation there saves, its
  # pending version with it.
  test "a translation in the trash saves", %{conn: conn, current_user: user} do
    put_test_env(Page, translatable: [mode: :synchronized])
    source = Factory.insert(:page, title: "Om oss", uri: "om-oss", language: :no, creator: user)
    {:ok, target} = Translations.create_target(Page, source.id, :en, user)
    {:ok, _} = Brando.Pages.update_page(source.id, %{title: "Om oss, endret"}, user)
    version = Translations.get_pending_version(Page, target.id)
    {:ok, _} = Brando.Pages.delete_page(target.id, user)

    {view, _html} = live_form(conn, "/admin/pages/update/#{target.id}")
    await_selector(view, "input[name='translation_review[version_id]'][value='#{version.id}']")
    view |> form("#page_form_form", %{"page" => %{"title" => "About us"}}) |> render_submit()
    assert_push_event(view, "b:submit", %{})
    view |> form("#page_form_form", %{"page" => %{"title" => "About us"}}) |> render_submit()
    assert_redirect(view)

    {:ok, saved} = Brando.Pages.get_page(%{matches: %{id: target.id}, with_deleted: true})
    assert {saved.title, saved.deleted_at != nil} == {"About us", true}
    assert Repo.get!(PendingVersion, version.id).status == :applied
  end

  # The trash gives a translation's URI a trash form, freeing it for another
  # page. A pending version taken before the trash holds the live URI, one
  # taken in the trash holds the trash form: the save takes the version's
  # content and leaves the URI as the entry has it.
  describe "a translation in the trash" do
    setup %{current_user: user} do
      put_test_env(Page, translatable: [mode: :synchronized, source_controlled_fields: [:css_classes]])
      source = Factory.insert(:page, title: "Om oss", uri: "om-oss", language: :no, creator: user)
      {:ok, target} = Translations.create_target(Page, source.id, :en, user)
      {:ok, _} = Brando.Pages.update_page(source.id, %{title: "Om oss, endret", css_classes: "wide"}, user)
      version = Translations.get_pending_version(Page, target.id)
      {:ok, _} = Brando.Pages.delete_page(target.id, user)

      %{target: Repo.get!(Page, target.id), version: version}
    end

    defp save_page(conn, id) do
      {view, _html} = live_form(conn, "/admin/pages/update/#{id}")
      await_selector(view, "input[name='translation_review[version_id]']")
      view |> form("#page_form_form") |> render_submit()
      assert_push_event(view, "b:submit", %{})
      view |> form("#page_form_form") |> render_submit()
      assert_redirect(view)

      {:ok, saved} = Brando.Pages.get_page(%{matches: %{id: id}, with_deleted: true})
      saved
    end

    test "keeps its trash URI and takes the source's content", %{conn: conn, target: target, version: version} do
      assert target.uri =~ "$$$"

      saved = save_page(conn, target.id)

      assert {saved.uri, saved.css_classes, saved.deleted_at != nil} == {target.uri, "wide", true}
      assert Repo.get!(PendingVersion, version.id).status == :applied
    end

    test "restored, gets its URI back and keeps the source's content", c do
      _ = save_page(c.conn, c.target.id)
      {:ok, restored} = Brando.Authorization.Boundary.restore(c.current_user, Repo.get!(Page, c.target.id))
      assert {restored.uri, restored.css_classes, restored.deleted_at} == {"om-oss", "wide", nil}

      # The title's review is still open, in a version taken in the trash
      assert Translations.get_pending_version(Page, c.target.id)

      saved = save_page(c.conn, c.target.id)
      assert {saved.uri, saved.css_classes, saved.deleted_at} == {"om-oss", "wide", nil}
    end
  end

  # 4. A reconnect within the grace period finds the session, which keeps
  # the version its blocks are built on: the entry fields load it too.
  test "a reconnect within the grace period after a second source save keeps the session's version",
       %{conn: conn} = c do
    put_test_env(Brando.EditSession, grace_period: 30_000)
    on_exit(fn -> stop_session(c) end)

    first = change_source(c)
    view = open_version(conn, c.target.id, first)
    uid = first_block_uid(c)
    Brando.EditSessionEditors.type(view, uid, "Typed paragraph")
    html = render(view)
    main = form_params(html, "#article_form_form")
    block = form_params(html, "#entry_block_form-#{uid}")
    kill_live(view)

    second = change_source_again(c, 2030)
    refute second.id == first.id
    assert Brando.EditSession.whereis(Brando.EditSession.ref(Article, c.target.id, "en"))

    view = open(conn, c.target.id)
    view |> element("#article_form_form") |> render_change(main)
    view |> element("#entry_block_form-#{uid}") |> render_change(Map.put(block, "_target", @text))
    await_selector(view, "input[name='translation_review[version_id]'][value='#{first.id}']")
    assert shown_year(view) == "2024"
    assert Brando.EditSessionEditors.shown_text(view, uid) == "Typed paragraph"
    assert waiting?(view)

    save_and_stay(view)
    await_selector(view, "input[name='article[year]'][value='2030']")
    saved = load(c.target.id)
    assert {saved.year, hd(texts(saved))} == {2024, "Typed paragraph"}
    # A form that is still open when its session ends begins another
    kill_live(view)
  end

  # Translate with AI reads the work of the version the form holds, and
  # refuses while the database has a newer one: a form behind starts no
  # run. Once its button loads the session's version, the run fills.
  test "translate with AI started while behind starts after the button loads the version", %{conn: conn} = c do
    Brando.AIStub.configure()

    Brando.AIStub.reply(fn prompt ->
      [json] = Regex.run(~r/\{"items":.*\}/s, prompt)
      json |> Jason.decode!() |> Map.fetch!("items") |> Map.new(&{&1["n"], "EN " <> &1["source"]}) |> Jason.encode!()
    end)

    first = change_source(c)
    view = open_version(conn, c.target.id, first)
    {other_user, other_conn} = other_conn()
    other = open_version(other_conn, c.target.id, first)
    focus_field(other, "title")

    change_source_again(c, 2030)
    save_and_stay(view)
    await_selector(view, "input[name='article[year]'][value='2030']")
    await_selector(other, "#translation-panel [data-translation-behind]")
    type_title(other, "Typed title")

    Brando.endpoint().subscribe("user:#{other_user.id}")
    other |> element("#translation-panel [data-testid=translation-ai-all]") |> render_click()
    render_async(other)
    refute has_element?(other, "#translation-panel [data-ai-status]")
    refute has_element?(other, "#translation-panel [data-ai='filled']")
    # it says to load the newer changes, not to save first: the save is refused
    assert_receive %Phoenix.Socket.Broadcast{event: "toast", payload: %{payload: told}}
    refute told == Gettext.gettext(Brando.Gettext, "The source changed. Save the translation, then translate with AI.")

    load_session_version(other)
    third = Translations.get_pending_version(Article, c.target.id)
    await_selector(other, "input[name='translation_review[version_id]'][value='#{third.id}']")

    other |> element("#translation-panel [data-testid=translation-ai-all]") |> render_click()
    render_async(other, 5_000)
    await_selector(other, "#translation-panel [data-ai='filled']")
    save(other)
  end

  test "creating a translation needs permission to create entries", %{current_user: user} = c do
    put_test_env(:authorization_mode, :groups)
    {:ok, _} = Brando.Authorization.Migration.run()
    alias Brando.Authorization.{Catalog, Groups, Scope}
    editor = Factory.insert(:random_user, role: :user, config: %Brando.Users.UserConfig{})
    scope = Scope.standalone(user)

    {:ok, group} =
      Groups.create(scope, %{name: "Article editors"}, [
        Catalog.get(:access, :backend).key,
        Catalog.get(:read, Article).key,
        Catalog.get(:update, Article).key
      ])

    {:ok, :ok} = Groups.add_member(scope, group.id, editor.id)
    {:ok, entry} = SyncTest.create_article(%{title: "Alene", slug: "alene", language: "no", status: "draft"}, user)

    view = open(log_in_user(build_conn(), editor), entry.id)
    refute has_element?(view, ".translation-create")

    # A forged event is refused as well.
    [cid] = view |> render() |> Floki.parse_document!() |> Floki.attribute("#article_title", "phx-target")
    view |> with_target("[data-phx-component='#{cid}']") |> render_click("create_translation", %{"language" => "en"})
    assert Translations.get_member(Article, entry.id) == nil
    _ = c
  end

  # 1. A presence update reads the newer version and leaves it waiting:
  # the entry fields keep the version the block fields hold, and the
  # editor's typing in both.
  test "a newer version waits while the form holds unsaved block work", %{conn: conn} = c do
    first = change_source(c)
    view = open_version(conn, c.target.id, first)
    uid = first_block_uid(c)
    Brando.EditSessionEditors.type(view, uid, "Typed paragraph")
    type_title(view, "Typed title")

    second = change_source_again(c, 2030)
    refute second.id == first.id

    {other, other_conn} = other_conn()
    _other = open(other_conn, c.target.id)
    await_selector(view, "[data-presence-user-id='#{other.id}']")
    await_selector(view, "#translation-panel [data-translation-waiting]")
    # On main the update scheduled a load 100 ms later
    # (`schedule_translation_apply/1`); what is asserted is that none comes.
    Process.sleep(250)

    assert held_version(view) == to_string(first.id)
    assert {shown_year(view), shown_title(view)} == {"2024", "Typed title"}
    assert Brando.EditSessionEditors.shown_text(view, uid) == "Typed paragraph"

    save_and_stay(view)

    # the save wrote the version the form held, then the form loads the newer one
    await_selector(view, "input[name='article[year]'][value='2030']")
    saved = load(c.target.id)
    assert {saved.year, saved.title, hd(texts(saved))} == {2024, "Typed title", "Typed paragraph"}
    refute waiting?(view)
  end

  # 8. No block fields, no session: the form decides alone, at mount and
  # after its save.
  test "a form without block fields keeps its version across a presence update", %{conn: conn} = c do
    first = change_year(c, 2024)
    {view, _html} = live_form(conn, "/admin/articles/update/#{c.target.id}/no-blocks", "article_form")
    await_selector(view, "input[name='translation_review[version_id]'][value='#{first.id}']")

    change_year(c, 2030)
    {other, other_conn} = other_conn()
    {_other, _} = live_form(other_conn, "/admin/articles/update/#{c.target.id}/no-blocks", "article_form")
    await_selector(view, "[data-presence-user-id='#{other.id}']")
    await_selector(view, "#translation-panel [data-translation-waiting]")
    Process.sleep(250)

    assert held_version(view) == to_string(first.id)
  end

  # 2. The session ended while the editor was away: the reconnected form
  # loads the version over the typing that comes back with the page, and the
  # block fields take it whatever they hold (no `joined_with_work?`).
  test "a reconnect after the session ended, with block typing that comes back, saves the version's structure",
       %{conn: conn} = c do
    c = pair(c, &TranslationFixtures.add_block(&1, c.module, c.current_user, "Andre avsnitt", 1))
    translate(c.target, ["First paragraph", "Second paragraph"])

    [dropped, _second] = load(c.source.id).entry_blocks
    drop_block(dropped)
    TranslationFixtures.add_block(c.source, c.module, c.current_user, "Nytt avsnitt", 2)
    version = source_saved(c)

    [_, %{block: %{uid: uid}}] = load(c.target.id).entry_blocks
    view = open_version(conn, c.target.id, version)
    Brando.EditSessionEditors.type(view, uid, "Typed paragraph")
    html = render(view)
    Brando.Test.EditSessionFlushes.flush_all()
    kill_live(view)

    put_test_env(:translation_apply_gate, self())
    view = open(conn, c.target.id)
    pid = view.pid
    assert_receive {:translation_apply, ^pid, update}

    refute has_element?(view, "input[name='translation_review[version_id]']")
    page_returns(view, html, "article_form", [typed_in_block(html, uid, "blocks", @text, "Typed paragraph, on")])

    Phoenix.LiveView.send_update(view.pid, BrandoAdmin.Components.Form, update)
    await_selector(view, "input[name='translation_review[version_id]'][value='#{version.id}']")
    await(fn -> Brando.EditSessionEditors.shown_text(view, uid) == "Typed paragraph, on" end)
    save(view)

    saved = assert_follows_source(c, version)
    assert texts(saved) == ["Typed paragraph, on", "Nytt avsnitt"]
  end
end
