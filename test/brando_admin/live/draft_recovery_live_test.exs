defmodule BrandoAdmin.DraftRecoveryLiveTest do
  # An editor's unsaved work on the page form: the notice, the table of what
  # there is, the review, restoring, discarding, starting fresh, and what a
  # save does to it. The work is typed into the form and stored by its edit
  # session. Whole copies that an earlier release wrote are put in the database
  # as it left them. What only a browser can show (offline typing, clipboard,
  # downloads) is in e2e/playwright/tests/pages/drafts.spec.js.
  use Brando.LiveCase, async: true

  import Brando.Test.EditSessionFlushes, only: [flush_all: 0, stored_edits: 1]
  import Ecto.Query, only: [from: 2]

  alias Brando.Drafts
  alias Brando.Drafts.EntryDraft
  alias Brando.Drafts.Modules
  alias Brando.Pages.Page
  alias Brando.Test.Users

  @create "/admin/pages/create"

  defp identity(user, entry_id), do: Drafts.identity(Page, entry_id, user.id)

  defp mount(conn, path \\ @create) do
    {view, _html} = live_form(conn, path)
    view
  end

  # Types into the main fields, and waits until that is stored
  defp type(view, fields) do
    for {field, value} <- fields do
      params = %{"page" => %{field => value}, "_target" => ["page", field]}
      view |> element("#page_form_form") |> render_change(params)
    end

    flush_all()
    render(view)
  end

  # The editor's page is gone, and they come back to it later
  defp come_back(conn, view, path \\ @create) do
    kill_live(view)
    mount(conn, path)
  end

  defp page(user, attrs \\ []), do: Factory.insert(:page, [creator: user, title: "Saved", uri: "saved"] ++ attrs)
  defp loaded(page), do: Page |> Brando.Blueprint.EntryQuery.get(page.id) |> elem(1)
  defp path(page), do: "/admin/pages/update/#{page.id}"

  # A whole copy as an earlier release wrote it
  defp old_copy(user, main, opts \\ []) do
    entry = opts[:entry] || %Page{}
    blocks = opts[:blocks] || %{"blocks" => []}
    payload = %{"main" => main, "blocks" => blocks, "transformers" => %{}, "modules" => Modules.manifest(blocks)}
    version = Brando.Blueprint.Snapshot.get_current_version(Page)

    {:ok, copy} =
      Drafts.write(identity(user, entry.id), Ecto.UUID.generate(), 1, payload, Drafts.fingerprint(entry), version)

    copy
  end

  defp save(view) do
    view |> element("#page_form_form") |> render_submit(%{})
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit(%{})
  end

  defp notice?(view), do: has_element?(view, "[data-testid=draft-notice]")
  defp panel(view), do: view |> element("[data-testid=draft-panel]") |> render()

  defp open_notice(view), do: view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
  defp open_panel(view), do: view |> element(".draft-save-history") |> render_click()
  defp press(view, event), do: view |> element("[data-testid=draft-panel] button[phx-click=#{event}]") |> render_click()

  defp restore(view) do
    open_notice(view)
    press(view, "draft_restore")
    flush_all()
    render(view)
  end

  defp rows(view), do: view |> render() |> Floki.parse_document!() |> Floki.find(".draft-copy-table tbody tr")

  defp select(view, title),
    do: view |> element("[data-testid=draft-panel] .draft-copy-table button", title) |> render_click()

  defp field(view, name), do: view |> render() |> form_params("#page_form_form") |> get_in(["page", name])
  defp status(view), do: view |> element("[data-testid=draft-status]") |> render()

  describe "work the session has stored" do
    test "of a new page is offered to its author alone, restored once and gone when saved", %{
      conn: conn,
      current_user: user
    } do
      view = mount(conn)
      type(view, %{"title" => "Autumn campaign", "uri" => "autumn-campaign"})
      assert status(view) =~ "Recovery copy saved at"

      other = log_in_user(Phoenix.ConnTest.build_conn(), Users.insert_user(role: :superuser))
      refute other |> mount() |> notice?()

      view = come_back(conn, view)
      assert field(view, "title") in [nil, ""]
      restore(view)
      assert {field(view, "title"), field(view, "uri")} == {"Autumn campaign", "autumn-campaign"}
      refute has_element?(view, "[data-testid=draft-panel]")
      refute notice?(view)

      save(view)
      assert_redirect(view, 5_000)
      flush_all()
      assert Repo.get_by!(Page, uri: "autumn-campaign").title == "Autumn campaign"
      assert stored_edits(user) == %{}
      refute conn |> mount() |> notice?()
    end

    test "of a new page is named, and goes right in", %{conn: conn} do
      view = mount(conn)
      type(view, %{"title" => "Autumn campaign", "uri" => "autumn-campaign"})
      view = come_back(conn, view)
      notice = view |> element("[data-testid=draft-notice]") |> render()
      assert notice =~ "You’ve started a new page: “Autumn campaign”"
      assert notice =~ ~r/It is from (to|yester)day at \d\d:\d\d, and isn’t saved\./

      view |> element("[data-testid=draft-notice] button", "Continue") |> render_click()
      flush_all()
      render(view)
      assert {field(view, "title"), field(view, "uri")} == {"Autumn campaign", "autumn-campaign"}
      refute notice?(view) or has_element?(view, "[data-testid=draft-panel]")
    end

    test "of a saved page shows only what was changed, beside what is saved now", %{conn: conn, current_user: user} do
      page = page(user)
      view = mount(conn, path(page))
      type(view, %{"title" => "Mine"})
      assert stored_edits(user) == %{["title"] => %{"title" => "Mine"}}

      kill_live(view)
      Repo.update!(Ecto.Changeset.change(page, title: "Saved since", uri: "moved"))
      view = mount(conn, path(page))
      notice = view |> element("[data-testid=draft-notice]") |> render()
      assert notice =~ ~r/You have unsaved changes from (to|yester)day at \d\d:\d\d\./
      open_notice(view)
      review = panel(view)
      assert review =~ "Mine" and review =~ "Saved since"
      assert view |> element("[data-testid=draft-saved-since]") |> render() =~ "Title"

      press(view, "draft_restore")
      assert {field(view, "title"), field(view, "uri")} == {"Mine", "moved"}
    end

    test "is discarded for good, and dismissed without being lost", %{conn: conn, current_user: user} do
      page = page(user)
      view = mount(conn, path(page))
      type(view, %{"title" => "Mine"})

      view = come_back(conn, view, path(page))
      view |> element("[data-testid=draft-notice] button[phx-click=draft_dismiss]") |> render_click()
      refute notice?(view)

      view = come_back(conn, view, path(page))
      refute notice?(view)
      open_panel(view)
      assert length(rows(view)) == 1

      press(view, "draft_discard")
      refute has_element?(view, "[data-testid=draft-panel]")
      view = come_back(conn, view, path(page))
      refute has_element?(view, ".draft-save-history")
      assert stored_edits(user) == %{}
    end

    test "two new pages with the same content are two choices, and discarding one leaves the other", %{conn: conn} do
      view = mount(conn)
      type(view, %{"title" => "Same"})
      view = come_back(conn, view)
      type(view, %{"title" => "Same"})
      view = come_back(conn, view)

      open_notice(view)
      assert length(rows(view)) == 2
      press(view, "draft_discard")
      open_notice(view)
      assert length(rows(view)) == 1
      press(view, "draft_restore")
      assert field(view, "title") == "Same"
    end

    test "of the first of several restores wins", %{conn: conn, current_user: user} do
      page = page(user)
      view = mount(conn, path(page))
      type(view, %{"title" => "Mine"})
      kill_live(view)

      first = mount(conn, path(page))
      open_notice(first)
      offered = Drafts.offers(identity(user, page.id)).drafts
      press(first, "draft_restore")
      flush_all()

      assert [draft] = offered
      assert {:error, _} = Drafts.take(draft, Ecto.UUID.generate())
      assert {:error, _} = Drafts.discard(draft)
      assert stored_edits(user) == %{["title"] => %{"title" => "Mine"}}
    end

    @tag :capture_log
    test "is kept through a refused save, and offered again", %{conn: conn, current_user: user} do
      view = mount(conn)
      type(view, %{"title" => "Work surviving a rejected save", "status" => "published", "uri" => ""})
      save(view)
      assert has_element?(view, ".field-errors .field-error")
      flush_all()
      assert %{["title"] => _} = stored_edits(user)

      view = come_back(conn, view)
      restore(view)
      assert field(view, "title") == "Work surviving a rejected save"
    end

    test "that can't be shown to an editor any more is not", %{conn: conn, current_user: user} do
      page = page(user)
      view = mount(conn, path(page))
      type(view, %{"title" => "Mine"})
      kill_live(view)

      user |> Ecto.Changeset.change(role: :user) |> Repo.update!()
      view = mount(conn, path(page))
      refute notice?(view)
      refute has_element?(view, ".draft-save-history")
      assert %{["title"] => _} = stored_edits(user)
    end

    test "is taken from an open review when the editor's rights go", %{conn: conn, current_user: user} do
      page = page(user)
      view = mount(conn, path(page))
      type(view, %{"title" => "Mine"})
      view = come_back(conn, view, path(page))
      open_notice(view)
      assert panel(view) =~ "Mine"

      ignore_authority_news(view)
      user |> Ecto.Changeset.change(role: :user) |> Repo.update!()
      Phoenix.LiveView.send_update(view.pid, BrandoAdmin.Components.Form, id: "page_form", event: "recheck_reads")
      settle(view)
      refute has_element?(view, "[data-testid=draft-panel]")
    end

    test "starting fresh opens a blank form and keeps it", %{conn: conn} do
      view = mount(conn)
      type(view, %{"title" => "Autumn campaign"})
      view = come_back(conn, view)
      open_notice(view)
      press(view, "draft_clean")
      assert_redirect(view, @create)

      view = mount(conn)
      assert field(view, "title") in [nil, ""]
      refute notice?(view)
      open_panel(view)
      assert length(rows(view)) == 1
    end
  end

  # The session is still there, as after a reload, with what they had not saved
  test "a page that opens with its editor's unsaved work in the form says so", %{conn: conn, current_user: user} do
    page = page(user)
    bob = Phoenix.ConnTest.build_conn() |> log_in_user(Users.insert_user(role: :superuser)) |> mount(path(page))
    view = mount(conn, path(page))
    params = %{"page" => %{"title" => "Mine"}, "_target" => ["page", "title"]}
    view |> element("#page_form_form") |> render_change(params)
    kill_live(view)

    view = mount(conn, path(page))
    assert field(view, "title") == "Mine"
    assert view |> element(".draft-save-label") |> render() =~ "Unsaved changes"
    refute status(view) =~ "No unsaved changes"
    flush_all()
    settle(view)
    assert status(view) =~ "Recovery copy saved at"
    # It is none of Bob's
    assert status(bob) =~ "Somebody else has unsaved changes"
  end

  describe "a page that is back after its connection was lost" do
    test "keeps what it typed since its draft was discarded, and only that", %{conn: conn, current_user: user} do
      page = page(user)
      view = mount(conn, path(page))
      html = type(view, %{"title" => "Discarded"})
      view = come_back(conn, view, path(page))
      open_notice(view)
      press(view, "draft_discard")

      view = come_back(conn, view, path(page))
      page_returns(view, html, "page_form", [typed_input("page[uri]", "typed-since")])
      assert {field(view, "title"), field(view, "uri")} == {"Saved", "typed-since"}
      flush_all()
      assert stored_edits(user) == %{["uri"] => %{"uri" => "typed-since"}}
      refute notice?(view)
    end

    # The answer to its last keystroke never came
    test "and sends it again leaves the value a colleague has given the field since", %{conn: conn, current_user: user} do
      page = page(user)
      stamp = "#{Ecto.UUID.generate()}:1"
      bob = Phoenix.ConnTest.build_conn() |> log_in_user(Users.insert_user(role: :superuser)) |> mount(path(page))

      view = mount(conn, path(page))
      params = %{"page" => %{"title" => "Mine"}, "_target" => ["page", "title"], "__entry_operation" => stamp}
      view |> element("#page_form_form") |> render_change(params)
      flush_all()
      html = render(view)
      kill_live(view)
      type(bob, %{"title" => "Theirs"})

      view = mount(conn, path(page))
      page_returns(view, html, "page_form", [typed_input("page[title]", "Mine", stamp: stamp)])
      assert {field(view, "title"), field(bob, "title")} == {"Theirs", "Theirs"}
      flush_all()
      assert stored_edits(user) == %{}
    end

    test "has what a new page starts with, and can be saved", %{conn: conn} do
      view = mount(conn)
      html = type(view, %{"uri" => "autumn-campaign"})
      kill_live(view)

      view = mount(conn)

      typed =
        for {name, value} <- [title: "Autumn campaign", meta_title: "Autumn"], do: typed_input("page[#{name}]", value)

      page_returns(view, html, "page_form", typed)
      assert has_element?(view, "input[name='page[status]'][value=draft][checked]")
      assert field(view, "template") == "default.html"
      save(view)
      assert_redirect(view, 5_000)

      assert %{title: "Autumn campaign", meta_title: "Autumn", status: :draft, template: "default.html"} =
               Repo.get_by!(Page, uri: "autumn-campaign")
    end

    # A component of a site's own can draw a list that is one value of the entry.
    # Its items have only their places.
    test "is offered what it typed in an item of a list, and nothing of the list is lost", ctx do
      %{conn: conn, current_user: user} = ctx
      crumbs = for title <- ~w(One Two), do: %{"title" => title, "url" => "/" <> title}
      page = page(user, breadcrumbs: crumbs)
      view = mount(conn, path(page))
      html = render(view)
      kill_live(view)

      view = mount(conn, path(page))

      typed =
        for {name, value} <- [{"[1][title]", "Two, offline"}, {"[0][title]", "One, offline"}],
            do: Map.put(typed_input("page[breadcrumbs]#{name}", value), "rows", nil)

      page_returns(view, html, "page_form", typed)
      keys = Enum.map(typed, & &1["key"])
      assert_push_event(view, "b:recovery", %{forget: ^keys, hold: []})
      offline = for title <- ~w(One Two), do: %{"title" => title <> ", offline", "url" => "/" <> title}
      assert stored_edits(user) == %{["breadcrumbs"] => %{"breadcrumbs" => offline}}
      open_notice(view)
      for title <- ["One, offline", "Two, offline"], do: assert(panel(view) =~ title)
    end

    test "finds the entry its first save made, though it never heard so", %{conn: conn, current_user: user} do
      view = mount(conn)
      html = type(view, %{"title" => "Autumn campaign", "uri" => "autumn-campaign"})
      save(view)
      assert_redirect(view, 5_000)
      saved = Repo.get_by!(Page, uri: "autumn-campaign")

      view = mount(conn)
      form = with_target(view, cid_of(view, "#page_form-el"))
      render_hook(form, "recover_form", recovery_params(html, "#page_form_form"))
      hand_typing(view, "page_form", [typed_input("page[title]", "Autumn campaign, on")])
      assert_redirect(view, path(saved))
      assert [%{title: "Autumn campaign"}] = Repo.all(from(p in Page, where: p.uri == "autumn-campaign"))

      # What was typed since is in the entry, on offer
      flush_all()
      assert %{["title"] => %{"title" => "Autumn campaign, on"}} = stored_edits(user)
      view = mount(conn, path(saved))
      restore(view)
      assert field(view, "title") == "Autumn campaign, on"
    end

    test "stays open with what it typed when the entry its first save made is gone", %{conn: conn, current_user: user} do
      view = mount(conn)
      html = type(view, %{"title" => "Autumn campaign", "uri" => "autumn-campaign"})
      save(view)
      assert_redirect(view, 5_000)
      saved = Repo.delete!(Repo.get_by!(Page, uri: "autumn-campaign"))

      view = mount(conn)
      typed = typed_input("page[title]", "Autumn campaign, on")
      page_returns(view, html, "page_form", [typed])
      assert_push_event(view, "b:recovery", %{forget: [], hold: [^typed]})
      refute_redirected(view, path(saved))
      assert stored_edits(user) == %{}
    end
  end

  describe "whole copies from an earlier release" do
    test "are offered beside the new drafts, one of each alike, newest first", %{conn: conn, current_user: user} do
      page = page(user)
      entry = loaded(page)

      for index <- 1..3 do
        user
        |> old_copy(%{"title" => "Old #{index}", "uri" => "old"}, entry: entry)
        |> Ecto.Changeset.change(updated_at: DateTime.add(DateTime.utc_now(), -index * 60, :second))
        |> Repo.update!()
      end

      old_copy(user, %{"title" => "Old 1", "uri" => "old"}, entry: entry)
      view = mount(conn, path(page))
      type(view, %{"title" => "New"})
      view = come_back(conn, view, path(page))
      open_notice(view)

      titles = for row <- rows(view), do: row |> Floki.find(".draft-copy-title") |> Floki.text() |> String.trim()
      assert titles == ["New", "Old 1", "Old 2", "Old 3"]

      select(view, "Old 2")
      press(view, "draft_restore")
      assert field(view, "title") == "Old 2"
      refute notice?(view)
      open_panel(view)
      assert length(rows(view)) == 4
    end

    test "of an unsupported format can still be read and downloaded", %{conn: conn, current_user: user} do
      copy = old_copy(user, %{"title" => "Autumn campaign"})
      copy |> Ecto.Changeset.change(format_version: 999) |> Repo.update!()

      view = mount(conn)
      open_notice(view)
      press(view, "draft_restore")
      assert view |> element("[data-testid=draft-panel] [role=alert]") |> render() =~ "unsupported format"
      refute has_element?(view, "button[phx-click=draft_restore_compatible]")

      panel = Floki.parse_fragment!(panel(view))
      assert ["data:application/json;base64," <> encoded] = Floki.attribute(panel, "a[download]", "href")
      assert Base.decode64!(encoded) |> Jason.decode!() == copy.payload
      assert [{"pre", _, []}] = Floki.find(panel, ".draft-raw-content pre")
      # Tried once, it does not ask again
      refute conn |> come_back(view) |> notice?()
    end

    test "with a changed module ask for a review, and keep what was left out of the save", %{
      conn: conn,
      current_user: user
    } do
      {:ok, module} =
        Brando.Content.create_module(
          Factory.params_for(:module, vars: [%{key: "heading", label: "Heading", type: :string, value: "Default"}]),
          user
        )

      block = %{
        "type" => "module",
        "uid" => Brando.Utils.generate_uid(),
        "module_id" => module.id,
        "module_origin" => "local",
        "vars" => [%{"key" => "heading", "type" => "string", "value" => "A new season of ideas"}],
        "refs" => [],
        "children" => []
      }

      main = %{"title" => "Autumn campaign", "uri" => "autumn-campaign", "status" => "draft"}
      old_copy(user, main, blocks: %{"blocks" => [%{"block" => block}]})
      {:ok, _} = Brando.Content.update_module(module, %{vars: []}, user)

      view = mount(conn)
      open_notice(view)
      press(view, "draft_restore")
      assert has_element?(view, "[data-testid=draft-panel] [role=alert]")
      assert view |> element(".draft-block-issue pre") |> render() =~ "A new season of ideas"

      press(view, "draft_restore_compatible")
      assert field(view, "title") == "Autumn campaign"
      refute has_element?(view, ".entry-block")

      save(view)
      assert_redirect(view, 5_000)
      page = Repo.get_by!(Page, uri: "autumn-campaign")
      view = mount(conn, path(page))
      open_panel(view)
      assert view |> element(".draft-content-preview") |> render() =~ "A new season of ideas"
    end

    test "are closed by the save of what was restored, and one like the saved entry is not offered", ctx do
      %{conn: conn, current_user: user} = ctx
      page = page(user)
      entry = loaded(page)
      saved = BrandoAdmin.Components.Form.Drafts.saved_payload(Page, Page.__form__(:default), entry, user)
      same = old_copy(user, saved["main"], entry: entry)
      copy = old_copy(user, %{saved["main"] | "title" => "Restored"}, entry: entry)

      view = mount(conn, path(page))
      open_notice(view)
      assert length(rows(view)) == 1
      press(view, "draft_restore")
      save(view)
      assert_redirect(view, 5_000)

      assert Repo.get!(Page, page.id).title == "Restored"
      assert Enum.all?([same, copy], &Repo.get(EntryDraft, &1.id).resolved_at)
    end
  end

  test "two sites or accounts never meet each other's work", %{conn: conn, current_user: user} do
    page = page(user)
    old_copy(user, %{"title" => "Mine"}, entry: Repo.get!(Page, page.id))
    other = log_in_user(Phoenix.ConnTest.build_conn(), Users.insert_user(role: :superuser))
    refute other |> mount(path(page)) |> notice?()
    assert conn |> mount(path(page)) |> notice?()
    assert Repo.aggregate(from(d in EntryDraft, where: d.owner_id == ^user.id), :count) == 1
  end
end
