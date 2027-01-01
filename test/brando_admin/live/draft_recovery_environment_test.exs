defmodule BrandoAdmin.DraftRecoveryEnvironmentTest do
  # Not async: registers a site and an environment, and clears the tenant cache, which is the node's
  use Brando.LiveCase, async: false

  import Brando.EditSessionEditors, only: [await: 1]
  import Brando.Test.EditSessionFlushes, only: [drafts: 1, edits: 1]

  alias Brando.Tenant
  alias Brando.Tenant.Registry

  setup do
    put_test_env(:tenancy_mode, :single)
    put_test_env(:site_key, "recovered")
    Tenant.Cache.clear()
    on_exit(fn -> Tenant.Cache.clear() end)

    {:ok, site} =
      Registry.create_site(%{
        name: "Recovered",
        key: "recovered",
        languages: ["en"],
        default_language: "en",
        status: :active
      })

    {:ok, site: site, environment: tenant_environment!(site, "production", rows: false)}
  end

  test "a page left open stores nothing in an environment made again with the same keys", c do
    {view, _html} = live_form(c.conn, "/admin/pages/create")
    type(view, "Typed before")
    assert [%{id: id}] = drafts(c.current_user)
    settle(view)
    assert render(view) =~ "Recovery copy saved at"

    {:ok, _} = Registry.delete_environment(c.environment)
    {:ok, _} = Registry.create_environment(c.site, %{name: "production", key: "production", live: true})

    type(view, "Typed after")
    assert [%{id: ^id} = draft] = drafts(c.current_user)
    assert edits(draft) == %{["title"] => %{"title" => "Typed before"}}
    settle(view)
    assert view |> element("[data-testid=draft-status]") |> render() =~ "copy them before you leave"
    kill_live(view)

    # What was typed is there to read, and no more
    {view, _html} = live_form(c.conn, "/admin/pages/create")
    view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
    assert view |> element("[data-testid=draft-panel]") |> render() =~ "Typed before"
    assert has_element?(view, "[data-testid=draft-review-only]")
    refute has_element?(view, "[data-testid=draft-panel] button[phx-click=draft_restore]")
    view |> with_target(cid_of(view, "#page_form-el")) |> render_hook("draft_restore", %{"id" => id})
    assert [%{id: ^id}] = drafts(c.current_user)
    assert form_params(render(view), "#page_form_form")["page"]["title"] in [nil, ""]
  end

  # Another environment is copied over this one, with an entry by the same ID in
  # it, while a page sleeps with typing the server never had
  test "what a page typed before the content was replaced is offered to look at, and put nowhere", c do
    prefix = Tenant.prefix(c.site, c.environment)
    page = Factory.insert(:page, [creator: c.current_user, title: "Before", uri: "before"], prefix: prefix)
    path = "/admin/pages/update/#{page.id}"
    {view, _html} = live_form(c.conn, path)
    html = render(view)
    kill_live(view)

    :ok = Registry.put_content_id(prefix, Ecto.UUID.generate())
    Repo.update!(Ecto.Changeset.change(page, title: "Copied over", uri: "copied-over"))

    {view, _html} = live_form(c.conn, path)

    typed = [
      typed_input("page[title]", "Typed asleep"),
      typed_input("entry_block[block][description]", "Block typed asleep", in: {"gone", "blocks"})
    ]

    page_returns(view, html, "page_form", typed)
    assert form_params(render(view), "#page_form_form")["page"]["title"] == "Copied over"

    # The page has let go of it, and sends the next typing with the new form
    assert [draft] = drafts(c.current_user)
    assert_push_event(view, "b:recovery", %{stored: _number})
    assert %{["title"] => %{"title" => "Typed asleep"}, ["blocks", "blocks", "gone"] => _} = edits(draft)
    html = render(view)
    view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
    panel = view |> element("[data-testid=draft-panel]") |> render()
    assert panel =~ "Typed asleep" and panel =~ "Block typed asleep"
    assert has_element?(view, "[data-testid=draft-review-only]")
    refute has_element?(view, "[data-testid=draft-panel] button[phx-click=draft_restore]")
    kill_live(view)

    {view, _html} = live_form(c.conn, path)
    page_returns(view, html, "page_form", [typed_input("page[uri]", "typed-since")])
    assert %{"title" => "Copied over", "uri" => "typed-since"} = form_params(render(view), "#page_form_form")["page"]
  end

  test "what a tab from before the content was replaced hands over is put nowhere either", c do
    prefix = Tenant.prefix(c.site, c.environment)
    page = Factory.insert(:page, [creator: c.current_user, title: "Before", uri: "before"], prefix: prefix)
    before = open_tab(c.conn, page, "tab-a")
    :ok = Registry.put_content_id(prefix, Ecto.UUID.generate())
    Repo.update!(Ecto.Changeset.change(page, title: "Copied over"))

    view = open_tab(c.conn, page, "tab-b")
    view |> element(~s([data-testid="tab-notice"] button[phx-click="brando_tab_claim"])) |> render_click()
    assert_push_event(before, "b:recovery", %{release: true}, 5_000)
    hand_typing(before, "page_form", [typed_input("page[title]", "Typed before")])
    await(fn -> not has_element?(view, "#page_form_form[inert]") end)
    settle(view)
    assert form_params(render(view), "#page_form_form")["page"]["title"] == "Copied over"
    assert [draft] = drafts(c.current_user)
    assert edits(draft) == %{["title"] => %{"title" => "Typed before"}}
    assert has_element?(view, "[data-testid=draft-notice]")
  end

  # The entry and its revision are others by the same IDs
  test "a revision isn't activated from a working copy of what was there before", c do
    prefix = Tenant.prefix(c.site, c.environment)
    page = Factory.insert(:page, [creator: c.current_user, title: "Before", uri: "before"], prefix: prefix)
    {view, _html} = live_form(c.conn, "/admin/pages/update/#{page.id}")
    view |> with_target(cid_of(view, "#page_form-el")) |> render_hook("store_revision", %{})
    await(fn -> match?({:ok, [_]}, Brando.Revisions.list_revision_metadata(Brando.Pages.Page, page.id)) end)
    view = open_revision(view, 0)
    type(view, "Typed in the copy")
    assert [%{id: id, copy_id: copy}] = drafts(c.current_user)
    assert copy

    :ok = Registry.put_content_id(prefix, Ecto.UUID.generate())
    Repo.update!(Ecto.Changeset.change(page, title: "Copied over"))
    in_drawer(view, "activate_revision", %{"value" => 0})
    assert_push_event(view, "b:alert", %{message: "This environment's content was replaced" <> _})
    assert Repo.reload!(page).title == "Copied over"
    assert [%{id: ^id, copy_id: ^copy} = draft] = drafts(c.current_user)
    assert edits(draft) == %{["title"] => %{"title" => "Typed in the copy"}}

    # Its address has no copy any more
    kill_live(view)
    {view, _html} = live_form(c.conn, "/admin/pages/update/#{page.id}?revision=0&copy=#{copy}")
    settle(view)
    refute has_element?(view, "[data-testid=working-copy-notice]")
    assert form_params(render(view), "#page_form_form")["page"]["title"] == "Copied over"
    assert [%{id: ^id, content_id: content} = ^draft] = drafts(c.current_user)
    refute {:ok, content} == Registry.content_id(prefix)

    view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
    assert view |> element("[data-testid=draft-panel]") |> render() =~ "Typed in the copy"
    assert has_element?(view, "[data-testid=draft-review-only]")
    refute has_element?(view, "[data-testid=draft-panel] button[phx-click=draft_restore]")
  end

  defp open_tab(conn, page, tab) do
    params = %{"brando_tab" => tab, "brando_tab_seq" => System.unique_integer([:monotonic, :positive])}
    {view, _html} = conn |> put_connect_params(params) |> live_form("/admin/pages/update/#{page.id}")
    view
  end

  # LiveView draws the page again without telling which form it had
  test "a page that says itself which content its typing is of is believed", c do
    {view, _html} = live_form(c.conn, "/admin/pages/create")
    [token] = view |> render() |> Floki.parse_document!() |> Floki.attribute("input[name=__entry_draft]", "value")
    kill_live(view)
    :ok = Registry.put_content_id(Tenant.prefix(c.site, c.environment), Ecto.UUID.generate())

    {view, _html} = live_form(c.conn, "/admin/pages/create")
    hand_typing(view, "page_form", [typed_input("page[title]", "Typed asleep")], token)
    settle(view)
    assert form_params(render(view), "#page_form_form")["page"]["title"] in [nil, ""]
    assert [draft] = drafts(c.current_user)
    assert edits(draft) == %{["title"] => %{"title" => "Typed asleep"}}
  end

  # A settings screen goes on to the entry of another content language, and what
  # its page typed in the first one says so
  test "what was typed in another entry before the content was replaced is that one's", c do
    prefix = Tenant.prefix(c.site, c.environment)

    [first, second] =
      for title <- ~w(First Second), do: Factory.insert(:page, [creator: c.current_user, title: title], prefix: prefix)

    {view, html} = live_form(c.conn, "/admin/pages/update/#{second.id}")
    kill_live(view)
    :ok = Registry.put_content_id(prefix, Ecto.UUID.generate())

    {view, _html} = live_form(c.conn, "/admin/pages/update/#{second.id}")
    typed = [Map.put(typed_input("page[title]", "Typed asleep"), "entry", to_string(first.id))]
    page_returns(view, html, "page_form", typed)
    refute has_element?(view, "[data-testid=draft-notice]")
    assert [%{entry_id: id} = draft] = drafts(c.current_user)
    assert {id, edits(draft)} == {first.id, %{["title"] => %{"title" => "Typed asleep"}}}

    {view, _html} = live_form(c.conn, "/admin/pages/update/#{first.id}")
    view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
    assert view |> element("[data-testid=draft-panel]") |> render() =~ "Typed asleep"
    assert has_element?(view, "[data-testid=draft-review-only]")
  end

  defp type(view, title) do
    params = %{"page" => %{"title" => title}, "_target" => ["page", "title"]}
    view |> element("#page_form_form") |> render_change(params)
  end
end
