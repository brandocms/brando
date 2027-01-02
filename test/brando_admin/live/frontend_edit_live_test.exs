defmodule BrandoAdmin.FrontendEditLiveTest do
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1, type: 3]
  import Brando.FrontendEditFixtures
  import Brando.Test.EditSessionFlushes, only: [flush_all: 0, stored_edits: 1]
  import Phoenix.LiveView, only: [send_update: 3]

  alias Brando.FrontendEdit
  alias Brando.Pages.Page
  alias BrandoAdmin.Components.Form.BlockField

  @form "page_form"

  setup %{current_user: user} do
    put_test_env(FrontendEdit, enabled: true)

    page_with_blocks(user)
  end

  defp editor(conn, uid, form \\ @form), do: live_form(conn, "/admin/frontend-edit?uid=#{uid}", form)

  defp save(view) do
    view |> form("##{@form}_form") |> render_submit()
    assert_push_event(view, "b:submit", %{})
    view |> form("##{@form}_form") |> render_submit()
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  test "opens the block alone, under the entry it belongs to", %{conn: conn, intro: intro, container: container} do
    {view, html} = editor(conn, intro.uid)
    await_selector(view, "#base-#{intro.uid}")

    assert html =~ "About us"
    assert has_element?(view, ".frontend-editor-heading h1", "Text")
    assert has_element?(view, "#base-#{intro.uid}")
    refute has_element?(view, "#base-#{container.uid}")
    refute has_element?(view, ".form-tabs")
    assert has_element?(view, ".blocks-wrapper.is-frontend-focus")

    assert has_element?(
             view,
             ".frontend-editor-open[href='/admin/pages/update/#{elem(page_id(view), 0)}?block=#{intro.uid}']"
           )
  end

  test "a block in a container renders with the container only on the way down",
       %{conn: conn, intro: intro, container: container, child: child} do
    {view, _html} = editor(conn, child.uid)
    await_selector(view, "#base-#{container.uid}")

    refute has_element?(view, "#base-#{intro.uid}")
    assert has_element?(view, ".base-block.focus-ancestor[data-block-uid='#{container.uid}']")
    assert has_element?(view, ".base-block.focus-target[data-block-uid='#{child.uid}']")
  end

  test "selecting another block of the entry moves the focus in place", %{conn: conn, intro: intro, child: child} do
    {view, _html} = editor(conn, intro.uid)
    pid = view.pid

    view |> element("#frontend-editor") |> render_hook("select", %{"uid" => child.uid})
    assert_patch(view, "/admin/frontend-edit?uid=#{child.uid}")

    assert view.pid == pid
    await_selector(view, ".base-block.focus-target[data-block-uid='#{child.uid}']")
    assert has_element?(view, "#frontend-editor[data-target='#{child.uid}']")
  end

  test "a block of another entry opens a new editor", %{conn: conn, intro: intro, current_user: user, module: module} do
    %{intro: other} = page_with_blocks(user, module: module, title: "Another page")
    {view, _html} = editor(conn, intro.uid)

    view |> element("#frontend-editor") |> render_hook("select", %{"uid" => other.uid})
    assert_redirect(view, "/admin/frontend-edit?uid=#{other.uid}")
  end

  test "an unknown block says so", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/admin/frontend-edit?uid=gone")
    assert has_element?(view, ".frontend-editor.is-unavailable [role=alert]")
    refute has_element?(view, ".frontend-edit-form")
  end

  test "nothing opens while frontend edit is switched off", %{conn: conn, intro: intro} do
    put_test_env(FrontendEdit, enabled: false)
    {:ok, view, _html} = live(conn, "/admin/frontend-edit?uid=#{intro.uid}")
    assert has_element?(view, ".frontend-editor.is-unavailable")
  end

  test "preview HTML and save state go to the page", %{conn: conn, intro: intro, page: page} do
    {view, _html} = editor(conn, intro.uid)

    send(view.pid, {:frontend_edit, {:update_block, %{uid: intro.uid, rendered_html: "<p>x</p>", has_children: false}}})
    assert_push_event(view, "b:frontend-edit", %{type: "update_block", uid: uid, rendered_html: "<p>x</p>"})
    assert uid == intro.uid

    send(view.pid, {:frontend_edit, :dirty})
    assert_push_event(view, "b:frontend-edit", %{type: "dirty", dirty: true})
    assert has_element?(view, ".frontend-edit-status-dot.is-dirty")

    save(view)
    assert_push_event(view, "b:frontend-edit", %{type: "saved"})
    assert has_element?(view, ~s(.frontend-edit-status .lucide-circle-check))
    refute has_element?(view, "[data-testid=frontend-edit-stale]")

    # Saving went through the entry, rendering its stored HTML
    saved = Repo.get!(Page, page.id)
    assert saved.rendered_blocks =~ "Hello from the intro"
    assert saved.rendered_blocks_at
  end

  test "a save elsewhere marks the editor stale and refuses its save", %{conn: conn, intro: intro, page: page} do
    {view, _html} = editor(conn, intro.uid)

    Phoenix.PubSub.broadcast(
      Brando.pubsub(),
      Brando.Tenant.Topic.scoped("brando:mutations:#{inspect(Page)}"),
      {:mutation, Page, %{page | updated_at: NaiveDateTime.utc_now()}, :update}
    )

    await_selector(view, "[data-testid=frontend-edit-stale]")

    view |> form("##{@form}_form") |> render_submit()
    assert_push_event(view, "b:alert", %{type: "error"})
    refute_push_event(view, "b:frontend-edit", %{type: "saved"}, 200)

    view |> element("[data-testid=frontend-edit-stale] button") |> render_click()
    assert_push_event(view, "b:frontend-edit", %{type: "reload", uid: uid})
    assert uid == intro.uid
  end

  # A save can be the session's own, which says so a moment later. A deletion is none.
  test "says at once that the page is deleted, and goes on saying so", c do
    put_test_env(:saved_elsewhere_ms, 60_000)
    {view, _html} = editor(c.conn, c.intro.uid)
    send(view.pid, {:mutation, Page, c.page, :deleted})
    await_selector(view, "[data-testid=frontend-edit-stale]")
    send(view.pid, {:entry_saved, %{}})
    assert has_element?(view, "[data-testid=frontend-edit-stale]", "deleted this page")
  end

  # The two are in one edit session, so the sidebar has what the other one saves
  test "a colleague's save in the admin is no reason to stop", %{conn: conn, intro: intro, page: page} do
    colleague = Brando.Test.Users.insert_user(role: :superuser)
    {admin, _} = live_form(log_in_user(build_conn(), colleague), "/admin/pages/update/#{page.id}", @form)
    {view, _html} = editor(conn, intro.uid)
    await_selector(view, "#base-#{intro.uid}")

    title = admin |> render() |> form_params("##{@form}_form") |> put_in(~w(page title), "Renamed in the admin")
    admin |> element("##{@form}_form") |> render_change(Map.put(title, "_target", ~w(page title)))
    push_save(admin, @form, %{"stay" => true})
    assert_push_event(admin, "b:submit", %{token: token}, 5_000)
    push_save(admin, @form, %{"token" => token})
    await(fn -> assigns(view).last_mutation != nil and is_nil(assigns(view).elsewhere) end)
    refute has_element?(view, "[data-testid=frontend-edit-stale]")

    type(view, intro.uid, "<p>From the website</p>")
    save(view)
    assert_push_event(view, "b:frontend-edit", %{type: "saved"})
    assert %{title: "Renamed in the admin", rendered_blocks: html} = Repo.get!(Page, page.id)
    assert html =~ "From the website"
  end

  test "says at once who deleted its block, and that what was written is kept", c do
    colleague = Brando.Test.Users.insert_user(role: :superuser, name: "Ada")
    {admin, _} = live_form(log_in_user(build_conn(), colleague), "/admin/pages/update/#{c.page.id}", @form)
    {view, _html} = editor(c.conn, c.child.uid)
    await_selector(view, "#child_block_form-#{c.child.uid}")
    await_selector(admin, "#child_block_form-#{c.child.uid}")
    delete = &send_update(&1.pid, BlockField, id: "page_form-blocks-blocks", event: "delete_block", uid: &2)
    gone = "[data-testid=frontend-edit-gone]"

    # Another block is no business of this one
    delete.(admin, c.intro.uid)
    await(fn -> not has_element?(admin, "#base-#{c.intro.uid}") end)
    settle(view)
    refute has_element?(view, gone)

    # It went with the one around it
    delete.(admin, c.container.uid)
    await(fn -> has_element?(view, gone, "Ada deleted this block.") end)
    refute has_element?(view, gone, "Your text is kept.")
    refute render(view) =~ "Changes show on the page as you type"
    restore = &(&1 |> with_target(cid_of(&1, "#block-field-blocks")) |> render_hook("restore_block", %{}))
    restore.(admin)
    await(fn -> not has_element?(view, gone) end)

    await_selector(view, "#child_block_form-#{c.child.uid}")
    type_in(view, c.child.uid, "<p>From the website</p>")
    await(fn -> render(admin) =~ "From the website" end)
    delete.(admin, c.container.uid)
    await(fn -> has_element?(view, gone, "Your text is kept.") end)

    # Also when that is saved, and then it is among what its author can come back to
    push_save(admin, @form, %{"stay" => true})
    assert_push_event(admin, "b:submit", %{token: token}, 5_000)
    push_save(admin, @form, %{"token" => token})
    settle(admin)
    flush_all()
    settle(view)
    assert has_element?(view, gone, "Your text is kept.")

    assert [%{"fields" => [%{"value" => "<p>From the website</p>"}]}] =
             for({["blocks", _, uid], value} <- stored_edits(c.current_user), uid == c.child.uid, do: value)
  end

  # In a block of a container
  defp type_in(view, uid, text) do
    form = "#child_block_form-#{uid}"
    path = ~w(child_block refs 0 data data text)
    params = view |> render() |> form_params(form) |> put_in(path, text) |> Map.put("_target", path)
    view |> element(form) |> render_change(params)
  end

  # The alert shows the name as text (`message`); only `html` is markup, and
  # this alert has none (audit F16).
  test "the refused save names the other user in the alert's text", %{conn: conn, intro: intro, page: page} do
    {view, _html} = editor(conn, intro.uid)
    name = ~s(<img src="data:," onerror="document.title=1">Ada)
    other = Brando.Factory.insert(:random_user, name: name)

    {:ok, saved} = Brando.Pages.update_page(Repo.get!(Page, page.id), %{title: "Saved by Ada"}, other)

    Phoenix.PubSub.broadcast(
      Brando.pubsub(),
      Brando.Tenant.Topic.scoped("brando:mutations:#{inspect(Page)}"),
      {:mutation, Page, saved, :update}
    )

    await_selector(view, "[data-testid=frontend-edit-stale]")

    view |> form("##{@form}_form") |> render_submit()
    assert_push_event(view, "b:alert", %{type: "error", message: message} = alert)
    assert message =~ name
    refute Map.has_key?(alert, :html)
  end

  test "is present at the entry's admin form, as editing from the website", %{
    conn: conn,
    intro: intro,
    page: page,
    current_user: user
  } do
    {_view, _html} = editor(conn, intro.uid)

    presences = Brando.presence().list(Brando.Tenant.Topic.scoped("url:/admin/pages/update/#{page.id}"))
    assert %{metas: [%{frontend: true} | _]} = presences[to_string(user.id)]
  end

  test "a fragment says it is shared", %{conn: conn, current_user: user, module: module} do
    %{block: block} = fragment_with_block(user, module)
    {view, _html} = editor(conn, block.uid, "fragment_form")
    assert has_element?(view, "[data-testid=frontend-edit-shared]")
    # The full editor it opens is the fragment's own
    assert has_element?(view, ".frontend-editor-open[href^='/admin/pages/fragments/update/']")
  end

  defp page_id(view) do
    [href] = view |> render() |> Floki.parse_document!() |> Floki.attribute(".frontend-editor-open", "href")
    [_, id] = Regex.run(~r{/admin/pages/update/(\d+)}, href)
    {id}
  end

  describe "an entry field" do
    defp field_editor(conn, page),
      do: live_form(conn, "/admin/frontend-edit?field=#{Brando.FrontendEdit.Fields.key(Page, page.id, :title)}", @form)

    for mode <- [:block, :field] do
      @tag mode: mode
      test "a #{mode} sidebar cannot collect another input from a full editor", c do
        owner = Brando.Test.Users.insert_user(role: :superuser)
        {full, _} = live_form(log_in_user(build_conn(), owner), "/admin/pages/update/#{c.page.id}", @form)
        {sidebar, _} = if c.mode == :field, do: field_editor(c.conn, c.page), else: editor(c.conn, c.intro.uid)
        params = form_params(render(full), "##{@form}_form")
        edit = params |> put_in(~w(page uri), "reserved-by-owner") |> Map.put("_target", ~w(page uri))
        full |> element("##{@form}_form") |> render_change(edit)
        settle(sidebar)
        save(sidebar)
        assert_push_event(sidebar, "b:frontend-edit", %{type: "saved"})
        assert Repo.reload!(c.page).uri == c.page.uri
        pid = Brando.EditSession.whereis(Brando.EditSession.ref_for(c.page))
        assert %{uri: %{pending?: true, value: "reserved-by-owner"}} = Brando.EditSession.text(pid, :operations)
      end
    end

    test "opens alone, without the entry's blocks", %{conn: conn, page: page, intro: intro} do
      {view, html} = field_editor(conn, page)

      assert has_element?(view, ".frontend-editor-heading h1", "Title")
      assert has_element?(view, "##{@form}_form input[name='page[title]']")
      refute has_element?(view, "##{@form}_form input[name='page[uri]']")
      refute has_element?(view, "#base-#{intro.uid}")
      assert html =~ "?field=title"
    end

    test "sends the value printed by each kind of marker the page names", %{conn: conn, page: page} do
      key = Brando.FrontendEdit.Fields.key(Page, page.id, :title)
      {view, _html} = live_form(conn, "/admin/frontend-edit?field=#{key}&kinds=TE", @form)

      view
      |> element("##{@form}_form")
      |> render_change(%{"page" => %{"title" => "Fish & chips"}, "_target" => ["page", "title"]})

      assert_push_event(view, "b:frontend-edit", %{type: "entry_field", key: ^key, printed: printed})
      assert printed == %{"E" => "Fish &amp; chips", "T" => "Fish &amp; chips"}
    end

    test "takes the kinds the page names when the field is selected again", %{conn: conn, page: page} do
      {view, _html} = field_editor(conn, page)
      key = Brando.FrontendEdit.Fields.key(Page, page.id, :title)

      render_hook(view, "select", %{"field" => key, "kinds" => "TE"})

      view
      |> element("##{@form}_form")
      |> render_change(%{"page" => %{"title" => "Fish & chips"}, "_target" => ["page", "title"]})

      assert_push_event(view, "b:frontend-edit", %{type: "entry_field", key: ^key, printed: printed})
      assert printed == %{"E" => "Fish &amp; chips", "T" => "Fish &amp; chips"}
    end

    test "shows the value on the page as it changes, and saves only it", %{conn: conn, page: page} do
      {view, _html} = field_editor(conn, page)
      key = Brando.FrontendEdit.Fields.key(Page, page.id, :title)

      view
      |> element("##{@form}_form")
      |> render_change(%{"page" => %{"title" => "Fish & chips"}, "_target" => ["page", "title"]})

      assert_push_event(view, "b:frontend-edit", %{type: "dirty", dirty: true})
      # Only the kind of marker the page names, its entry's own when it names none
      assert_push_event(view, "b:frontend-edit", %{type: "entry_field", key: ^key, printed: printed})
      assert printed == %{"E" => "Fish &amp; chips"}

      view |> form("##{@form}_form", %{"page" => %{"title" => "Fish & chips"}}) |> render_submit()
      assert_push_event(view, "b:submit", %{})
      view |> form("##{@form}_form", %{"page" => %{"title" => "Fish & chips"}}) |> render_submit()
      assert_push_event(view, "b:frontend-edit", %{type: "saved"})

      saved = Repo.get!(Page, page.id)
      assert saved.title == "Fish & chips"
      assert saved.uri == page.uri
      assert saved.rendered_blocks =~ "Hello from the intro"
    end

    test "a block of the same entry opens in the same editor", %{conn: conn, page: page, intro: intro} do
      {view, _html} = field_editor(conn, page)
      pid = view.pid

      view |> element("#frontend-editor") |> render_hook("select", %{"uid" => intro.uid})
      assert_patch(view, "/admin/frontend-edit?uid=#{intro.uid}")
      assert view.pid == pid
      await_selector(view, "#base-#{intro.uid}")
      refute has_element?(view, "##{@form}_form input[name='page[title]']")
    end

    @tag :capture_log
    test "an error in a field not shown here points to the full editor", %{conn: conn, page: page} do
      page |> Ecto.Changeset.change(uri: nil) |> Repo.update!()
      {view, _html} = field_editor(conn, page)

      view |> form("##{@form}_form", %{"page" => %{"title" => "Valid"}}) |> render_submit()
      assert_push_event(view, "b:submit", %{})
      view |> form("##{@form}_form", %{"page" => %{"title" => "Valid"}}) |> render_submit()
      assert_push_event(view, "b:frontend-edit", %{type: "save_failed"})
      assert has_element?(view, "[data-testid=frontend-edit-invalid] a[href='/admin/pages/update/#{page.id}']")
    end

    test "an unknown field says so", %{conn: conn, page: page} do
      {:ok, view, _html} = live(conn, "/admin/frontend-edit?field=Brando.Pages.Page:#{page.id}:nope")
      assert has_element?(view, ".frontend-editor.is-unavailable")
    end
  end
end
