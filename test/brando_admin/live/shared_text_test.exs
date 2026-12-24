defmodule BrandoAdmin.SharedTextTest do
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1]
  import Brando.EditSessionRejoin, only: [await_joined: 2, kill_session: 1]
  import Brando.Test.Support, only: [put_test_env: 2]

  alias Brando.Drafts
  alias Brando.EditSession
  alias Brando.Pages.Page

  setup %{current_user: me, conn: conn} do
    put_test_env(:collaborative_text, true)
    page = Factory.insert(:page, creator: me, title: "Om oss", uri: "om-oss-#{System.unique_integer([:positive])}")
    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    other_conn = log_in_user(Phoenix.ConnTest.build_conn(), other)

    {a, _} =
      live_form(
        put_connect_params(conn, %{"brando_tab" => "first", "brando_tab_seq" => 1}),
        "/admin/pages/update/#{page.id}"
      )

    {b, _} = live_form(other_conn, "/admin/pages/update/#{page.id}")
    %{a: a, b: b, page: page, me: me}
  end

  defp text(view, payload) do
    view
    |> with_target(cid_of(view, "#page_form-el"))
    |> render_hook("shared_text", Map.put(payload, :path, ["page", "title"]))

    assert_reply(view, reply)
    reply
  end

  defp insert(%{name: name, snapshot: snapshot}, value) do
    doc = Yex.Doc.new()
    :ok = Yex.apply_update(doc, Base.decode64!(snapshot))
    vector = Yex.encode_state_vector!(doc)
    Yex.Text.insert(Yex.Doc.get_text(doc, name), 0, value)
    %{name: name, update: Base.encode64(Yex.encode_state_as_update!(doc, vector))}
  end

  defp shown(view), do: view |> render() |> form_params("#page_form_form") |> get_in(["page", "title"])

  test "two writers and a stale validate use the session value", c do
    %{a: a, b: b, page: page} = c
    before = form_params(render(b), "#page_form_form")
    bound = text(a, %{bind: true})
    assert bound.snapshot == text(b, %{bind: true}).snapshot
    assert %{ok: true} = text(a, insert(bound, "🌱 "))
    await(fn -> shown(b) == "🌱 Om oss" end)
    assert shown(a) == shown(b)
    b |> element("#page_form_form") |> render_change(Map.put(before, "_target", ["page", "uri"]))
    assert shown(b) == "🌱 Om oss"
    assert %{title: "🌱 Om oss"} = EditSession.text(EditSession.whereis(EditSession.ref_for(page)), :values)
  end

  test "a demotion applies to the next update of an already bound field", c do
    %{a: a, me: me, page: page} = c
    bound = text(a, %{bind: true})
    me |> Ecto.Changeset.change(role: :user) |> Repo.update!()
    assert %{error: true} = text(a, insert(bound, "forbidden"))
    assert EditSession.text(EditSession.whereis(EditSession.ref_for(page)), :values) == %{}
    assert Repo.get!(Page, page.id).title == "Om oss"
  end

  test "a restarted session seeds once from the editors' current text", %{a: a, b: b, page: page} do
    first = text(a, %{bind: true})
    assert %{ok: true} = text(a, insert(first, "Nytt "))
    await(fn -> shown(b) == "Nytt Om oss" end)
    kill_session(page)
    assert await_joined(a, page) == await_joined(b, page)
    second = text(a, %{bind: true})
    assert second.value == "Nytt Om oss"
    refute second.name == first.name
    assert second.snapshot == text(b, %{bind: true}).snapshot
    assert %{error: true} = text(b, insert(first, "late "))
    assert %{ok: true} = text(b, insert(second, "A "))
    await(fn -> shown(a) == "A Nytt Om oss" end)
  end

  test "claiming the editing tab revokes the previous binding", %{conn: conn, a: a, page: page} do
    first = text(a, %{bind: true})
    conn = put_connect_params(conn, %{"brando_tab" => "next", "brando_tab_seq" => 2})
    {next, _} = live_form(conn, "/admin/pages/update/#{page.id}")
    refute has_element?(next, "[data-text-session]")
    next |> element("button[phx-click=brando_tab_claim]") |> render_click()
    assert_push_event(a, "b:draft-release", %{}, 5_000)
    main = a |> render() |> form_params("#page_form_form") |> Plug.Conn.Query.encode()

    a
    |> with_target(cid_of(a, "#page_form-el"))
    |> render_hook("draft_capture", %{"main" => main, "blocks" => %{}, "generation" => 1, "request_id" => "r1"})

    await(fn -> has_element?(next, "[data-text-session]") end)
    refute has_element?(a, "[data-text-session]")
    assert %{ok: true} = text(next, insert(first, "Next "))
    await(fn -> shown(a) == "Next Om oss" end)
  end

  test "a working copy detaches and cannot publish its text to the editor", %{a: a, b: b, page: page} do
    initial = text(a, %{bind: true})
    a |> with_target(cid_of(a, "#page_form-el")) |> render_hook("store_revision", %{})
    await(fn -> Repo.get_by(Brando.Revisions.Revision, entry_id: page.id, entry_type: to_string(Page)) != nil end)
    assert %{ok: true} = text(b, insert(initial, "Shared "))
    await(fn -> shown(a) == "Shared Om oss" end)
    drawer = cid_of(a, "#page_form-revisions-drawer-tab-activity")
    a |> with_target(drawer) |> render_hook("select_revision", %{"revision" => 0})
    await(fn -> shown(a) == "Om oss" end)
    refute has_element?(a, "[data-text-session]")
    assert %{error: true} = text(a, insert(initial, "Wrong "))
    assert shown(b) == "Shared Om oss"
  end

  test "a client cannot subscribe to unlisted or malformed field paths", %{a: a} do
    for path <- [["page", "rendered_blocks"], ["page", "creator_id"], ["page", nil], ["page", "title", "id"]] do
      a |> with_target(cid_of(a, "#page_form-el")) |> render_hook("shared_text", %{path: path, bind: true})
      assert_reply(a, %{error: true})
    end
  end

  test "an outside write replaces a pristine root and preserves edits still waiting for a save", %{a: a, b: b, page: page} do
    initial = text(a, %{bind: true})
    saved = page |> Ecto.Changeset.change(title: "Outside") |> Repo.update!()
    EditSession.sync_saved(saved)
    await(fn -> shown(b) == "Outside" end)
    fresh = text(b, %{bind: true})
    refute fresh.name == initial.name
    assert fresh.value == "Outside"
    assert %{ok: true} = text(b, insert(fresh, "Pending "))
    await(fn -> shown(a) == "Pending Outside" end)
    saved |> Ecto.Changeset.change(title: "Another") |> Repo.update!() |> EditSession.sync_saved()
    assert text(a, %{bind: true}).value == "Pending Outside"
    assert shown(a) == "Pending Outside"
  end

  @tag :capture_log
  test "a refused save leaves the merged value in the recovery copy", %{a: a, b: b, page: page, me: me} do
    bound = text(b, %{bind: true})
    assert %{ok: true} = text(b, insert(bound, "Shared "))
    await(fn -> shown(a) == "Shared Om oss" end)
    params = a |> render() |> form_params("#page_form_form") |> put_in(["page", "uri"], "")
    a |> element("#page_form_form") |> render_change(Map.put(params, "_target", ["page", "uri"]))

    a
    |> with_target(cid_of(a, "#page_form-el"))
    |> render_hook("draft_capture", %{
      "main" => Plug.Conn.Query.encode(params),
      "blocks" => %{},
      "generation" => 1,
      "request_id" => 1
    })

    assert_push_event(a, "b:draft-saved", %{}, 5_000)
    a |> element("#page_form_form") |> render_submit(params)
    assert_push_event(a, "b:submit", %{}, 5_000)
    a |> element("#page_form_form") |> render_submit(params)
    assert Repo.get!(Page, page.id).title == "Om oss"
    assert shown(a) == "Shared Om oss"
    [copy] = Drafts.list(Drafts.identity(Page, page.id, me.id))
    assert copy.payload["main"]["title"] == "Shared Om oss"
  end

  test "a locked input cannot bind to an editable form's document", %{me: me, conn: conn} do
    attrs = %{title: "Article", slug: "stored-slug", subtitle: "Stored", language: "en", status: "published"}
    {:ok, article} = Brando.SyncTest.create_article(attrs, me)
    {view, _} = live_form(conn, "/admin/articles/update/#{article.id}/locked", "article_form")
    target = with_target(view, cid_of(view, "#article_form-el"))
    render_hook(target, "shared_text", %{path: ["article", "title"], bind: true})
    assert_reply(view, %{name: name, snapshot: snapshot})
    render_hook(target, "shared_text", %{path: ["article", "subtitle"], bind: true})
    assert_reply(view, %{error: true})
    edit = insert(%{name: name, snapshot: snapshot}, "Changed ")
    render_hook(target, "shared_text", Map.put(edit, :path, ["article", "subtitle"]))
    assert_reply(view, %{error: true})
    assert Repo.reload!(article).subtitle == "Stored"
  end

  test "a localized input shares only offered languages and saves over stale params", %{conn: conn} do
    credits = %{"en" => "Garden", "no" => "Hagen"}
    image = Factory.insert(:image, path: "images/credits/a.jpg", status: :processed, credits: credits)
    {view, _} = live_form(conn, "/admin/assets/images/update/#{image.id}", "image_form")
    target = with_target(view, cid_of(view, "#image_form-el"))
    path = ["image", "credits", "en"]
    render_hook(target, "shared_text", %{path: ["image", "credits", "unlisted"], bind: true})
    assert_reply(view, %{error: true})
    render_hook(target, "shared_text", %{path: path, bind: true})
    assert_reply(view, %{name: name, snapshot: snapshot, value: "Garden"})
    edit = insert(%{name: name, snapshot: snapshot}, "Our ")
    render_hook(target, "shared_text", Map.put(edit, :path, path))
    assert_reply(view, %{ok: true})
    view |> form("#image_form_form") |> render_submit(%{"image" => %{"credits" => credits}})
    assert_redirect(view)
    assert Repo.reload!(image).credits == %{"en" => "Our Garden", "no" => "Hagen"}
  end
end
