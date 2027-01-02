defmodule BrandoAdmin.TranslationFormTest do
  # The editor side of synchronized translations: a translation opens with its
  # pending version in the form, lists its work, and the save resolves only
  # what the editor reviewed.
  # Grouped, one at a time: a test runs the groups migration, which takes the
  # authorization lock (`Brando.Authorization.Groups.lock!/0`), held until the
  # test ends.
  use Brando.LiveCase, async: true, group: :shared_locks

  alias Brando.Content.Block
  alias Brando.EditSession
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
    test "a source change during editing is in the form at once, which says where, #{mode}", %{conn: conn} = c do
      change_source(c)
      view = open(conn, c.target.id)
      await_selector(view, "input[name='article[year]'][value='2024']")
      refute has_element?(view, "[data-testid=source-changes]")

      {:ok, _} = SyncTest.update_article(c.source.id, %{year: 2030}, c.current_user)
      await_selector(view, "input[name='article[year]'][value='2030']")
      assert view |> element("[data-testid=source-changes] a") |> render() =~ "Year"

      save_and_stay(view)
      await(fn -> not has_element?(view, "[data-testid=source-changes]") end)
      assert load(c.target.id).year == 2030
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

    # It goes under their hands. Their work after a colleague's save is in another draft
    # than before it, which is as much their own.
    for saved? <- [false, true] do
      @tag saved: saved?
      test "who was writing in it is told so there, once, a colleague's save before: #{saved?}", %{conn: conn} = c do
        uid = first_block_uid(c)
        view = open(conn, c.target.id)
        Brando.EditSessionEditors.type(view, uid, "<p>Translated by hand</p>")

        if c.saved do
          {_user, conn} = other_conn()
          colleague = open(conn, c.target.id)
          await(fn -> Brando.EditSessionEditors.shown_text(colleague, uid) =~ "by hand" end)
          save_and_stay(colleague)
          await(fn -> texts(load(c.target.id)) == ["<p>Translated by hand</p>"] end)
          Brando.EditSessionEditors.type(view, uid, "<p>Translated again</p>")
        end

        page = settle(view)
        Brando.endpoint().subscribe("user:#{c.current_user.id}")
        [join] = load(c.source.id).entry_blocks
        drop_block(join)
        change_year(c, 2030)
        notice = "[data-testid=taken-out]"
        text = "The block you were writing in was removed from the original"
        await(fn -> has_element?(view, notice, text) and has_element?(view, "#{notice} button", "Have a look") end)
        refute has_element?(view, "#{notice} button", "Put it back")
        refute has_element?(view, "[data-testid=draft-notice]")

        # With the last letters, which were on their way as it went
        path = ~w(entry_block block refs 0 data data text)
        typed = typed_in_block(page, uid, "blocks", path, "<p>Translated, to the last letter</p>")
        hand_typing(view, "article_form", [typed])
        settle(view)
        refute has_element?(view, "[data-testid=draft-notice]")
        view |> element("#{notice} button", "Have a look") |> render_click()
        assert view |> element("[data-testid=draft-panel]") |> render() =~ "to the last letter"
        refute_received %Phoenix.Socket.Broadcast{event: "toast"}

        kill_live(view)
        view = open(conn, c.target.id)

        notices = fn ->
          view |> render() |> Floki.parse_document!() |> Floki.find("#{notice}, [data-testid=draft-notice]")
        end

        await(fn -> notices.() != [] end)
        settle(view)
        assert [_] = notices.()

        if c.saved do
          view |> element("#{notice} button", "Discard") |> render_click()
          assert notices.() == []
        end
      end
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

    # A translation has each of its source's blocks once, and nobody can take one out of it
    test "what a working copy brings back stays its own when the entry gets the source's again", %{conn: conn} = c do
      c =
        pair(c, fn source ->
          TranslationFixtures.add_block(source, c.module, c.current_user, "Andre avsnitt", 1)
          add_container(c, source, ["Første barn"], 2)
        end)

      %{entry_blocks: [_ | gone]} = translation = load(c.target.id)
      {:ok, %{revision: number}} = Brando.Revisions.create_revision(translation, c.current_user, false)
      Enum.each(gone, &drop_block/1)
      # The source has a second child by now
      [_, _, %{block: box}] = load(c.source.id).entry_blocks
      add_child(c, box, "Andre barn", 1)
      resync(c)

      address = copy_address(c, number)
      {copy, _html} = live_form(conn, address, "article_form")
      [_, own, container] = shown = shown_uids(copy)
      Brando.EditSessionEditors.type(copy, own, "Second paragraph")
      # It comes from its draft
      end_session(copy)
      {copy, _html} = live_form(conn, address, "article_form")
      assert shown_uids(copy) == shown

      {_other, other_conn} = other_conn()
      other_conn |> open(c.target.id) |> save_and_stay()
      assert [_, second, _] = anew = Enum.map(load(c.target.id).entry_blocks, & &1.block.uid)
      assert second != own
      settle(copy)
      assert shown_uids(copy) == shown
      save(copy)

      saved = load(c.target.id)
      assert [_, ^own, ^container] = Enum.map(saved.entry_blocks, & &1.block.uid)
      assert {block_ids(saved), length(anew)} == {block_ids(load(c.source.id)), 3}
      assert child_texts(saved) == ["Første barn", "Andre barn"]
      assert Enum.at(texts(%{entry_blocks: Enum.take(saved.entry_blocks, 2)}), 1) == "Second paragraph"

      # And it is a translation still
      change_year(c, 2031)
      version = Translations.get_pending_version(Article, c.target.id)
      assert version |> Translations.pending_content(saved) |> block_ids() == block_ids(saved)
    end

    # Only the child with somebody's work in it comes back, in a shell of its container
    for closed? <- [false, true] do
      @tag closed?: closed?
      test "a container that comes back in a working copy has what the stored one has beside (closed: #{closed?})",
           %{conn: conn} = c do
        c = pair(c, &add_container(c, &1, ["Første barn", "Andre barn", "Tredje barn"]))
        %{entry_blocks: [_, %{block: %{children: [_, second, _]}} = container]} = translation = load(c.target.id)
        {:ok, %{revision: number}} = Brando.Revisions.create_revision(translation, c.current_user, false)
        address = copy_address(c, number)
        {copy, _html} = live_form(conn, address, "article_form")
        type_in_child(copy, second.uid, "Second child")
        if c.closed?, do: end_session(copy)

        drop_block(container)
        c.target.id |> load() |> Brando.EditSession.sync_saved()
        if not c.closed?, do: settle(copy)
        resync(c)
        {_other, other_conn} = other_conn()
        bob = open(other_conn, c.target.id)
        save_and_stay(bob)
        assert [_, %{block: %{children: [first, _, third]}}] = load(c.target.id).entry_blocks
        type_in_child(bob, first.uid, "First child")
        type_in_child(bob, third.uid, "Third child")
        save_and_stay(bob)
        copy = if c.closed?, do: conn |> live_form(address, "article_form") |> elem(0), else: copy
        settle(copy)
        shown = copy |> render() |> form_params("#child_block_form-#{first.uid}")
        assert get_in(shown, ~w(child_block refs 0 data data text)) == "First child"
        save(copy)

        saved = load(c.target.id)
        assert child_texts(saved) == ["First child", "Second child", "Third child"]
        assert block_ids(saved) == block_ids(translation)
      end
    end

    test "two working copies that bring one block back and are saved at once have it once", %{conn: conn} = c do
      c = pair(c, &TranslationFixtures.add_block(&1, c.module, c.current_user, "Andre avsnitt", 1))
      %{entry_blocks: [_, second]} = translation = load(c.target.id)
      {:ok, %{revision: number}} = Brando.Revisions.create_revision(translation, c.current_user, false)
      drop_block(second)
      {other, other_conn} = other_conn()
      @endpoint.subscribe("user:#{other.id}")

      [ann, bob] =
        for {conn, text} <- [{conn, "Ann's"}, {other_conn, "Bob's"}] do
          {copy, _html} = live_form(conn, copy_address(c, number), "article_form")
          [_, own] = shown_uids(copy)
          Brando.EditSessionEditors.type(copy, own, text)
          push_save(copy, "article_form", %{"stay" => true})
          assert_push_event(copy, "b:submit", %{token: token})
          {copy, token}
        end

      # Bob's page writes before it hears of Ann's save
      {bob, token} = bob
      form = bob |> render() |> form_params("#article_form_form") |> Plug.Conn.Query.encode()
      cid = cid_of(bob, "#article_form-el")
      value = %{"form" => form, "token" => token}
      payload = %{"type" => "hook", "event" => "save_form", "value" => value, "cid" => cid}
      :sys.suspend(bob.pid)
      send(bob.pid, %Phoenix.Socket.Message{topic: "lv:" <> bob.id, event: "event", payload: payload})
      {ann, token} = ann
      push_save(ann, "article_form", %{"token" => token})
      settle(ann)
      :sys.resume(bob.pid)
      assert_receive %Phoenix.Socket.Broadcast{event: "toast", payload: %{payload: "Another change" <> _}}
      assert texts(load(c.target.id)) == ["Første avsnitt", "Ann's"]

      save_and_stay(bob)
      saved = load(c.target.id)
      assert {texts(saved), block_ids(saved)} == {["Første avsnitt", "Bob's"], block_ids(translation)}
    end

    defp copy_address(c, number),
      do: "/admin/articles/update/#{c.target.id}?revision=#{number}&copy=#{Ecto.UUID.generate()}"

    defp end_session(copy) do
      %{private_session: name} = Brando.TransformerForms.form_assigns(copy, "article_form")
      session = Article |> EditSession.ref(name) |> EditSession.whereis()
      EditSession.flush(session)
      kill_live(copy)
      ended = Process.monitor(session)
      Process.exit(session, :kill)
      assert_receive {:DOWN, ^ended, _, _, _}
    end

    defp resync(c) do
      %{id: member, group_id: group} = Translations.get_member(Article, c.target.id)
      {:ok, _} = Translations.resync_target(group, member)
    end

    defp type_in_child(view, uid, text) do
      form = "#child_block_form-#{uid}"
      path = ~w(child_block refs 0 data data text)
      params = view |> render() |> form_params(form) |> put_in(path, text) |> Map.put("_target", path)
      view |> element(form) |> render_change(params)
      settle(view)
    end

    # Its translations know a block by its name
    test "a block of the source that is put back is the one it is translated from", %{conn: conn} = c do
      c = pair(c, &TranslationFixtures.add_block(&1, c.module, c.current_user, "Andre avsnitt", 1))
      translate(c.target, ["First paragraph", "Second paragraph"])
      view = open(conn, c.source.id)
      [_first, second] = load(c.source.id).entry_blocks
      Brando.EditSessionEditors.type(view, second.block.uid, "Andre avsnitt, rettet")

      # Somebody saves a working copy that lacks it, say
      drop_block(second)
      c.source.id |> load() |> Brando.EditSession.sync_saved()
      settle(view)
      assert [first] = shown_uids(view)
      view |> element("[data-testid=taken-out] button", "Put it back") |> render_click()
      assert [^first, _again] = shown_uids(view)
      save_and_stay(view)

      assert texts(load(c.source.id)) == ["Første avsnitt", "Andre avsnitt, rettet"]
      version = Translations.get_pending_version(Article, c.target.id)

      assert version |> Translations.pending_content(load(c.target.id)) |> texts() == [
               "First paragraph",
               "Second paragraph"
             ]
    end

    defp shown_uids(view) do
      for "entry_block_form-" <> uid <- view |> render() |> Floki.parse_document!() |> Floki.attribute("form", "id"),
          do: uid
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
  # (the shared edit session) have the pending version there is, beneath what
  # editors have unsaved.
  describe "the pending version in the form and its block fields" do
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
      if pid = Brando.EditSession.whereis(Brando.EditSession.ref(Article, c.target.id)),
        do: DynamicSupervisor.terminate_child(Brando.EditSession.Supervisor, pid)
    end

    # The source adds another block and changes the year again.
    def change_source_again(c, year) do
      TranslationFixtures.add_block(c.source, c.module, c.current_user, "Tredje avsnitt", 2)
      change_year(c, year)
    end

    test "a second editor opening after a second source save has what the first one has by then", %{conn: conn} = c do
      view = open_version(conn, c.target.id, change_source(c))
      uid = first_block_uid(c)
      Brando.EditSessionEditors.type(view, uid, "Typed paragraph")
      second = change_source_again(c, 2030)

      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, second)
      for form <- [view, other], do: await(fn -> {held_version(form), shown_year(form)} == {"#{second.id}", "2030"} end)
      assert Brando.EditSessionEditors.shown_text(other, uid) == "Typed paragraph"

      save(other)
      saved = assert_follows_source(c, second)
      assert {saved.year, hd(texts(saved))} == {2030, "Typed paragraph"}
    end

    # A gallery of two pictures, each with a text, which the translation has as it is
    defp with_gallery(%{conn: conn, current_user: user} = c) do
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
      images
    end

    defp gallery(c), do: Enum.find(load(c.id).entry_blocks, &(hd(&1.block.refs).name == "photos")).block

    defp type_title_of(view, image, uid, title) do
      await_selector(view, "#block-#{uid} .gallery-object")
      captions = ~w(entry_block block refs 0 data data gallery_object_overrides)
      image = to_string(image)
      posted = view |> render() |> form_params("#entry_block_form-#{uid}") |> get_in(captions)
      [caption] = for {name, %{"object_id" => ^image}} <- posted, do: name
      Brando.EditSessionEditors.set(view, uid, captions ++ [caption, "title"], title)
    end

    # The pictures and texts are from before they had names
    defp forget_names do
      Repo.update_all(GalleryObject, set: [uid: nil])

      BrandoIntegration.Repo.query!("""
      UPDATE content_refs SET data = jsonb_set(data, '{data,gallery_object_overrides}',
        (SELECT jsonb_agg(text - 'uid') FROM jsonb_array_elements(data->'data'->'gallery_object_overrides') text))
      WHERE block_id IS NOT NULL AND name = 'photos'
      """)
    end

    test "a picture's text from before they had names that is typed over is saved", %{conn: conn} = c do
      images = with_gallery(c)
      forget_names()

      view = open_version(conn, c.target.id, change_source_again(c, 2030))
      type_title_of(view, List.last(images), gallery(c.target).uid, "Coast")
      save(view)

      assert [%{data: %{data: %{gallery_object_overrides: texts}}}] = gallery(c.target).refs
      assert Enum.map(texts, &{&1.object_id, &1.title}) == Enum.zip(Enum.map(images, &to_string/1), ["Kyst", "Coast"])
    end

    test "one that nobody has typed in is to translate after a save", %{conn: conn} = c do
      [image, _] = with_gallery(c)
      forget_names()
      conn |> open_version(c.target.id, change_source_again(c, 2030)) |> save()
      assert load(c.target.id).year == 2030
      path = "entry_blocks/#{gallery(c.source).uid}/refs/photos/gallery/image:#{image}/title"
      assert work(c, path) == {:translate, nil}
    end

    # What names them in a block is whatever somebody has called a parameter, and an entry
    test "a translation with texts in an HTML block's parameters and about a related entry on its list is saved",
         %{conn: conn, current_user: user} = c do
      params = [%{"key" => "ingress_77", "label" => "Ingress", "type" => "text"}]
      html = %{"text" => "<b>{{ ingress_77 }}</b>", "params" => params, "values" => %{"ingress_77" => "Ingress"}}
      embed = %{"type" => "html", "data" => html}
      refs = [Fixtures.ref("embed", embed)]

      picks = [
        datasource: true,
        datasource_module: inspect(Article),
        datasource_type: :selection,
        datasource_query: "picked"
      ]

      module = Fixtures.module!(user, "Embed", "{% ref refs.embed %}", [refs: refs] ++ picks)
      page = Factory.insert(:page, creator: user, title: "Related", uri: "related", language: :en)
      {:ok, identifier} = Brando.Content.create_identifier(Brando.Pages.Page, page)
      metas = %{"Brando.Pages.Page_#{page.id}" => %{"note" => "Merknad"}}

      c = with_quotes(c, [], [])
      ref = %{"uid" => Brando.Utils.generate_uid(), "name" => "embed", "data" => embed}
      picked = [%{"identifier_id" => identifier.id, "sequence" => 0}]
      join = add_block(c, c.source, %{"module_id" => module.id, "refs" => [ref], "block_identifiers" => picked}, 1)
      block = Repo.get!(Block, join.block_id)
      block |> Ecto.Changeset.change(identifier_metas: metas) |> Repo.update!()
      view = open_version(conn, c.target.id, change_year(c, 2024))

      path = ~w(entry_block block refs 0 data data values ingress_77)
      Brando.EditSessionEditors.set(view, shown_uid(c, %{block: block}), path, "Lead")
      save_and_stay(view)
      assert load(c.target.id).year == 2024
      assert [_, %{block: %{refs: [ref], identifier_metas: ^metas}}] = load(c.target.id).entry_blocks
      assert ref.data.data.values == %{"ingress_77" => "Lead"}
      assert work(c, "entry_blocks/#{block.uid}/refs/embed/values/ingress_77") == nil
      assert work(c, "entry_blocks/#{block.uid}/identifier_metas/Brando.Pages.Page_#{page.id}/note") == {:translate, nil}
    end

    # Nobody has typed it here, so it is in no block's form as an edit
    test "a save that refuses a block of the source's says why in it", %{conn: conn, current_user: user} = c do
      options = for value <- ~w(half full), do: %{"label" => value, "value" => value}
      size = %{"type" => "select", "key" => "size", "label" => "Size", "value" => "half", "options" => options}
      module = Fixtures.module!(user, "Sized", "{{ size }}", vars: [size])
      join = add_block(c, c.source, %{"module_id" => module.id, "vars" => [Map.put(size, "sequence", 0)]}, 1)
      [var] = Repo.preload(Repo.get!(Block, join.block_id), :vars).vars
      var |> Ecto.Changeset.change(value: "gone") |> Repo.update!()

      view = open_version(conn, c.target.id, change_year(c, 2024))
      error = "form#entry_block_form-#{shown_uid(c, %{block: Repo.get!(Block, join.block_id)})} .field-error"
      refute has_element?(view, error)
      save_and_stay(view)
      assert_push_event(view, "b:scroll_to_first_error", %{}, 5_000)
      await_selector(view, error)
      assert load(c.target.id).year == 2020
    end

    test "a picture's text from before the source changed it is still to be reviewed when it is saved",
         %{conn: conn} = c do
      [_, image] = with_gallery(c)
      view = open_version(conn, c.target.id, Translations.get_pending_version(Article, c.target.id))
      type_title_of(view, image, gallery(c.target).uid, "Coast")

      [%{data: %{data: data} = wrapper} = ref] = gallery(c.source).refs
      texts = List.update_at(data.gallery_object_overrides, 1, &%{&1 | title: "Kysten"})
      ref |> Ecto.Changeset.change(data: %{wrapper | data: %{data | gallery_object_overrides: texts}}) |> Repo.update!()
      change_year(c, 2030)
      await(fn -> shown_year(view) == "2030" end)

      save_and_stay(view)
      await(fn -> load(c.target.id).year == 2030 end)
      %{work_items: items} = Translations.get_pending_version(Article, c.target.id)
      title = for item <- items, item.path =~ ~r{/gallery/image:#{image}(@.*)?/title$}, do: {item.kind, item.resolved_at}
      assert title == [{:review, nil}]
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
      session = Brando.EditSession.whereis(Brando.EditSession.ref(Article, c.target.id))
      Brando.EditSession.Data.state(:sys.get_state(session).data, :blocks).order
    end

    # The form that is open has what was written too, under the version there is since
    test "what is written elsewhere is in the forms, and no version brings the older values back", %{conn: conn} = c do
      view = open_version(conn, c.target.id, change_source(c))
      uid = first_block_uid(c)
      Brando.EditSessionEditors.type(view, uid, "Typed paragraph")

      {:ok, _} = SyncTest.update_article(c.target.id, %{slug: "written-elsewhere"}, c.current_user)
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, Translations.get_pending_version(Article, c.target.id))
      for form <- [view, other], do: await_selector(form, "input[name='article[slug]'][value='written-elsewhere']")
      for form <- [view, other], do: assert(shown_year(form) == "2024")
      assert Brando.EditSessionEditors.shown_text(other, uid) == "Typed paragraph"

      save(other)
      saved = load(c.target.id)
      assert {saved.slug, saved.year, hd(texts(saved))} == {"written-elsewhere", 2024, "Typed paragraph"}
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
      other = open_version(other_conn, c.target.id, Translations.get_pending_version(Article, c.target.id))
      save(other)
      assert load(c.target.id).status == :published
    end

    # Both forms, and what one of them has saved of it
    test "each new version is in every open form at once, and either of them saves it", %{conn: conn} = c do
      view = open_version(conn, c.target.id, change_source(c))
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, Translations.get_pending_version(Article, c.target.id))

      change_source_again(c, 2030)
      for form <- [view, other], do: await(fn -> {shown_year(form), length(shown_blocks(form))} == {"2030", 3} end)
      save_and_stay(view)
      await(fn -> held_version(other) == to_string(Translations.get_pending_version(Article, c.target.id).id) end)

      last = change_year(c, 2031)
      for form <- [view, other], do: await(fn -> shown_year(form) == "2031" end)
      save(other)
      assert assert_follows_source(c, last).year == 2031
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

    # Before the version came, and after it, in a field and in a block
    test "what an editor has typed stays when a new version comes, and is saved with it", %{conn: conn} = c do
      view = open_version(conn, c.target.id, change_source(c))
      uid = first_block_uid(c)
      focus_field(view, "title")
      type_title(view, "Typed title")
      Brando.EditSessionEditors.type(view, uid, "Typed paragraph")

      second = change_source_again(c, 2030)
      await(fn -> shown_year(view) == "2030" end)
      assert {shown_title(view), Brando.EditSessionEditors.shown_text(view, uid)} == {"Typed title", "Typed paragraph"}
      type_field(view, "subtitle", "Typed subtitle")

      save_and_stay(view)
      await(fn -> Repo.get!(PendingVersion, second.id).status == :applied end)
      saved = assert_follows_source(c, second)
      assert {saved.year, saved.title, saved.subtitle} == {2030, "Typed title", "Typed subtitle"}
      assert hd(texts(saved)) == "Typed paragraph"
    end

    # The source is in the review too, as another language of the entry
    test "a reviewed submit is refused when the source has changed since, and the form has that for the next save",
         %{conn: conn} = c do
      c = with_quotes(c, ["En"])
      view = open(conn, c.target.id)
      {_other, other_conn} = other_conn()
      other = open(other_conn, c.target.id)
      type_title(view, "Typed title")
      type_quote(view, 0, "One")
      Brando.EditSessionEditors.type(other, first_block_uid(c), "Typed by other")
      await(fn -> Brando.EditSessionEditors.shown_text(view, first_block_uid(c)) == "Typed by other" end)
      view |> element("button[phx-click*='review_entry']") |> render_click()
      accept = "#article_form-impact [phx-value-mode=push_submit]"
      await_selector(view, accept)
      view |> element(accept) |> render_click()
      assert_push_event(view, "b:submit", %{token: token})
      submit_review(view, token)
      assert_push_event(view, "b:submit", %{token: continuation})

      change_year(c, 2030)
      submit_review(view, continuation)
      # The blocks are collected again, on the new version
      assert_push_event(view, "b:submit", %{token: token})
      submit_review(view, token)
      assert_push_event(view, "b:alert", %{type: "error"})
      await(fn -> shown_year(view) == "2030" end)

      save_and_stay(view)
      await(fn -> load(c.target.id).year == 2030 end)
      saved = load(c.target.id)
      assert {saved.title, hd(saved.quotes).text, hd(texts(saved))} == {"Typed title", "One", "Typed by other"}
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

    defp with_quotes(c, texts, opts \\ [mark_translate: false]) do
      quotes = for text <- texts, do: %{text: text}
      attrs = %{title: "Sitater", slug: "sitater", language: "no", status: "published", year: 2020, quotes: quotes}
      {:ok, source} = SyncTest.create_article(attrs, c.current_user)
      TranslationFixtures.add_block(source, c.module, c.current_user, "Første avsnitt", 0)
      {:ok, target} = Translations.create_target(Article, source.id, :en, c.current_user, opts)
      %{c | source: source, target: target}
    end

    # The copy has the quote as it is stored. Nobody has translated it, so it follows the source.
    test "a quote that a saved copy takes back is the source's, where nobody has translated it", %{conn: conn} = c do
      c = with_quotes(c, ["En"], [])
      {:ok, %{revision: number}} = Brando.Revisions.create_revision(load(c.target.id), c.current_user, false)
      [%{id: id}] = load(c.source.id).quotes
      {:ok, _} = SyncTest.update_article(c.source.id, %{quotes: [%{id: id, text: "Ett"}]}, c.current_user)
      version = Translations.get_pending_version(Article, c.target.id)
      view = open_version(conn, c.target.id, version)
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, version)
      assert shown_quotes(other) == ["Ett"]

      type_quote(view, 0, "One")
      await(fn -> shown_quotes(other) == ["One"] end)
      copy = open_revision(view, number)
      save_and_stay(copy)
      await(fn -> shown_quotes(other) == ["Ett"] end)
    end

    defp add_source_quote(c, text) do
      source = load(c.source.id)
      quotes = Enum.map(source.quotes, &%{id: &1.id, text: &1.text}) ++ [%{text: text}]
      {:ok, _} = SyncTest.update_article(c.source.id, %{quotes: quotes}, c.current_user)
    end

    # The source's new quote is another row in every version. What is typed in it stays in it.
    test "what is typed in the quotes stays when new versions come, in the source's new one too", %{conn: conn} = c do
      c = with_quotes(c, ["En", "To"])
      view = open_version(conn, c.target.id, change_source(c))
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, Translations.get_pending_version(Article, c.target.id))
      type_quote(other, 0, "One by other")
      type_quote(view, 1, "Two by view")

      add_source_quote(c, "Tre")
      for form <- [view, other], do: await(fn -> shown_quotes(form) == ["One by other", "Two by view", "Tre"] end)
      type_quote(other, 2, "Three by other")
      change_year(c, 2030)
      for form <- [view, other], do: await(fn -> shown_year(form) == "2030" end)

      for form <- [view, other],
          do: await(fn -> shown_quotes(form) == ["One by other", "Two by view", "Three by other"] end)

      save(other)
      assert Enum.map(load(c.target.id).quotes, & &1.text) == ["One by other", "Two by view", "Three by other"]
    end

    # A version's rows are named as they are in the source
    test "the new rows of two lists keep their own notes and uploads once they are saved", %{conn: conn} = c do
      %{current_user: user} = c
      rows = %{items: [%{label: "Ny rad"}], quotes: [%{text: "Nytt sitat"}]}
      c.source.id |> load() |> Article.changeset(rows, user) |> Repo.update!()
      view = open_version(conn, c.target.id, change_source(c))
      article = quote_params(view)["article"]
      [item_key, quote_key] = for list <- ["items", "quotes"], %{"_key" => key} <- FormRows.rows(article, list), do: key

      [on_item, on_quote] =
        for path <- ["items.#{item_key}.label", "quotes.#{quote_key}.text"] do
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
        "row_key" => item_key,
        "expected_asset_id" => "none"
      }

      send(view.pid, {:asset_ready, upload, image})
      save_and_stay(view)
      assert [%{cover_id: cover_id}] = load(c.target.id).items
      assert cover_id == image.id
    end

    defp remove_quote(view, place),
      do: control_quotes(view, FormRows.remove(quote_params(view), ["article", "quotes"], place))

    defp move_quotes(view, order),
      do: control_quotes(view, FormRows.reorder(quote_params(view), ["article", "quotes"], order))

    defp control_quotes(view, event) do
      form = with_target(view, cid_of(view, "#article_form-el"))
      render_hook(form, "validate", with_operation(event, view))
    end

    test "the quotes that editors add, remove and move stay when a new version comes", %{conn: conn} = c do
      c = with_quotes(c, ["En", "To", "Tre"])
      view = open_version(conn, c.target.id, change_source(c))
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, Translations.get_pending_version(Article, c.target.id))

      remove_quote(other, 1)
      await(fn -> shown_quotes(view) == ["En", "Tre"] end)
      move_quotes(view, [1, 0])
      await(fn -> shown_quotes(other) == ["Tre", "En"] end)
      other |> element("#article_quotes-table .add-entry-button") |> render_click()
      type_quote(other, 2, "Four by other")

      change_year(c, 2030)
      for form <- [view, other], do: await(fn -> shown_year(form) == "2030" end)
      for form <- [view, other], do: await(fn -> shown_quotes(form) == ["Tre", "En", "Four by other"] end)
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

    # The title this form gets is the colleague's: it stays in the form, does not ship back
    # as this editor's, and is what this editor's save stores.
    test "a value another editor typed stays when a new version comes, and is not shipped back", %{conn: conn} = c do
      view = open_version(conn, c.target.id, change_source(c))
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, Translations.get_pending_version(Article, c.target.id))
      type_and_leave(view, "title", "Title from the first")
      await_selector(other, "input[name='article[title]'][value='Title from the first']")

      change_source_again(c, 2030)
      await(fn -> {shown_title(other), shown_year(other)} == {"Title from the first", "2030"} end)
      click_through(other, "slug")
      render(view)
      assert shown_title(view) == "Title from the first"

      save(other)
      assert load(c.target.id).title == "Title from the first"
    end

    test "a new version keeps the peer's shared text on it", %{conn: conn} = c do
      Brando.Test.Support.put_test_env(:collaborative_text, true)
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      {_, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, first)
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

      change_source_again(c, 2030)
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

    # Nothing of it has been translated, so the source's text is the version's
    defp untranslated(c) do
      attrs = %{title: "Ny kilde", slug: "ny-kilde", language: "no", status: "published", year: 2020}
      {:ok, source} = SyncTest.create_article(attrs, c.current_user)
      TranslationFixtures.add_block(source, c.module, c.current_user, "Avsnitt", 0)
      {:ok, target} = Translations.create_target(Article, source.id, :en, c.current_user)
      %{c | source: source, target: target}
    end

    defp rename_source(c, title, year),
      do: {:ok, _} = SyncTest.update_article(c.source.id, %{title: title, year: year}, c.current_user)

    # The title is what it was under the cursor, and so is a text in a block
    test "what is typed in an input that has the source's earlier text is to review", %{conn: conn} = c do
      c = untranslated(c)
      view = open_version(conn, c.target.id, Translations.get_pending_version(Article, c.target.id))
      [%{block: block}] = load(c.source.id).entry_blocks
      uid = shown_uid(c, %{block: block})
      path = "entry_blocks/#{block.uid}/refs/body/text"
      focus_field(view, "title")
      rename_source(c, "Nyere kilde", 2030)
      await(fn -> shown_year(view) == "2030" end)
      type_title(view, "New source")
      blur_field(view, "title")

      render_hook(view, "block_focused", %{"uid" => uid, "field" => "f", "label" => "L"})
      set_text(block, "Avsnitt, endret")
      change_year(c, 2031)
      await(fn -> shown_year(view) == "2031" end)
      Brando.EditSessionEditors.type(view, uid, "Paragraph")
      render_hook(view, "block_blurred", %{"uid" => uid})

      save_and_stay(view)
      assert load(c.target.id).title == "New source"
      assert {work(c, "title"), work(c, path)} == {{:review, nil}, {:review, nil}}

      # Out of the input, they have seen what the source has
      Brando.EditSessionEditors.type(view, uid, "Paragraph, changed")
      type_title(view, "Newer source")
      save_and_stay(view)
      assert {work(c, "title"), work(c, path)} == {nil, nil}
    end

    # The page is the same after a save, and when the session begins again
    test "it is to review as long as its editor is in it, whatever they save", %{conn: conn} = c do
      c = untranslated(c)
      view = open_version(conn, c.target.id, Translations.get_pending_version(Article, c.target.id))
      [%{block: block}] = load(c.source.id).entry_blocks
      uid = shown_uid(c, %{block: block})
      path = "entry_blocks/#{block.uid}/refs/body/text"
      focus_field(view, "title")
      rename_source(c, "Nyere kilde", 2030)
      await(fn -> shown_year(view) == "2030" end)

      for title <- ["New sourc", "New source"] do
        type_title(view, title)
        save_and_stay(view)
        assert {load(c.target.id).title, work(c, "title")} == {title, {:review, nil}}
      end

      Brando.EditSessionRejoin.kill_session(load(c.target.id))
      Brando.EditSessionRejoin.await_joined(view, load(c.target.id))
      type_title(view, "New sources")
      save_and_stay(view)
      assert work(c, "title") == {:review, nil}
      blur_field(view, "title")

      render_hook(view, "block_focused", %{"uid" => uid, "field" => "f", "label" => "L"})
      set_text(block, "Avsnitt, endret")
      change_year(c, 2031)
      await(fn -> shown_year(view) == "2031" end)

      for text <- ["Paragrap", "Paragraph"] do
        Brando.EditSessionEditors.type(view, uid, text)
        save_and_stay(view)
        assert {texts(load(c.target.id)), work(c, path)} == {[text], {:review, nil}}
      end
    end

    # What is typed in a block takes a step more to its session than what the form is told
    test "what is typed in a block just before its editor goes to a field is to review", %{conn: conn} = c do
      c = untranslated(c)
      view = open_version(conn, c.target.id, Translations.get_pending_version(Article, c.target.id))
      [%{block: block}] = load(c.source.id).entry_blocks
      uid = shown_uid(c, %{block: block})
      render_hook(view, "block_focused", %{"uid" => uid, "field" => "f", "label" => "L"})
      set_text(block, "Avsnitt, endret")
      change_year(c, 2031)
      await(fn -> shown_year(view) == "2031" end)

      path = Brando.EditSessionEditors.text_path()
      params = view |> render() |> form_params("#entry_block_form-#{uid}") |> put_in(path, "Paragraph")
      typed = params |> Map.put("_target", path) |> Plug.Conn.Query.encode()

      send_together(view, [
        {"form", "validate_block", cid_of(view, "#entry_block_form-#{uid}"), typed},
        {"hook", "focus", cid_of(view, "#article_form-el"), %{"field" => "article[title]"}}
      ])

      save_and_stay(view)
      assert texts(load(c.target.id)) == ["Paragraph"]
      assert work(c, "entry_blocks/#{block.uid}/refs/body/text") == {:review, nil}
    end

    # The second event is there before the first is handled, as it can be from a browser
    defp send_together(view, events) do
      Brando.EditSessionRejoin.hold(view)

      for {type, event, cid, value} <- events do
        payload = %{"type" => type, "event" => event, "cid" => cid, "value" => value}
        send(view.pid, %Phoenix.Socket.Message{topic: "lv:" <> view.id, event: "event", ref: "0", payload: payload})
      end

      Brando.EditSessionRejoin.release(view)
      settle(view)
    end

    test "the field an editor is in is the source's once they leave it, and the others at once", %{conn: conn} = c do
      c = untranslated(c)
      view = open_version(conn, c.target.id, Translations.get_pending_version(Article, c.target.id))
      focus_field(view, "title")

      rename_source(c, "Nyere kilde", 2030)
      await(fn -> shown_year(view) == "2030" end)
      assert shown_title(view) == "Ny kilde"
      blur_field(view, "title")
      assert shown_title(view) == "Nyere kilde"

      # Or theirs, if they have typed in it
      focus_field(view, "title")
      rename_source(c, "Nyeste kilde", 2031)
      await(fn -> shown_year(view) == "2031" end)
      type_title(view, "Newest source")
      blur_field(view, "title")
      assert shown_title(view) == "Newest source"
    end

    # It is stored as it is shown, and is no translation for that
    test "a text that was left under the cursor is still to be translated when it is saved", %{conn: conn} = c do
      c = untranslated(c)
      view = open_version(conn, c.target.id, Translations.get_pending_version(Article, c.target.id))
      focus_field(view, "title")
      rename_source(c, "Nyere kilde", 2030)
      await(fn -> shown_year(view) == "2030" end)

      # Nor the next time, when they are still in it
      for _ <- 1..2 do
        save_and_stay(view)
        await(fn -> load(c.target.id).year == 2030 end)
        assert load(c.target.id).title == "Ny kilde"
        assert {:translate, nil} = work(c, "title")
      end

      blur_field(view, "title")
      assert shown_title(view) == "Nyere kilde"
    end

    # Nobody has compared it with what the source has there now
    test "a text from before the source changed it is still to be reviewed when it is saved", %{conn: conn} = c do
      c = untranslated(c)
      version = Translations.get_pending_version(Article, c.target.id)
      [path] = for %{path: "entry_blocks/" <> _ = path} <- version.work_items, do: path
      view = open_version(conn, c.target.id, version)
      uid = first_block_uid(c)
      type_title(view, "Typed title")
      Brando.EditSessionEditors.type(view, uid, "Typed paragraph")

      [join] = load(c.source.id).entry_blocks
      set_text(join.block, "Nyere avsnitt")
      rename_source(c, "Nyere kilde", 2030)
      await(fn -> shown_year(view) == "2030" end)
      save_and_stay(view)
      await(fn -> load(c.target.id).title == "Typed title" end)
      assert for(at <- ["title", path], do: work(c, at)) == [{:review, nil}, {:review, nil}]

      type_title(view, "Newer title")
      Brando.EditSessionEditors.type(view, uid, "Newer paragraph")
      save_and_stay(view)
      await(fn -> load(c.target.id).title == "Newer title" end)
      assert for(at <- ["title", path], do: work(c, at)) == [nil, nil]
    end

    # The form has the version, and the page is still on its way to show it
    test "what the page hadn't shown is stored by its save, and is still to go through", %{conn: conn} = c do
      c = untranslated(c)
      view = open_version(conn, c.target.id, Translations.get_pending_version(Article, c.target.id))
      shown = view |> render() |> form_params("#article_form_form")
      rename_source(c, "Nyere kilde", 2030)
      await(fn -> shown_year(view) == "2030" end)

      push_save(view, "article_form", %{"stay" => true}, fn _now -> shown end)
      assert_push_event(view, "b:submit", %{token: token})
      push_save(view, "article_form", %{"token" => token}, fn _now -> shown end)
      await(fn -> load(c.target.id).year == 2030 end)
      assert load(c.target.id).title == "Nyere kilde"
      assert {work(c, "title"), work(c, "year")} == {{:translate, nil}, {:shared_update, nil}}
    end

    test "the line says where the source has changed, until its editor has been there", %{conn: conn} = c do
      add_block = &TranslationFixtures.add_block(c.source, c.module, c.current_user, &1, &2)
      for {text, at} <- [{"Annet", 1}, {"Tredje", 2}], do: add_block.(text, at)
      view = open_version(conn, c.target.id, change_year(c, 2024))

      [first, second, third] = load(c.source.id).entry_blocks
      drop_block(first)
      set_text(second.block, "Annet, endret")
      set_text(third.block, "Tredje, endret")
      rename_source(c, "Ny tittel", 2030)
      await(fn -> shown_year(view) == "2030" end)

      # Three names, and how many more there are. What was taken out has none.
      line = "[data-testid=source-changes]"

      names = fn ->
        view |> element(line) |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("a") |> Enum.map(&LazyHTML.text/1)
      end

      assert ["Block 1 › " <> text, "Block 2 › " <> text, "Title", "and 1 more"] = names.()
      assert view |> element(line) |> render() =~ "added, moved or removed"

      for join <- [second, third],
          do: render_hook(view, "block_focused", %{"uid" => shown_uid(c, join), "field" => "f", "label" => "L"})

      await(fn -> names.() == ["Title", "Year"] end)
      view |> element("#{line} a", "Year") |> render_click()
      assert names.() == ["Title"]
      focus_field(view, "title")
      assert names.() == []
      assert view |> element(line) |> render() =~ "added, moved or removed"

      save_and_stay(view)
      await(fn -> not has_element?(view, line) end)
    end

    test "the line goes at another editor's save of what it tells of, and stays for what came later", %{conn: conn} = c do
      line = "[data-testid=source-changes]"
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, first)

      add_block = &TranslationFixtures.add_block(c.source, c.module, c.current_user, &1, &2)
      add_block.("Tredje", 2)
      rename_source(c, "Ny tittel", 2030)
      for form <- [view, other], do: await(fn -> shown_year(form) == "2030" end)
      for told <- ["Title", "Year", "added, moved or removed"], do: assert(other |> element(line) |> render() =~ told)

      save_and_stay(view)
      await(fn -> not has_element?(other, line) end)

      # The title comes once the page that saves has sent what it has
      change_year(c, 2031)
      for form <- [view, other], do: await(fn -> shown_year(form) == "2031" end)
      push_save(view, "article_form", %{"stay" => true})
      rename_source(c, "Nyere tittel", 2031)
      await(fn -> other |> element(line) |> render() =~ "Title" end)
      answer_submits(view)
      await(fn -> not (other |> element(line) |> render() =~ "Year") end)
      assert other |> element(line) |> render() =~ "Title"
    end

    defp told_places(view) do
      for link <- view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("[data-testid=source-changes] a"),
          [click] = LazyHTML.attribute(link, "phx-click"),
          ["dispatch", %{"detail" => place}] <- Jason.decode!(click),
          do: place
    end

    test "each changed quote is a place of its own, and a block that is taken out again is none", %{conn: conn} = c do
      c = with_quotes(c, ["En", "To", "Tre"], [])
      view = open_version(conn, c.target.id, change_year(c, 2024))
      [one, two, three] = for %{id: id} <- load(c.source.id).quotes, do: %{id: id}
      quotes = [one, Map.put(two, :text, "2"), Map.put(three, :text, "3")]
      {:ok, _} = SyncTest.update_article(c.source.id, %{quotes: quotes}, c.current_user)
      await(fn -> shown_quotes(view) == ["En", "2", "3"] end)

      name = "article[quotes][][text]"
      assert [%{"name" => ^name, "row" => two}, %{"name" => ^name, "row" => three}] = told_places(view)

      for {row, text} <- [{two, "2"}, {three, "3"}],
          do: assert(has_element?(view, "[data-row-key='#{row}'] [value='#{text}']"))

      type_quote(view, 1, "Two")
      assert [%{"row" => ^three}] = told_places(view)

      TranslationFixtures.add_block(c.source, c.module, c.current_user, "Nytt", 1)
      change_year(c, 2025)
      await(fn -> match?([%{"uid" => _} | _], told_places(view)) end)
      c.source.id |> load() |> Map.fetch!(:entry_blocks) |> List.last() |> drop_block()
      change_year(c, 2026)
      await(fn -> shown_year(view) == "2026" end)
      assert [%{"row" => ^three}, %{"name" => "article[year]"}] = told_places(view)
    end

    # A page opens a long entry with its first blocks (`BlockField`, "Drawn in turn")
    test "a block that waits goes on waiting when a version comes, and is drawn with what that has", %{conn: conn} = c do
      c = untranslated(c)
      add_block = &TranslationFixtures.add_block(c.source, c.module, c.current_user, &1, &2)
      for {text, at} <- [{"Annet", 1}, {"Tredje", 2}], do: add_block.(text, at)
      put_test_env(:blocks_in_turn, {1, 1})
      conn = put_connect_params(conn, %{"brando_asks_for_blocks" => true})
      view = open_version(conn, c.target.id, change_year(c, 2024))
      [first, second, third] = for join <- load(c.source.id).entry_blocks, do: shown_uid(c, join)
      waits? = &has_element?(view, "[data-uid='#{&1}'] [data-block-waits]")
      assert Enum.map([first, second, third], waits?) == [false, true, true]

      Brando.EditSessionEditors.type(view, first, "<p>Typed</p>")
      c.source.id |> load() |> Map.fetch!(:entry_blocks) |> Enum.at(1) |> then(&set_text(&1.block, "Annet, endret"))
      add_block.("Fjerde", 3)
      change_year(c, 2030)
      await(fn -> shown_year(view) == "2030" end)
      assert Enum.map([first, second, third], waits?) == [false, true, true]

      view |> with_target("[phx-hook='Brando.BlockField']") |> render_hook("more_blocks", %{"to" => third})

      text =
        &(view |> render() |> form_params("#entry_block_form-#{&1}") |> get_in(Brando.EditSessionEditors.text_path()))

      await(fn -> not waits?.(third) end)
      assert Enum.map([first, second, third], text) == ["<p>Typed</p>", "Annet, endret", "Tredje"]

      save_and_stay(view)
      await(fn -> load(c.target.id).year == 2030 end)
      assert texts(load(c.target.id)) == ["<p>Typed</p>", "Annet, endret", "Tredje", "Fjerde"]
    end

    test "a translation that is made independent keeps what it has from the source, until it is saved",
         %{conn: conn} = c do
      c = with_quotes(c, ["En"])
      add_source_quote(c, "To")
      view = open_version(conn, c.target.id, change_source(c))
      view |> element("button[phx-click='make_translation_independent']") |> render_click()
      write_elsewhere(c, %{title: "From elsewhere"})
      await(fn -> shown_title(view) == "From elsewhere" end)
      assert {shown_year(view), shown_quotes(view)} == {"2024", ["En", "To"]}

      save_and_stay(view)
      await(fn -> load(c.target.id).year == 2024 end)
      assert Enum.map(load(c.target.id).quotes, & &1.text) == ["En", "To"]
      write_elsewhere(c, %{year: 2031})
      await(fn -> shown_year(view) == "2031" end)
    end

    # Typed back to what it was, and saved: nobody has translated it, so it was the source's again
    test "it keeps that also where somebody has saved a text as it was", %{conn: conn} = c do
      c = with_quotes(c, ["En"], [])
      view = open_version(conn, c.target.id, Translations.get_pending_version(Article, c.target.id))
      for text <- ["Typed", "Sitater"], do: type_title(view, text)
      for text <- ["Typed", "En"], do: type_quote(view, 0, text)
      save_and_stay(view)

      [%{id: id}] = load(c.source.id).quotes
      attrs = %{title: "Nye sitater", quotes: [%{id: id, text: "Ett"}]}
      {:ok, _} = SyncTest.update_article(c.source.id, attrs, c.current_user)
      await(fn -> {shown_title(view), shown_quotes(view)} == {"Nye sitater", ["Ett"]} end)
      view |> element("button[phx-click='make_translation_independent']") |> render_click()
      assert {shown_title(view), shown_quotes(view)} == {"Nye sitater", ["Ett"]}

      save_and_stay(view)
      assert {load(c.target.id).title, Enum.map(load(c.target.id).quotes, & &1.text)} == {"Nye sitater", ["Ett"]}
    end

    # As a proposal does
    defp write_elsewhere(c, attrs) do
      {:ok, _} = SyncTest.update_article(c.target.id, attrs, c.current_user)
      Brando.EditSession.sync_saved(load(c.target.id))
    end

    # A block of the source's, as the pending version has it
    defp shown_uid(c, join) do
      version = Translations.get_pending_version(Article, c.target.id)
      %{entry_blocks: joins} = Translations.pending_content(version, load(c.target.id))
      Enum.find_value(joins, &(&1.block.sync_uid == join.block.uid && &1.block.uid))
    end

    defp work(c, path) do
      with %{work_items: items} <- Translations.get_pending_version(Article, c.target.id),
           %{} = item <- Enum.find(items, &(&1.path == path)),
           do: {item.kind, item.resolved_at}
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

    # A tick is for the source text the editor reviewed
    test "a review tick goes when the source changes that text again, and stays when it changes another",
         %{conn: conn} = c do
      first = change_source(c)
      item = translate_item(first)
      view = open_version(conn, c.target.id, first)
      tick(view, item.path)
      assert ticked?(view, item.path)

      second = change_source_again(c, 2030)
      await(fn -> held_version(view) == to_string(second.id) end)
      assert ticked?(view, item.path)

      [_, join, _] = load(c.source.id).entry_blocks
      set_text(join.block, "Endret avsnitt")
      third = change_year(c, 2031)
      await(fn -> held_version(view) == to_string(third.id) end)
      refute ticked?(view, item.path)
    end

    # It is what its revision was
    test "a revision's working copy has nothing of a new version", %{conn: conn} = c do
      {:ok, %{revision: number}} = Brando.Revisions.create_revision(load(c.target.id), c.current_user, false)
      view = conn |> open_version(c.target.id, change_source(c)) |> open_revision(number)
      was = shown_year(view)
      refute was == "2030"

      change_source_again(c, 2030)
      settle(view)
      assert {shown_year(view), held_version(view)} == {was, nil}
      refute has_element?(view, "[data-testid=source-changes]")
    end

    test "a version that comes while a save runs waits for it, and is told of after it", %{conn: conn} = c do
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      type_title(view, "Typed title")
      push_save(view, "article_form", %{"stay" => true})

      change_source_again(c, 2030)
      settle(view)
      assert {held_version(view), shown_year(view)} == {to_string(first.id), "2024"}

      # The blocks are collected again, on the new version
      for _ <- 1..2 do
        assert_push_event(view, "b:submit", %{token: token})
        push_save(view, "article_form", %{"token" => token})
      end

      await(fn -> shown_year(view) == "2030" end)
      saved = load(c.target.id)
      assert {saved.title, saved.year, length(saved.entry_blocks)} == {"Typed title", 2030, 3}
      assert view |> element("[data-testid=source-changes]") |> render() =~ "Year"
      assert work(c, "year") == {:shared_update, nil}
    end

    # Both editors have unsaved text in a block, and one in a row
    test "a version that comes while a save runs leaves everybody's unsaved text", %{conn: conn} = c do
      c = with_quotes(c, ["En"])
      first = change_source(c)
      view = open_version(conn, c.target.id, first)
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, first)
      uid = first_block_uid(c)
      new = shown_uid(c, List.last(load(c.source.id).entry_blocks))
      Brando.EditSessionEditors.type(view, uid, "Typed by one")
      Brando.EditSessionEditors.type(other, new, "Typed by other")
      type_quote(view, 0, "One")
      await(fn -> Brando.EditSessionEditors.shown_text(other, uid) == "Typed by one" end)
      await(fn -> Brando.EditSessionEditors.shown_text(view, new) == "Typed by other" end)

      push_save(view, "article_form", %{"stay" => true})
      change_source_again(c, 2030)
      for form <- [view, other], do: settle(form)
      answer_submits(view)
      for form <- [view, other], do: settle(form)

      for form <- [view, other],
          do:
            assert(
              for(at <- [uid, new], do: Brando.EditSessionEditors.shown_text(form, at)) == [
                "Typed by one",
                "Typed by other"
              ]
            )

      saved = load(c.target.id)

      assert {Enum.take(texts(saved), 2), Enum.map(saved.quotes, & &1.text)} ==
               {["Typed by one", "Typed by other"], ["One"]}
    end

    # Each answer can bring another, as the blocks are collected again
    defp answer_submits(%{proxy: {ref, _topic, _pid}} = view) do
      receive do
        {^ref, {:push_event, "b:submit", %{token: token}}} ->
          push_save(view, "article_form", %{"token" => token})
          answer_submits(view)
      after
        100 -> :ok
      end
    end

    # It is between its two submits as the colleague's save is announced
    test "a save doesn't put the source's text over what a colleague has translated and saved meanwhile",
         %{conn: conn} = c do
      c = with_quotes(c, ["En"], [])
      [%{id: id}] = load(c.source.id).quotes

      {:ok, _} =
        SyncTest.update_article(c.source.id, %{title: "Nye sitater", quotes: [%{id: id, text: "Ett"}]}, c.current_user)

      version = Translations.get_pending_version(Article, c.target.id)
      view = open_version(conn, c.target.id, version)
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, version)
      type_field(view, "subtitle", "Subtitle")
      push_save(view, "article_form", %{"stay" => true})

      type_quote(other, 0, "One")
      type_title(other, "New quotes")
      save_and_stay(other)
      assert {load(c.target.id).title, hd(load(c.target.id).quotes).text} == {"New quotes", "One"}
      answer_submits(view)
      saved = load(c.target.id)
      assert {saved.title, hd(saved.quotes).text, saved.subtitle} == {"New quotes", "One", "Subtitle"}
    end

    test "a colleague's form has nothing of the source's left once the translation is independent", %{conn: conn} = c do
      c = with_quotes(c, ["En"], [])
      [%{id: id}] = load(c.source.id).quotes
      quotes = [%{id: id, text: "Ett"}, %{text: "To"}]
      {:ok, _} = SyncTest.update_article(c.source.id, %{year: 2024, quotes: quotes}, c.current_user)
      version = Translations.get_pending_version(Article, c.target.id)
      view = open_version(conn, c.target.id, version)
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, version)
      view |> element("button[phx-click='make_translation_independent']") |> render_click()

      # What it had is unsaved work, which a page that comes now has too
      {third, _html} = live_form(other_conn, "/admin/articles/update/#{c.target.id}", "article_form")
      await(fn -> {shown_year(third), shown_quotes(third)} == {"2024", ["Ett", "To"]} end)

      type_quote(view, 0, "One")
      save_and_stay(view)
      await(fn -> hd(load(c.target.id).quotes).text == "One" end)
      settle(other)
      type_title(other, "By other")
      save_and_stay(other)
      await(fn -> load(c.target.id).title == "By other" end)
      assert Enum.map(load(c.target.id).quotes, & &1.text) == ["One", "To"]
    end

    # It is deleted from the listing, and nobody in the form has done anything
    test "a form keeps what it has from a source that is deleted while its translations are kept", %{conn: conn} = c do
      c = with_quotes(c, ["En"])
      add_source_quote(c, "To")
      view = open_version(conn, c.target.id, change_source(c))
      type_title(view, "Typed title")
      %{fingerprint: fingerprint} = Translations.source_group(Article, c.source.id)
      {:ok, _} = Translations.delete_keeping_translations(Article, c.source.id, nil, fingerprint, c.current_user)
      await(fn -> held_version(view) == nil end)
      assert {shown_title(view), shown_year(view), shown_quotes(view)} == {"Typed title", "2024", ["En", "To"]}

      save_and_stay(view)
      await(fn -> load(c.target.id).year == 2024 end)
      saved = load(c.target.id)
      assert {length(saved.entry_blocks), Enum.map(saved.quotes, & &1.text)} == {2, ["En", "To"]}
    end

    # Typed, and typed back: the session has it still, as the save settled it
    test "a text that was saved as it was is the source's new one, also after another field is typed in",
         %{conn: conn} = c do
      c = untranslated(c)
      view = open_version(conn, c.target.id, Translations.get_pending_version(Article, c.target.id))
      type_title(view, "Something else")
      type_title(view, "Ny kilde")
      save_and_stay(view)
      rename_source(c, "Nyere kilde", 2030)
      await(fn -> {shown_title(view), shown_year(view)} == {"Nyere kilde", "2030"} end)

      type_field(view, "subtitle", "Subtitle")
      assert shown_title(view) == "Nyere kilde"
      save_and_stay(view)
      await(fn -> load(c.target.id).subtitle == "Subtitle" end)
      assert load(c.target.id).title == "Nyere kilde"
    end

    # Who opens the page later, or is back, can't know that it is from before
    test "a text from before the source changed it is to review also when somebody who came later saves it",
         %{conn: conn} = c do
      c = untranslated(c)
      version = Translations.get_pending_version(Article, c.target.id)
      [path] = for %{path: "entry_blocks/" <> _ = path} <- version.work_items, do: path
      view = open_version(conn, c.target.id, version)
      type_title(view, "Typed title")
      Brando.EditSessionEditors.type(view, first_block_uid(c), "Typed paragraph")

      [join] = load(c.source.id).entry_blocks
      set_text(join.block, "Nyere avsnitt")
      rename_source(c, "Nyere kilde", 2030)
      await(fn -> shown_year(view) == "2030" end)

      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, Translations.get_pending_version(Article, c.target.id))
      await(fn -> shown_title(other) == "Typed title" end)
      save_and_stay(other)
      await(fn -> load(c.target.id).title == "Typed title" end)
      assert for(at <- ["title", path], do: work(c, at)) == [{:review, nil}, {:review, nil}]
    end

    # It carries the older version's values (inert inputs submit too): they are
    # the browser's old form, not this editor's edits, and do not ship.
    test "a keystroke sent before the new version reached the browser does not take it back", %{conn: conn} = c do
      view = open_version(conn, c.target.id, change_source(c))
      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, Translations.get_pending_version(Article, c.target.id))
      before = other |> render() |> form_params("#article_form_form")
      change_source_again(c, 2030)
      for form <- [view, other], do: await(fn -> shown_year(form) == "2030" end)

      params = before |> put_in(["article", "subtitle"], "Typed") |> Map.put("_target", ["article", "subtitle"])
      other |> element("#article_form_form") |> render_change(params)
      assert shown_year(other) == "2030"

      blur_field(other, "subtitle")
      render(view)
      assert {shown_year(view), shown_subtitle(view)} == {"2030", "Typed"}
    end

    defp shown_subtitle(view),
      do: view |> render() |> form_params("#article_form_form") |> get_in(["article", "subtitle"])

    # It has no session to hear of it from, and hears all the same
    test "a form without block fields has a new version at once too", %{conn: conn} = c do
      {view, _} = live_form(conn, "/admin/articles/update/#{c.target.id}/no-blocks", "article_form")
      second = change_source(c)
      await(fn -> held_version(view) == to_string(second.id) end)
      third = change_source_again(c, 2030)
      await(fn -> held_version(view) == to_string(third.id) end)
      assert view |> element("[data-testid=source-changes]") |> render() =~ "Year"
    end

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

      await_selector(view, "input[name='article[year]'][value='2024']")
      structure = Translations.get_pending_version(Article, target.id)
      # the version's new block, in the block field
      await(fn -> length(Regex.scan(~r/<form[^>]*id="entry_block_form-/, render(view))) == 2 end)
      assert has_element?(view, "#translation-panel .translation-structure")
      save(view)

      saved = assert_follows_source(c, structure)
      assert {saved.year, texts(saved)} == {2024, ["Paragraph", "Nytt avsnitt"]}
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
      save(view)
      saved = load(c.target.id)
      assert {saved.year, texts(saved)} == {2024, ["First paragraph", "New paragraph"]}
    end

    # 13. The session crashes and the editors rejoin
    # (`Brando.EditSessionRejoin`): the first form back brings the version there is.
    defp session_version(c) do
      pid = Brando.EditSession.whereis(Brando.EditSession.ref(Article, c.target.id))
      :sys.get_state(pid).data.version
    end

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
    end

    # On a node that is being replaced a session doesn't hear of a version
    defp change_year_unheard(c, year) do
      c.source.id |> load() |> Ecto.Changeset.change(year: year) |> Repo.update!()
      {:ok, _} = Translations.sync_group(Translations.get_member(Article, c.source.id).group_id)
      Translations.get_pending_version(Article, c.target.id)
    end

    test "a session that hasn't heard of a version has it with the next page, or the one after a crash",
         %{conn: conn} = c do
      view = open_version(conn, c.target.id, change_source(c))
      second = change_year_unheard(c, 2030)
      settle(view)
      refute session_version(c) == second.id

      {_other, other_conn} = other_conn()
      other = open_version(other_conn, c.target.id, second)
      for form <- [view, other], do: await(fn -> shown_year(form) == "2030" end)
      assert session_version(c) == second.id

      third = change_year_unheard(c, 2031)
      Brando.EditSessionRejoin.kill_session(load(c.target.id))
      for form <- [view, other], do: await(fn -> shown_year(form) == "2031" end)
      assert session_version(c) == third.id
    end

    # The job has run on another node, where this session isn't
    test "a form that hears of a version puts its session on it", %{conn: conn} = c do
      view = open_version(conn, c.target.id, change_source(c))
      [_, join] = load(c.source.id).entry_blocks
      drop_block(join)
      second = change_year_unheard(c, 2030)
      settle(view)
      assert length(shown_blocks(view)) == 2

      %{topic: topic} = Brando.EditSession.ref_for(c.target)
      Phoenix.PubSub.broadcast(Brando.pubsub(), topic, {:edit_session_version, second.id})
      await(fn -> {shown_year(view), length(shown_blocks(view))} == {"2030", 1} end)
      assert session_version(c) == second.id
    end

    test "a form asks a session that doesn't answer again, and looks at it whenever it hears of its version",
         %{conn: conn} = c do
      view = open_version(conn, c.target.id, change_source(c))
      %{topic: topic} = ref = Brando.EditSession.ref_for(c.target)
      session = Brando.EditSession.whereis(ref)
      second = change_year_unheard(c, 2030)

      :sys.suspend(session)

      Brando.EditSessionEditors.with_call_timeout(50, fn ->
        Phoenix.PubSub.broadcast(Brando.pubsub(), topic, {:edit_session_version, second.id})
        await(fn -> shown_year(view) == "2030" end)
      end)

      :sys.resume(session)
      await(fn -> session_version(c) == second.id end)

      # Another node's session is on an older one still, and the form here isn't
      :sys.replace_state(session, &put_in(&1.data.version, nil))
      Phoenix.PubSub.broadcast(Brando.pubsub(), topic, {:edit_session_version, second.id})
      await(fn -> session_version(c) == second.id end)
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

    test "a type without block fields has a new version at once", %{conn: conn, current_user: user} do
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
      await_selector(view, "input[name='form[retention_days]'][value='90']")
      second = Translations.get_pending_version(Brando.Forms.Form, target.id)
      await_selector(view, "input[name='translation_review[version_id]'][value='#{second.id}']")
      push_save(view, "form_form", %{"stay" => true})
      await(fn -> Brando.Repo.get!(Brando.Forms.Form, target.id).retention_days == 90 end)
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
      held_version: 1,
      first_block_uid: 1,
      stop_session: 1,
      shown_year: 1,
      save_and_stay: 1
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

  test "a reconnect within the grace period after a second source save has that, and what was typed", %{conn: conn} = c do
    put_test_env(Brando.EditSession, grace_period: 30_000)
    on_exit(fn -> stop_session(c) end)

    view = open_version(conn, c.target.id, change_source(c))
    uid = first_block_uid(c)
    Brando.EditSessionEditors.type(view, uid, "Typed paragraph")
    html = render(view)
    kill_live(view)
    second = change_source_again(c, 2030)

    view = open(conn, c.target.id)
    page_returns(view, html, "article_form")
    await(fn -> {held_version(view), shown_year(view)} == {to_string(second.id), "2030"} end)
    assert Brando.EditSessionEditors.shown_text(view, uid) == "Typed paragraph"

    save_and_stay(view)
    await(fn -> load(c.target.id).year == 2030 end)
    assert hd(texts(load(c.target.id))) == "Typed paragraph"
    # A form that is still open when its session ends begins another
    kill_live(view)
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

  # The session ended while the editor was away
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

    view = open_version(conn, c.target.id, version)
    page_returns(view, html, "article_form", [typed_in_block(html, uid, "blocks", @text, "Typed paragraph, on")])

    await(fn -> Brando.EditSessionEditors.shown_text(view, uid) == "Typed paragraph, on" end)
    save(view)

    saved = assert_follows_source(c, version)
    assert texts(saved) == ["Typed paragraph, on", "Nytt avsnitt"]
  end
end
