defmodule BrandoAdmin.OneTabPerUserTest do
  # One editor, two tabs on one entry, through real LiveViews: one tab edits
  # at a time (`BrandoAdmin.LiveView.Form.Tabs`).
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1, await: 2]
  import Brando.Test.EditSessionFlushes, only: [flush_all: 0, stored_edits: 1]

  alias Brando.Pages.Page

  setup %{current_user: me, conn: conn} do
    page = Factory.insert(:page, creator: me, title: "Om oss", uri: "om-oss-#{System.unique_integer([:positive])}")
    path = "/admin/pages/update/#{page.id}"
    a = open(conn, path, "tab-a")
    %{page: page, path: path, a: a}
  end

  # A browser tab: its id is in sessionStorage and goes with every join,
  # which it counts.
  defp open(conn, path, tab), do: open_form(conn, path, tab, "page_form")

  defp open_form(conn, path, tab, id) do
    params = %{"brando_tab" => tab, "brando_tab_seq" => System.unique_integer([:monotonic, :positive])}
    {view, _html} = conn |> Phoenix.LiveViewTest.put_connect_params(params) |> live_form(path, id)
    view
  end

  defp form_assigns(view) do
    {components, _, _} = :sys.get_state(view.pid).components

    Enum.find_value(components, fn
      {_cid, {BrandoAdmin.Components.Form, _id, assigns, _private, _prints}} -> assigns
      _ -> nil
    end)
  end

  defp mode(view), do: :sys.get_state(view.pid).socket.assigns.tab_access.mode

  defp form(view), do: with_target(view, cid_of(view, "#page_form-el"))

  defp type(view, field, value) do
    params =
      view
      |> render()
      |> form_params("#page_form_form")
      |> put_in(["page", field], value)
      |> Map.put("_target", ["page", field])

    view |> element("#page_form_form") |> render_change(params)
  end

  defp edit(view, field, value) do
    view |> form() |> render_hook("focus", %{"field" => "page[#{field}]"})
    type(view, field, value)
    view |> form() |> render_hook("blur", %{"field" => "page[#{field}]"})
  end

  defp field(view, field), do: Ecto.Changeset.get_field(form_assigns(view).form.source, field)

  # Its browser sends what it holds: what it hasn't heard is stored
  defp answer(view, typed \\ []), do: hand_typing(view, "page_form", typed)

  defp claim(view),
    do: view |> element(~s([data-testid="tab-notice"] button[phx-click="brando_tab_claim"])) |> render_click()

  # `to` presses Edit here, and `from`'s browser is asked for what it has typed.
  defp take_over(to, from, typed \\ []) do
    claim(to)
    assert_released(from)
    answer(from, typed)
    await_mode(to, :editing)
    settle(to)
  end

  defp notice(view, mode), do: has_element?(view, ~s([data-testid="tab-notice"][data-mode="#{mode}"]))

  # A claim, an opened tab or a closed one reaches the user's other tabs
  # through the presence process, which takes the whole run's presence
  # changes one at a time, each admin URL's with a user lookup (it fails, and
  # logs, for a view of an async test). On CI a release came after more than
  # a second, behind hundreds of those.
  @presence_wait 5_000

  # The tab that edited was told another claimed
  defp assert_released(view), do: assert_push_event(view, "b:recovery", %{release: true}, @presence_wait)

  defp await_mode(view, mode), do: await(fn -> mode(view) == mode end, div(@presence_wait, 20))

  @tag :capture_log
  test "Edit here closes a comparison in the tab that stopped editing", c do
    b = open(c.conn, c.path, "tab-b")
    c.a |> element("button[phx-click*='review_entry']") |> render_click()
    Brando.Test.await_selector(c.a, "#page_form-impact [phx-value-mode=push_submit]")
    take_over(b, c.a)
    refute has_element?(c.a, "#page_form-impact")
  end

  test "a tab opened alone edits", c do
    assert mode(c.a) == :editing
    refute has_element?(c.a, ~s([data-testid="tab-notice"]))
    refute has_element?(c.a, "#page_form_form[inert]")
  end

  test "the second tab shows the notice, and changes nothing", c do
    b = open(c.conn, c.path, "tab-b")

    assert mode(b) == :waiting
    assert notice(b, "waiting")
    assert has_element?(b, "#page_form_form[inert]")
    assert mode(c.a) == :editing

    # What gets through anyway is ignored
    type(b, "title", "Om oss, B")
    assert field(b, :title) == "Om oss"
    settle(c.a)
    assert field(c.a, :title) == "Om oss"
  end

  test "Edit here hands editing over, with the unsaved fields and what was on its way", c do
    b = open(c.conn, c.path, "tab-b")
    edit(c.a, "title", "Om oss, A")
    await(fn -> field(b, :title) == "Om oss, A" end)
    flush_all()
    assert stored_edits(c.current_user) == %{["title"] => %{"title" => "Om oss, A"}}

    claim(b)
    assert_released(c.a)
    # typed as B took over: A applies nothing any more, B does
    answer(c.a, [typed_input("page[css_classes]", "wide")])

    await_mode(b, :editing)
    await_mode(c.a, :released)
    settle(b)

    assert notice(c.a, "released")
    assert has_element?(c.a, "#page_form_form[inert]")
    refute has_element?(b, ~s([data-testid="tab-notice"]))
    refute has_element?(b, "#page_form_form[inert]")

    # B goes on with A's work, which is in one draft and not on offer
    assert {field(b, :title), field(b, :css_classes)} == {"Om oss, A", "wide"}
    refute has_element?(b, ~s([data-testid="draft-notice"]))
    flush_all()

    assert stored_edits(c.current_user) == %{
             ["title"] => %{"title" => "Om oss, A"},
             ["css_classes"] => %{"css_classes" => "wide"}
           }

    # B edits and saves; A follows, and doesn't save
    edit(b, "uri", "om-oss-b")
    await(fn -> field(c.a, :uri) == "om-oss-b" end)
    type(c.a, "uri", "om-oss-a")
    assert field(c.a, :uri) == "om-oss-b"
  end

  # A cleared required title doesn't cast, and the field sync leaves it out:
  # it goes over as it was typed.
  test "the tab that takes over says that the other one's work isn't saved", c do
    edit(c.a, "title", "Unsaved")
    flush_all()
    b = open(c.conn, c.path, "tab-b")
    take_over(b, c.a)
    assert field(b, :title) == "Unsaved"
    assert has_element?(b, ".draft-save-label", "Unsaved changes")
    refute has_element?(b, "[data-testid=draft-status]", "No unsaved changes")
  end

  test "a value typed that didn't cast goes over", c do
    b = open(c.conn, c.path, "tab-b")
    view = c.a
    view |> form() |> render_hook("focus", %{"field" => "page[title]"})
    type(view, "title", "")
    assert field(b, :title) == "Om oss"

    take_over(b, c.a, [typed_input("page[title]", "")])

    await(fn -> b |> render() |> form_params("#page_form_form") |> get_in(["page", "title"]) == "" end)
    assert Keyword.has_key?(form_assigns(b).form.source.errors, :title)
  end

  # A revision loaded as a working copy is in a session of its own, which the
  # tab that takes over goes on in.
  test "a revision's working copy goes over as a working copy", c do
    entry = Page |> Brando.Repo.get!(c.page.id) |> Brando.Repo.preload(Brando.Blueprint.preloads_for(Page))
    {:ok, revision} = Brando.Revisions.create_revision(entry, c.current_user)
    b = open(c.conn, c.path, "tab-b")

    drawer = cid_of(c.a, "#page_form-revisions-drawer-tab-activity")
    c.a |> with_target(drawer) |> render_hook("select_revision", %{"revision" => revision.revision})
    await(fn -> form_assigns(c.a).working_copy == revision.revision end)

    take_over(b, c.a)

    await(fn -> form_assigns(b).working_copy == revision.revision end)
    assert "copy-" <> _ = form_assigns(b).private_session
    assert form_assigns(b).private_session == form_assigns(c.a).private_session
  end

  test "what was typed in a working copy that comes too late goes in no entry", c do
    entry = Page |> Brando.Repo.get!(c.page.id) |> Brando.Repo.preload(Brando.Blueprint.preloads_for(Page))
    {:ok, revision} = Brando.Revisions.create_revision(entry, c.current_user)
    b = open(c.conn, c.path, "tab-b")
    drawer = cid_of(c.a, "#page_form-revisions-drawer-tab-activity")
    c.a |> with_target(drawer) |> render_hook("select_revision", %{"revision" => revision.revision})
    await(fn -> form_assigns(c.a).working_copy == revision.revision end)

    claim(b)
    assert_released(c.a)
    # it has waited long enough
    timer = :sys.get_state(b.pid).socket.assigns.tab_access.timer
    send(b.pid, {BrandoAdmin.LiveView.Form.Tabs, :handover_timeout, timer})
    await_mode(b, :editing)

    page = c.a |> render() |> form_params("#page_form_form") |> Map.get("__entry_draft")
    hand_typing(c.a, "page_form", [typed_input("page[title]", "In the copy")], page)
    Brando.Test.await_selector(b, "[data-testid=draft-notice]")
    assert form_assigns(b).working_copy == nil
    assert field(b, :title) == "Om oss"
  end

  test "Take editing back goes the other way", c do
    b = open(c.conn, c.path, "tab-b")
    claim(b)
    assert_released(c.a)
    answer(c.a)
    await_mode(b, :editing)
    await_mode(c.a, :released)

    claim(c.a)
    assert_released(b)
    answer(b)
    await_mode(c.a, :editing)
    await_mode(b, :released)
    settle(c.a)

    refute has_element?(c.a, ~s([data-testid="tab-notice"]))
    assert notice(b, "released")
  end

  test "closing the editing tab leaves the other one waiting", c do
    b = open(c.conn, c.path, "tab-b")
    assert mode(b) == :waiting

    kill_live(c.a)
    await(fn -> b |> render() |> String.contains?("The other tab was closed") end, div(@presence_wait, 20))

    assert mode(b) == :waiting
    assert has_element?(b, "#page_form_form[inert]")

    # Edit here: no tab to hand over
    claim(b)
    await_mode(b, :editing)
  end

  # A reconnect the server hasn't noticed yet: the old process is still
  # there. The new one is the tab, and the old one edits nothing.
  test "a tab that reconnects while its old process is still there keeps editing", c do
    a2 = open(c.conn, c.path, "tab-a")

    assert mode(a2) == :editing
    await_mode(c.a, :released)
  end

  # A new entry's first save patches the form to its update route, and the
  # tab claims then: connect params are gone after mount.
  test "a create form patched to the update route takes part", c do
    {view, _} =
      c.conn
      |> Phoenix.LiveViewTest.put_connect_params(%{"brando_tab" => "tab-new"})
      |> live_form("/admin/pages/create")

    render_patch(view, c.path)
    assert mode(view) == :waiting
    assert mode(c.a) == :editing
  end

  test "a reconnect with offline edits, after another tab took over, is kept for the editor to take", c do
    b = open(c.conn, c.path, "tab-b")
    take_over(b, c.a)

    # A goes offline, and comes back as a new process with the same tab id,
    # with the title typed while offline.
    html = render(c.a)
    kill_live(c.a)
    a = open(c.conn, c.path, "tab-a")
    # its old process is gone: it opens as a tab beside the one that edits
    assert mode(a) == :waiting

    page_returns(a, html, "page_form", [typed_input("page[title]", "Typed offline")])
    assert_push_event(a, "b:recovery", %{forget: [_]})
    assert field(a, :title) == "Om oss"

    # B offers it; nothing was applied or saved
    await(fn -> has_element?(b, ~s([data-testid="draft-notice"])) end)
    b |> element(~s([data-testid="draft-notice"] button[phx-click="draft_open"])) |> render_click()
    assert b |> element(~s([data-testid="draft-panel"])) |> render() =~ "Typed offline"
    assert field(b, :title) == "Om oss"
    assert Brando.Repo.get!(Page, c.page.id).title == "Om oss"
  end

  test "typing that can't be kept for the editor stays with its page, which says so", c do
    b = open(c.conn, c.path, "tab-b")
    take_over(b, c.a)
    # Deleted for good, by somebody else
    Brando.Repo.delete!(c.page)
    typed = typed_input("page[title]", "Typed offline")
    answer(c.a, [typed])
    assert_push_event(c.a, "b:recovery", %{forget: [], hold: [^typed]})
    assert_push_event(c.a, "b:alert", %{type: "error"})
    assert stored_edits(c.current_user) == %{}
  end

  # The page tries again by itself
  test "typing that couldn't be kept for the editor is when it can be", c do
    b = open(c.conn, c.path, "tab-b")
    take_over(b, c.a)
    Brando.Repo.delete!(c.page)
    typed = typed_input("page[title]", "Typed offline")
    answer(c.a, [typed])
    assert_push_event(c.a, "b:alert", %{id: "unstored"})

    Brando.Repo.insert!(c.page)
    c.a |> form() |> render_hook("unstored", %{"inputs" => [typed], "push" => 1_000, "part" => true})
    key = typed["key"]
    assert_push_event(c.a, "b:recovery", %{forget: [^key], hold: []})
    assert stored_edits(c.current_user) == %{["title"] => %{"title" => "Typed offline"}}
  end

  test "a value no draft may hold is stored nowhere, and stays with its page", c do
    entry = Brando.Repo.insert!(%Brando.SelectCreateTest.Category{title: "Original", note: "Stored"})
    path = "/admin/categories/update/#{entry.id}"
    [a, b] = for tab <- ["category-a", "category-b"], do: open_form(c.conn, path, tab, "category_form")
    b |> element(~s([data-testid="tab-notice"] button[phx-click="brando_tab_claim"])) |> render_click()
    assert_released(a)
    hand_typing(a, "category_form", [])
    await_mode(b, :editing)

    [title, note] = typed = for name <- ~w(title note), do: typed_input("category[#{name}]", "Typed offline")
    title_key = title["key"]
    hand_typing(a, "category_form", typed)
    assert_push_event(a, "b:recovery", %{forget: [^title_key], hold: [^note]})
    assert stored_edits(c.current_user) == %{["title"] => %{"title" => "Typed offline"}}
  end

  test "the tab that takes over has the picks made with the options still open", c do
    alias Brando.Content.ModuleSet

    hero = Factory.insert(:module, name: "Hero", namespace: "general")
    set = Brando.Repo.insert!(%ModuleSet{title: "Set", creator_id: c.current_user.id})
    path = "/admin/config/content/module_sets/update/#{set.id}"

    [a, b] = for tab <- ["set-a", "set-b"], do: open_form(c.conn, path, tab, "module_set_form")
    a |> element("#module_set_module_set_modules-field-base button.button-edit") |> render_click()
    a |> element("button.multiselect-option[value='#{hero.id}']") |> render_click()

    b |> element(~s([data-testid="tab-notice"] button[phx-click="brando_tab_claim"])) |> render_click()
    assert_released(a)
    hand_typing(a, "module_set_form", [])
    await_mode(b, :editing)
    settle(b)

    picked =
      for {_, %{"module_id" => id}} <-
            b |> render() |> form_params("#module_set_form_form") |> get_in(["module_set", "module_set_modules"]) || %{},
          do: String.to_integer(id)

    assert picked == [hero.id]
  end

  # The preview recovers with the form, which a tab that doesn't edit
  # recovers without applying it.
  test "a tab that doesn't edit gets its live preview back after a reconnect", c do
    b = open(c.conn, c.path, "tab-b")
    take_over(b, c.a)
    await_mode(c.a, :released)

    c.a |> element("button[phx-click=toggle_preview_targets]") |> render_click()
    c.a |> element("button.preview-choice", "Blocks") |> render_click()
    html = await_selector(c.a, "iframe[src*='__livepreview']")
    [key] = Regex.run(~r/__livepreview\?key=([A-Za-z0-9_-]+)/, html, capture: :all_but_first)
    on_exit(fn -> Brando.LivePreview.cleanup_cache(key) end)

    kill_live(c.a)
    a = open(c.conn, c.path, "tab-a")
    refute mode(a) == :editing
    [target] = a |> render() |> Floki.parse_document!() |> Floki.attribute("#live-preview-recovery", "phx-target")

    a
    |> with_target(String.to_integer(target))
    |> render_hook("recover_live_preview_state", %{"live_preview" => %{"cache_key" => key}})

    assert form_assigns(a).live_preview_recovery_pending?

    a |> form() |> render_hook("recover_form", recovery_params(html, "#page_form_form"))
    refute form_assigns(a).live_preview_recovery_pending?
  end

  test "an upload finishing in a tab that edits no more stays in the library", c do
    b = open(c.conn, c.path, "tab-b")
    claim(b)
    assert_released(c.a)
    answer(c.a)
    await_mode(c.a, :released)

    image = Factory.insert(:image)
    @endpoint.subscribe("user:#{c.current_user.id}")

    send(c.a.pid, {:asset_ready, %{"kind" => "entry_field", "field" => "meta_image"}, image})

    assert_receive %Phoenix.Socket.Broadcast{event: "toast", payload: %{payload: message}}
    assert message =~ "library"
    settle(c.a)
    refute Ecto.Changeset.get_field(form_assigns(c.a).form.source, :meta_image_id) == image.id
  end
end
