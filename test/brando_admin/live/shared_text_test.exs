defmodule BrandoAdmin.SharedTextTest do
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1]
  import Brando.EditSessionRejoin, only: [await_joined: 2, hold: 1, kill_session: 1, release: 1]
  import Brando.Test.Support, only: [put_test_env: 2]

  alias Brando.Drafts
  alias Brando.EditSession
  alias Brando.Pages.Page
  alias Yex.Text

  setup %{current_user: me, conn: conn} = c do
    put_test_env(:collaborative_text, Map.get(c, :shared, true))
    page = Factory.insert(:page, creator: me, title: "Om oss", uri: "om-oss-#{System.unique_integer([:positive])}")
    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    other_conn = log_in_user(Phoenix.ConnTest.build_conn(), other)

    {a, _} =
      live_form(
        put_connect_params(conn, %{"brando_tab" => "first", "brando_tab_seq" => 1}),
        "/admin/pages/update/#{page.id}"
      )

    {b, _} = live_form(other_conn, "/admin/pages/update/#{page.id}")
    %{a: a, b: b, page: page, me: me, other_conn: other_conn}
  end

  defp text(view, payload, path \\ ~w(page title)) do
    [root | _] = path

    view
    |> with_target(cid_of(view, "##{root}_form-el"))
    |> render_hook("shared_text", Map.put(payload, :path, path))

    assert_reply(view, reply)
    reply
  end

  defp insert(%{name: name, snapshot: snapshot}, value) do
    doc = Yex.Doc.new()
    :ok = Yex.apply_update(doc, Base.decode64!(snapshot))
    vector = Yex.encode_state_vector!(doc)
    Text.insert(Yex.Doc.get_text(doc, name), 0, value)
    %{name: name, update: Base.encode64(Yex.encode_state_as_update!(doc, vector))}
  end

  defp source(view), do: form_assigns(view).form.source

  defp form_assigns(view) do
    {components, _, _} = :sys.get_state(view.pid).components

    Enum.find_value(components, fn
      {_, {BrandoAdmin.Components.Form, _, assigns, _, _}} -> assigns
      _ -> nil
    end)
  end

  defp shown(view), do: view |> render() |> form_params("#page_form_form") |> get_in(["page", "title"])

  defp type_title(view, value) do
    params = form_params(render(view), "#page_form_form")
    input = params |> put_in(~w(page title), value) |> Map.put("_target", ~w(page title))
    view |> element("#page_form_form") |> render_change(input)
  end

  for callback <- [:announce, :fail_callback] do
    @tag shared: false, callback: callback, capture_log: true
    test "ordinary undo during a peer's after_save callback survives #{callback}", %{a: a, b: b, page: page} = c do
      type_title(a, "First")
      await(fn -> shown(b) == "First" end)
      pid = EditSession.whereis(EditSession.ref_for(page))
      first = EditSession.text(pid, :operations).title.operation
      task = pause_after_save(b, "page")
      assert_receive {:written, %{title: "First"}}, 5_000
      type_title(a, page.title)
      undo = EditSession.text(pid, :operations).title.operation
      refute first == undo

      if c.callback == :announce do
        send(b.pid, :announce)
        Task.await(task, 5_000)
        assert form_assigns(b).saved_operations == %{title: first}
        await(fn -> shown(b) == page.title end)
      else
        fail_callback(b, task)
        await(fn -> source(a).data.title == "First" end)
      end

      assert Repo.reload!(page).title == "First"
      assert EditSession.text(pid, :operations).title.pending?
      assert shown(a) == page.title
      save(a, "page", form_params(render(a), "#page_form_form"))
      assert Repo.reload!(page).title == page.title
      assert form_assigns(a).saved_operations == %{title: undo}
    end
  end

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

  test "typing during a working copy's after_save stays pending", %{a: a, b: b, page: page} do
    a |> with_target(cid_of(a, "#page_form-el")) |> render_hook("store_revision", %{})
    await(fn -> Repo.get_by(Brando.Revisions.Revision, entry_id: page.id, entry_type: to_string(Page)) != nil end)
    initial = text(b, %{bind: true})
    assert %{ok: true} = text(b, insert(initial, "Earlier "))
    await(fn -> shown(a) == "Earlier Om oss" end)
    drawer = cid_of(a, "#page_form-revisions-drawer-tab-activity")
    a |> with_target(drawer) |> render_hook("select_revision", %{"revision" => 0})
    await(fn -> shown(a) == "Om oss" end)
    task = pause_after_save(a, "page")
    assert_receive {:written, %{title: "Om oss"}}, 5_000
    assert %{ok: true} = text(b, insert(text(b, %{bind: true}), "Later "))
    pid = EditSession.whereis(EditSession.ref_for(page))
    later = EditSession.text(pid, :operations).title.operation
    send(a.pid, :announce)
    Task.await(task, 5_000)
    assert Repo.reload!(page).title == "Om oss"
    assert %{title: %{pending?: true, operation: ^later}} = EditSession.text(pid, :operations)
    await(fn -> shown(a) == "Later Earlier Om oss" end)
    assert shown(b) == "Later Earlier Om oss"
  end

  test "saving one contributor's edit leaves only subsequent contributors pending", %{a: a, b: b, page: page} do
    assert %{ok: true} = text(a, insert(text(a, %{bind: true}), "First "))
    await(fn -> shown(b) == "First Om oss" end)
    task = pause_after_save(a, "page")
    assert_receive {:written, %{title: "First Om oss"}}, 5_000
    assert %{ok: true} = text(b, insert(text(b, %{bind: true}), "Second "))
    send(a.pid, :announce)
    Task.await(task, 5_000)
    await(fn -> shown(a) == "Second First Om oss" end)
    assert Repo.reload!(page).title == "First Om oss"
    assert Drafts.list(form_assigns(a).draft.identity) == []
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
  test "a refused save preserves a peer’s live text without adopting it in a private recovery copy", %{
    a: a,
    b: b,
    page: page,
    me: me
  } do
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
    refute Map.has_key?(copy.payload["main"], "title")
    assert copy.payload["main"]["uri"] == ""

    # After contributing text, the merged field belongs in A's copy.
    assert %{ok: true} = text(a, insert(text(a, %{bind: true}), "Our "))
    await(fn -> shown(a) == "Our Shared Om oss" end)
    params = a |> render() |> form_params("#page_form_form")

    a
    |> with_target(cid_of(a, "#page_form-el"))
    |> render_hook("draft_capture", %{
      "main" => Plug.Conn.Query.encode(params),
      "blocks" => %{},
      "generation" => 2,
      "request_id" => 2
    })

    assert_push_event(a, "b:draft-saved", %{}, 5_000)
    [copy] = Drafts.list(Drafts.identity(Page, page.id, me.id))
    assert copy.payload["main"]["title"] == "Our Shared Om oss"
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

  defp replace(field, value) do
    doc = Yex.Doc.new()
    :ok = Yex.apply_update(doc, Base.decode64!(field.snapshot))
    vector = Yex.encode_state_vector!(doc)
    leaf = Yex.Doc.get_text(doc, field.name)
    Text.delete(leaf, 0, Text.length(leaf))
    Text.insert(leaf, 0, value)
    %{name: field.name, update: Base.encode64(Yex.encode_state_as_update!(doc, vector))}
  end

  defp save(view, root, params, blocks? \\ true) do
    view |> with_target(cid_of(view, "##{root}_form-el")) |> render_hook("save_redirect_target", %{})
    form = element(view, "##{root}_form_form")
    render_submit(form, params)

    if blocks? do
      assert_push_event(view, "b:submit", %{}, 5_000)
      render_submit(form, params)
    end

    render(view)
  end

  test "an accepted undo beats a stale submit before delivery to the saving form", %{a: a, b: b, page: page} do
    initial = text(a, %{bind: true})
    assert %{ok: true} = text(a, insert(initial, "New "))
    await(fn -> shown(b) == "New Om oss" end)
    stale = form_params(render(b), "#page_form_form")
    undo = replace(text(a, %{bind: true}), page.title)
    pid = EditSession.whereis(EditSession.ref_for(page))

    # Keep just this delivery in transit, while leaving B free to submit.
    :sys.replace_state(b.pid, fn state ->
      :ok = EditSession.text(pid, {:update, {:entry, :title}, undo.name, undo.update, nil})

      receive do
        {:edit_text, ^pid, {:change, {:entry, :title}, _, _}} -> state
      after
        5_000 -> flunk("the accepted update was never delivered")
      end
    end)

    assert shown(b) == "New Om oss"
    assert EditSession.text(pid, :values).title == page.title
    save(b, "page", stale)
    assert Repo.reload!(page).title == page.title
  end

  test "a collision on save replaces the shared URI with the stored one", %{a: a, b: b, page: page, me: me} do
    uri = "collision-#{page.id}"
    Factory.insert(:page, creator: me, title: "Taken", language: page.language, uri: uri)
    path = ~w(page uri)
    bound = text(a, %{bind: true}, path)
    assert %{ok: true} = text(a, replace(bound, uri), path)
    save(a, "page", form_params(render(a), "#page_form_form"))
    stored = Repo.reload!(page).uri
    refute stored in [uri, page.uri]
    assert text(b, %{bind: true}, path).value == stored
    assert text(a, %{bind: true}, path).value == stored
    await(fn -> get_in(form_params(render(b), "#page_form_form"), path) == stored end)
  end

  test "a newer URI stays pending when the collected URI is normalized", %{a: a, b: b, page: page, me: me} do
    uri = "collision-#{page.id}"
    Factory.insert(:page, creator: me, title: "Taken", language: page.language, uri: uri)
    path = ~w(page uri)
    assert %{ok: true} = text(a, replace(text(a, %{bind: true}, path), uri), path)
    later = "later-#{page.id}"
    late = replace(text(b, %{bind: true}, path), later)
    pid = EditSession.whereis(EditSession.ref_for(page))
    accept_during_write(a, pid, {:update, {:entry, :uri}, late.name, late.update, nil}, page)
    save(a, "page", form_params(render(a), "#page_form_form"))
    assert_receive {:late, :ok}
    refute Repo.reload!(page).uri in [uri, page.uri, later]
    assert text(a, %{bind: true}, path).value == later
    await(fn -> get_in(form_params(render(b), "#page_form_form"), path) == later end)
    save(b, "page", form_params(render(b), "#page_form_form"))
    assert Repo.reload!(page).uri == later
  end

  test "a replacement is authoritative even if the stale peer binds first", %{a: a, b: b, page: page} do
    initial = text(b, %{bind: true})
    assert %{ok: true} = text(b, insert(initial, "Earlier "))
    await(fn -> shown(a) == "Earlier Om oss" end)

    Phoenix.LiveView.send_update(a.pid, BrandoAdmin.Components.Form,
      id: "page_form",
      action: :update_changeset,
      changeset: Ecto.Changeset.put_change(source(a), :title, "Restored")
    )

    await(fn -> shown(a) == "Restored" end)
    assert_push_event(b, "b:text:reset", %{}, 5_000)
    assert text(b, %{bind: true}).value == "Restored"
    save(b, "page", form_params(render(b), "#page_form_form"))
    assert Repo.reload!(page).title == "Restored"
  end

  @tag :capture_log
  test "a refused save's required error clears on shared typing", %{a: a} do
    field = text(a, %{bind: true})
    assert %{ok: true} = text(a, replace(field, ""))
    save(a, "page", form_params(render(a), "#page_form_form"))
    assert Keyword.has_key?(source(a).errors, :title)
    assert %{ok: true} = text(a, insert(text(a, %{bind: true}), "Valid"))
    await(fn -> shown(a) == "Valid" end)
    refute Keyword.has_key?(source(a).errors, :title)
  end

  test "a blockless revision includes a shared edit without waiting for the field to render", %{conn: conn} do
    note = Repo.insert!(%Brando.RichTextDefaultFormTest.Note{title: "Note", subtitle: "<p>Stored</p>"})
    {view, _} = live_form(conn, "/admin/rich-notes/update/#{note.id}", "note_form")
    path = ~w(note title)
    field = text(view, %{bind: true}, path)
    assert %{ok: true} = text(view, insert(field, "Edited "), path)
    store_note_revision(view, note)
    assert {:ok, {_, {_, snapshot}}} = Brando.Revisions.get_last_revision(note.__struct__, note.id)
    assert snapshot.title == "Edited Note"
    assert Repo.reload!(note).title == "Note"
  end

  @tag :capture_log
  test "saving a working copy rejoins a revisioned form without blocks only on success", %{conn: conn} do
    note = Repo.insert!(%Brando.RichTextDefaultFormTest.Note{title: "Note", subtitle: "<p>Stored</p>"})
    {view, _} = live_form(conn, "/admin/rich-notes/update/#{note.id}", "note_form")
    path = ~w(note title)
    field = text(view, %{bind: true}, path)
    store_note_revision(view, note)
    assert %{ok: true} = text(view, insert(field, "Discard "), path)
    select_note_revision(view)
    params = form_params(render(view), "#note_form_form")
    save(view, "note", put_in(params, path, ""), false)
    refute has_element?(view, "[data-text-session]")
    save(view, "note", put_in(params, path, "Revised"), false)
    assert Repo.reload!(note).title == "Revised"
    assert has_element?(view, "[data-text-session]")
    rebound = text(view, %{bind: true}, path)
    assert rebound.value == "Revised"
    assert %{ok: true} = text(view, insert(rebound, "New "), path)
    save(view, "note", params, false)
    assert Repo.reload!(note).title == "New Revised"
  end

  defp store_note_revision(view, note) do
    view |> with_target(cid_of(view, "#note_form-el")) |> render_hook("store_revision", %{})

    await(fn ->
      Repo.get_by(Brando.Revisions.Revision, entry_id: note.id, entry_type: to_string(note.__struct__)) != nil
    end)
  end

  defp select_note_revision(view) do
    drawer = cid_of(view, "#note_form-revisions-drawer-tab-activity")
    view |> with_target(drawer) |> render_hook("select_revision", %{"revision" => 0})
    refute has_element?(view, "[data-text-session]")
  end

  test "a row edit accepted while saving remains in both forms for the next save", c do
    {:ok, article} = Brando.SyncTest.create_article(%{title: "Rows", slug: "rows", status: "draft", language: "en"}, c.me)
    item = Repo.insert!(%Brando.SyncTest.ArticleItem{article_id: article.id, label: "Start", sequence: 0})
    open = fn conn -> elem(live_form(conn, "/admin/articles/update/#{article.id}", "article_form"), 0) end
    a = open.(c.conn)
    b = open.(c.other_conn)
    path = ~w(article items 0 label)
    value = fn view -> get_in(form_params(render(view), "#article_form_form"), path) end
    assert %{ok: true} = text(b, insert(text(b, %{bind: true}, path), "First "), path)
    await(fn -> value.(a) == "First Start" end)
    late = insert(text(b, %{bind: true}, path), "Late ")
    pid = EditSession.whereis(EditSession.ref_for(article))
    key = {:entry, {:items, "id-#{item.id}", :label}}
    request = {:update, key, late.name, late.update, nil}
    accept_during_write(a, pid, request, item)
    save(a, "article", form_params(render(a), "#article_form_form"))
    assert_receive {:late, :ok}
    assert Repo.reload!(item).label == "First Start"
    await(fn -> value.(a) == "Late First Start" and value.(b) == "Late First Start" end)
    assert text(b, %{bind: true}, path).value == "Late First Start"
    save(b, "article", form_params(render(b), "#article_form_form"))
    assert Repo.reload!(item).label == "Late First Start"
  end

  defp article_forms(c, extra_quotes \\ []) do
    attrs = %{
      title: "Rows",
      slug: "rows",
      status: "draft",
      language: "en",
      quotes: [%{text: "Start"}, %{text: "Sibling"}] ++ extra_quotes
    }

    {:ok, article} = Brando.SyncTest.create_article(attrs, c.me)
    item = Repo.insert!(%Brando.SyncTest.ArticleItem{article_id: article.id, label: "Item", sequence: 0})
    open = fn conn -> elem(live_form(conn, "/admin/articles/update/#{article.id}", "article_form"), 0) end
    {article, item, open.(c.conn), open.(c.other_conn)}
  end

  defp article_params(view), do: form_params(render(view), "#article_form_form")

  defp rich_article(c) do
    {:ok, article} = Brando.SyncTest.create_article(%{title: "Rows", slug: "rows", status: "draft", language: "en"}, c.me)
    article
  end

  defp rich_quote(c, article) do
    {view, _} = live_form(c.conn, "/admin/articles/update/#{article.id}/rich_quotes", "article_form")
    view |> element(".add-entry-button") |> render_click()
    path = ~w(article quotes 0 text)
    field = text(view, %{bind: true}, path)
    assert %{ok: true} = text(view, append_rich(field, "First"), path)
    await(fn -> get_in(article_params(view), path) == "<p>First</p>" end)
    {view, path, field.name}
  end

  defp append_rich(field, value) do
    assert field.kind == :rich
    doc = Yex.Doc.new()
    :ok = Yex.apply_update(doc, Base.decode64!(field.snapshot))
    para = Yex.XmlFragment.get(Yex.Doc.get_xml_fragment(doc, field.name), 0)
    :ok = Yex.XmlElement.push(para, Yex.XmlTextPrelim.from(value))
    %{name: field.name, update: Base.encode64(Yex.encode_state_as_update!(doc))}
  end

  defp continue_rich_quote(article, view, path, name) do
    await(fn -> get_in(article_params(view), ~w(article title)) == "Renamed" end)
    assert get_in(article_params(view), path) == "<p>First</p>"
    assert %{name: ^name, value: "<p>First</p>", snapshot: snapshot} = text(view, %{bind: true}, path)
    doc = Yex.Doc.new()
    :ok = Yex.apply_update(doc, Base.decode64!(snapshot))
    para = Yex.XmlFragment.get(Yex.Doc.get_xml_fragment(doc, name), 0)
    Yex.XmlText.insert(Yex.XmlElement.get(para, 0), 0, "Still ")
    assert %{ok: true} = text(view, %{name: name, update: Base.encode64(Yex.encode_state_as_update!(doc))}, path)
    save(view, "article", article_params(view))
    assert %{title: "Renamed", quotes: [%{text: "<p>Still First</p>"}]} = Repo.reload!(article)
  end

  test "an outside save preserves a locally added rich quote and its pending edits", c do
    article = rich_article(c)
    {view, path, name} = rich_quote(c, article)
    article |> Ecto.Changeset.change(title: "Renamed") |> Repo.update!() |> EditSession.sync_saved()
    continue_rich_quote(article, view, path, name)
  end

  test "an editor retaining a new rich quote can keep typing after a peer saves without it", c do
    article = rich_article(c)
    {peer, _} = live_form(c.other_conn, "/admin/articles/update/#{article.id}/rich_quotes", "article_form")
    hold_notice(article, peer)
    {view, path, name} = rich_quote(c, article)
    save(peer, "article", put_in(article_params(peer), ~w(article title), "Renamed"))
    assert %{title: "Renamed", quotes: []} = Repo.reload!(article)
    continue_rich_quote(article, view, path, name)
  end

  test "saving the removal of an unsaved rich quote retires its binding", c do
    article = rich_article(c)
    {view, _, _} = rich_quote(c, article)
    drop_quote(view, with_target(view, cid_of(view, "#article_form-el")), "0")
    assert get_in(article_params(view), ~w(article quotes)) == ""
    save(view, "article", put_in(article_params(view), ~w(article title), "Renamed"))
    assert %{title: "Renamed", quotes: []} = Repo.reload!(article)
    pid = EditSession.whereis(EditSession.ref_for(article))
    assert :sys.get_state(pid).text.fields == %{}
  end

  defp new_quote(c) do
    {article, _, a, b} = article_forms(c)
    a |> with_target(cid_of(a, ~s(input[name="article[quotes][0][text]"]))) |> render_click("add_subentry", %{})
    path = ~w(article quotes 2 text)
    await(fn -> get_in(article_params(b), path) == "" end)
    key = get_in(article_params(b), ~w(article quotes 2 _key))
    assert "new-" <> _ = key
    form = with_target(b, cid_of(b, "#article_form-el"))
    {article, a, b, form, key, path}
  end

  defp focused_quote(c) do
    {article, a, b, form, key, path} = new_quote(c)
    render_hook(form, "focus", %{"field" => "article[quotes][2][text]"})
    assert %{ok: true} = text(b, insert(text(b, %{bind: true}, path), "First"), path)
    await(fn -> get_in(article_params(a), path) == "First" end)
    {article, a, b, form, key, path}
  end

  test "the first save of a shared quote keeps a later accepted edit on the newly persisted row", c do
    {article, a, b, form, key, path} = focused_quote(c)
    late = insert(text(b, %{bind: true}, path), "Late ")
    pid = EditSession.whereis(EditSession.ref_for(article))
    request = {:update, {:entry, {:quotes, key, :text}}, late.name, late.update, nil}
    accept_during_write(a, pid, request, article)
    save(a, "article", article_params(a))
    assert_receive {:late, :ok}
    assert [%{}, %{}, %{id: id, text: "First"}] = Repo.reload!(article).quotes
    assert EditSession.text(pid, :values)[{:quotes, "id-#{id}", :text}] == "Late First"
    await(fn -> get_in(article_params(a), path) == "Late First" and get_in(article_params(b), path) == "Late First" end)
    rebound = text(b, %{bind: true}, path)
    assert rebound.name == late.name
    assert %{ok: true} = text(b, insert(rebound, "Still "), path)

    await(fn ->
      get_in(article_params(a), path) == "Still Late First" and get_in(article_params(b), path) == "Still Late First"
    end)

    render_hook(form, "blur", %{"field" => "article[quotes][2][text]"})
    assert text(b, %{bind: true}, path).value == "Still Late First"
    assert get_in(article_params(b), path) == "Still Late First"
    assert get_in(article_params(b), ~w(article quotes 2 id)) == id
    save(b, "article", article_params(b))
    assert [%{text: "Start"}, %{text: "Sibling"}, %{id: ^id, text: "Still Late First"}] = Repo.reload!(article).quotes
  end

  defp hold_notice(article, peers) do
    # Hold the real PubSub notice while peers still resolve the temporary row.
    topic = Brando.Tenant.Topic.entry("field_sync", article.__struct__, article.id)
    Phoenix.PubSub.subscribe(Brando.pubsub(), topic)

    for peer <- List.wrap(peers) do
      :sys.replace_state(peer.pid, fn state ->
        Phoenix.PubSub.unsubscribe(Brando.pubsub(), topic)
        state
      end)
    end
  end

  defp deliver_held_notice(view, notice, key, saved_key) do
    send(view.pid, notice)
    await(fn -> get_in(form_assigns(view), [:held_remote, :quotes, :keys, key]) == saved_key end)
    assert get_in(article_params(view), ~w(article quotes 2 _key)) == key
  end

  defp third_editor(article, path, value \\ "First") do
    user = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    conn = log_in_user(Phoenix.ConnTest.build_conn(), user)
    {peer, _} = live_form(conn, "/admin/articles/update/#{article.id}", "article_form")
    await(fn -> get_in(article_params(peer), path) == value end)
    form = with_target(peer, cid_of(peer, "#article_form-el"))
    render_hook(form, "focus", %{"field" => "article[quotes][2][text]"})
    {peer, form}
  end

  test "the first bind before the save notice edits the saved quote through blur and reload", c do
    {article, a, b, form, key, path} = new_quote(c)
    hold_notice(article, b)
    save(a, "article", article_params(a))
    assert_receive {:entry_saved, %{keys: %{quotes: %{^key => saved}}}} = notice
    assert [_, _, %{id: id}] = Repo.reload!(article).quotes
    assert saved == "id-#{id}"
    render_hook(form, "focus", %{"field" => "article[quotes][2][text]"})
    assert %{name: name, value: ""} = first = text(b, %{bind: true}, path)
    assert %{ok: true} = text(b, insert(first, "First"), path)
    deliver_held_notice(b, notice, key, saved)
    assert %{name: ^name, value: "First"} = next = text(b, %{bind: true}, path)
    assert_push_event(a, "b:text", %{name: ^name})
    assert %{ok: true} = text(b, insert(next, "More "), path)
    await(fn -> get_in(article_params(a), path) == "More First" end)
    render_hook(form, "blur", %{"field" => "article[quotes][2][text]"})
    assert get_in(article_params(b), path) == "More First"
    assert %{name: ^name, value: "More First"} = text(b, %{bind: true}, path)
    save(b, "article", article_params(b))
    assert [_, _, %{id: ^id, text: "More First"}] = Repo.reload!(article).quotes
    pid = EditSession.whereis(EditSession.ref_for(article))
    assert Map.keys(:sys.get_state(pid).text.fields) == [{:entry, {:quotes, saved, :text}}]
  end

  test "a first bind uses the saved value even when another leaf was already bound", c do
    article = rich_article(c)
    open = fn conn -> elem(live_form(conn, "/admin/articles/update/#{article.id}/superuser_rows", "article_form"), 0) end
    a = open.(c.conn)
    b = open.(c.other_conn)
    a |> element("#article_quotes-table .add-entry-button") |> render_click()
    path = ~w(article quotes 0 credit)
    await(fn -> match?(%{"0" => %{"credit" => ""}}, get_in(article_params(b), ~w(article quotes))) end)
    assert %{name: name} = text(b, %{bind: true}, ~w(article quotes 0 text))
    hold_notice(article, b)
    save(a, "article", put_in(article_params(a), path, "Desk"))
    assert [%{id: id, credit: "Desk"}] = Repo.reload!(article).quotes
    assert get_in(article_params(b), path) == ""
    assert %{value: "Desk", name: other} = first = text(b, %{bind: true}, path)
    refute other == name
    assert %{error: true} = text(b, insert(first, "Wrong "), ~w(article quotes 0 text))
    assert %{ok: true} = text(b, insert(first, "News "), path)
    await(fn -> get_in(article_params(a), path) == "News Desk" end)
    assert %{name: ^name} = text(a, %{bind: true}, ~w(article quotes 0 text))
    save(a, "article", article_params(a))
    assert [%{id: ^id, credit: "News Desk"}] = Repo.reload!(article).quotes
  end

  test "a first bind cannot recreate a quote deleted before either notice", c do
    {article, a, b, _, _, path} = new_quote(c)
    hold_notice(article, b)
    save(a, "article", article_params(a))
    assert [_, _, _] = Repo.reload!(article).quotes
    drop_quote(a, with_target(a, cid_of(a, "#article_form-el")), "2")
    save(a, "article", article_params(a))
    assert [_, _] = Repo.reload!(article).quotes
    assert get_in(article_params(b), path) == ""
    assert %{error: true} = text(b, %{bind: true}, path)
  end

  test "overlapping first saves keep the focused document and an update accepted during the second write", c do
    {article, a, b, form, key, path} = focused_quote(c)
    {peer, _} = third_editor(article, path)
    hold_notice(article, [b, peer])
    save(a, "article", article_params(a))
    assert_receive {:entry_saved, %{keys: %{quotes: %{^key => first}}}} = notice
    deliver_held_notice(b, notice, key, first)
    assert get_in(article_params(peer), ~w(article quotes 2 _key)) == key
    %{name: name} = late = insert(text(b, %{bind: true}, path), "Late ")
    pid = EditSession.whereis(EditSession.ref_for(article))
    accept_during_write(peer, pid, {:update, {:entry, {:quotes, first, :text}}, name, late.update, nil}, article)
    save(peer, "article", article_params(peer))
    assert_receive {:late, :ok}
    assert [_, _, %{id: id, text: "First"}] = Repo.reload!(article).quotes
    current = "id-#{id}"
    assert_receive {:entry_saved, _} = second
    deliver_held_notice(b, second, key, current)
    assert EditSession.text(pid, :values) == %{{:quotes, current, :text} => "Late First"}
    send(b.pid, notice)
    render(b)
    assert get_in(form_assigns(b), [:held_remote, :quotes, :keys, key]) == current
    assert %{name: ^name, value: "Late First"} = next = text(b, %{bind: true}, path)
    assert %{ok: true} = text(b, insert(next, "More "), path)
    await(fn -> Enum.all?([a, b, peer], &(get_in(article_params(&1), path) == "More Late First")) end)
    render_hook(form, "blur", %{"field" => "article[quotes][2][text]"})
    assert get_in(article_params(b), ~w(article quotes 2 id)) == id
    assert %{name: ^name, value: "More Late First"} = text(b, %{bind: true}, path)
    save(b, "article", article_params(b))
    assert [_, _, %{id: ^id, text: "More Late First"}] = Repo.reload!(article).quotes
    save(a, "article", article_params(a))
    assert [_, _, %{id: ^id, text: "More Late First"}] = Repo.reload!(article).quotes
    state = :sys.get_state(pid)
    assert Map.keys(state.text.fields) == [{:entry, {:quotes, current, :text}}]

    for view <- [a, b, peer] do
      rows = state.clients[view.pid].text_rows
      assert rows[{:quotes, current}] == :local
      refute Map.has_key?(rows, {:quotes, key})
      if first != current, do: refute(Map.has_key?(rows, {:quotes, first}))
    end
  end

  # Pause after commit, before the public save notice. Other writers
  # can finish their saves while this callback waits.
  defp pause_after_save(view, root \\ "article", submit \\ &submit_async/2) do
    test = self()

    pause = fn entry, _user ->
      send(test, {:written, entry})

      receive do
        :announce -> :ok
        :fail_callback -> raise "after_save failed"
      after
        5_000 -> flunk("the second save never finished")
      end
    end

    cid = cid_of(view, "##{root}_form-el")

    :sys.replace_state(view.pid, fn state ->
      update_in(state.components, fn {components, ids, next} ->
        {module, id, assigns, private, fingerprints} = components[cid]
        assigns = put_in(assigns.form_blueprint.after_save, pause)
        {Map.put(components, cid, {module, id, assigns, private, fingerprints}), ids, next}
      end)
    end)

    submit.(view, root)
  end

  defp submit_and_exit(view, root) do
    push_save(view, root <> "_form", %{"stay" => false})
    assert_push_event(view, "b:submit", %{token: token}, 5_000)
    Task.async(fn -> push_save(view, root <> "_form", %{"token" => token}) end)
  end

  defp submit_async(view, root, final \\ &Function.identity/1) do
    params = form_params(render(view), "##{root}_form_form")
    render_hook(with_target(view, cid_of(view, "##{root}_form-el")), "save_redirect_target", %{})
    form = element(view, "##{root}_form_form")

    if form_assigns(view).has_blocks? do
      render_submit(form, params)
      assert_push_event(view, "b:submit", %{}, 5_000)
    end

    Task.async(fn -> render_submit(form, final.(params)) end)
  end

  defp pause_title_render(c, submit \\ &submit_async/2) do
    pause_page_render(c, Brando.ProposalFixtures.context().identity, ~w(page title), "First", submit)
  end

  defp pause_page_render(c, page, path, value, submit) do
    {a, _} = live_form(c.conn, "/admin/pages/update/#{page.id}")
    {b, _} = live_form(c.other_conn, "/admin/pages/update/#{page.id}")
    for view <- [a, b], do: await_selector(view, "[data-block-uid]")
    %{name: name} = bound = text(b, %{bind: true}, path)
    assert %{ok: true} = text(b, replace(bound, value), path)
    await(fn -> get_in(form_params(render(a), "#page_form_form"), path) == value end)

    # The inline block render runs after collection and before the write.
    ref = make_ref()
    event = [:brando, :villain, :parse_and_render]
    :ok = :telemetry.attach(ref, event, &__MODULE__.pause_render/4, {self(), b.pid, ref})
    on_exit(fn -> :telemetry.detach(ref) end)
    last = submit.(b, "page")
    assert_receive {:collected, ^ref}, 5_000
    {page, a, b, name, last, ref}
  end

  @tag :capture_log
  test "a refused earlier save lets both forms take the outside title", c do
    {page, a, b, name, pid} = refuse_earlier_save(c, false)
    assert %{name: fresh, value: "Outside"} = text(a, %{bind: true})
    refute name == fresh
    assert %{name: ^fresh, value: "Outside"} = text(b, %{bind: true})
    for view <- [a, b], do: assert(shown(view) == "Outside")
    assert source(b).errors[:uri]
    assert get_in(form_params(render(b), "#page_form_form"), ~w(page uri)) == ""
    refute Map.has_key?(Brando.EditSession.Text.dirty(:sys.get_state(pid).text), :title)
    uri = "unrelated-#{page.id}"
    save(a, "page", put_in(form_params(render(a), "#page_form_form"), ~w(page uri), uri))
    assert %{title: "Outside", uri: ^uri} = Repo.reload!(page)
  end

  @tag :capture_log
  test "a refused earlier save preserves typing since the outside title was read", c do
    {page, a, b, name, pid} = refuse_earlier_save(c, true)

    for view <- [a, b] do
      assert %{name: ^name, value: "Third"} = text(view, %{bind: true})
      assert shown(view) == "Third"
    end

    assert source(b).errors[:uri]
    assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text).title == "Third"
    save(a, "page", form_params(render(a), "#page_form_form"))
    assert Repo.reload!(page).title == "Third"
  end

  defp refuse_earlier_save(c, edit?) do
    submit = fn view, root -> submit_async(view, root, &put_in(&1, ~w(page uri), "")) end
    {page, a, b, name, task, ref} = pause_title_render(c, submit)
    pid = EditSession.whereis(EditSession.ref_for(page))

    try do
      assert %{ok: true} = text(a, replace(text(a, %{bind: true}), "Second"))
      save(a, "page", form_params(render(a), "#page_form_form"))
      assert %{title: "Second"} = saved = Repo.reload!(page)
      saved |> Ecto.Changeset.change(title: "Outside") |> Brando.Content.Transfer.update_entry!()
      assert Repo.reload!(page).title == "Outside"
      assert %{name: ^name, value: "Second"} = bound = text(a, %{bind: true})
      if edit?, do: assert(%{ok: true} = text(a, replace(bound, "Third")))
    after
      send(b.pid, {:write, ref})
      Task.await(task)
    end

    assert_push_event(b, "b:alert", %{type: "error"})
    refute Map.has_key?(:sys.get_state(pid).clients[b.pid], :text_written)
    assert Repo.reload!(page).title == "Outside"
    {page, a, b, name, pid}
  end

  test "a different writer's return cannot settle the last commit of an interrupted writer", c do
    interrupted_title(c, :before_read)
  end

  test "a writer lost after a deferred read keeps the later title pending after grace", c do
    interrupted_title(c, :after_read)
  end

  defp interrupted_title(%{page: page, a: a, b: b}, stage) do
    alias Ecto.Changeset

    ref = EditSession.ref_for(page)
    {:ok, pid, _, _} = EditSession.join_text(ref, [])
    :sys.replace_state(pid, &%{&1 | grace_ms: 30_000})
    %{name: name} = bound = text(a, %{bind: true})
    assert %{ok: true} = text(a, replace(bound, "First"))
    test = self()

    first =
      Task.async(fn ->
        {:ok, ^pid, _, _} = EditSession.join_text(ref, [])
        {%{title: "First"} = values, _, _} = collect_title(pid)
        send(test, :first_collected)
        assert_receive :commit, 5_000
        page |> Changeset.change(values) |> Repo.update!()
        send(test, :first_written)
        assert_receive :exit, 5_000
      end)

    assert_receive :first_collected, 5_000
    assert %{ok: true} = text(a, replace(text(a, %{bind: true}), "Middle"))
    {%{title: "Middle"} = values, versions, seen} = collect_title(pid)
    assert %{ok: true} = text(a, replace(text(a, %{bind: true}), "Latest"))
    save(a, "page", form_params(render(a), "#page_form_form"))
    assert Repo.reload!(page).title == "Latest"

    # Both contexts write before either reports its result.
    middle = page |> Changeset.change(values) |> Repo.update!()
    assert Repo.reload!(page).title == "Middle"
    send(first.pid, :commit)
    assert_receive :first_written, 5_000
    if stage == :before_read, do: lose_writer(first, pid)
    assert %{title: "First"} = stored = Repo.reload!(page)
    stored |> Changeset.change(uri: "other-#{page.id}") |> Brando.Content.Transfer.update_entry!()
    assert %{name: ^name, value: "Latest"} = text(a, %{bind: true})
    assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text).title == "Latest"

    if stage == :after_read do
      lose_writer(first, pid)
      [token] = Map.keys(:sys.get_state(pid).interrupted_rows)
      send(pid, {:expire_rows, token})
    end

    returned = Brando.EditSession.Text.written(middle, versions, %{})
    :ok = EditSession.text(pid, {:committed, %{}, %{}, returned})
    mode = {:save, versions, %{}}
    {:verify, read} = EditSession.text(pid, {:saved, middle, mode, %{}, seen})
    assert %{title: "First"} = stored = Repo.reload!(page)
    :ok = EditSession.text(pid, {:saved, stored, mode, %{}, {:verified, read}})
    assert :sys.get_state(pid).interrupted_rows == %{}
    assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text) == %{title: "Latest"}

    for view <- [a, b] do
      assert %{name: ^name, value: "Latest"} = text(view, %{bind: true})
      assert shown(view) == "Latest"
    end

    save(b, "page", form_params(render(b), "#page_form_form"))
    assert Repo.reload!(page).title == "Latest"
    assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text) == %{}
  end

  defp lose_writer(writer, pid) do
    send(writer.pid, :exit)
    Task.await(writer)
    await(fn -> not Map.has_key?(:sys.get_state(pid).clients, writer.pid) end)
    :sys.replace_state(pid, &%{&1 | grace_ms: 0})
  end

  test "a committed collection released without a read cannot be refused by the next submit", %{page: page, a: a} do
    {:ok, pid, _, _} = EditSession.join_text(EditSession.ref_for(page), [])
    %{name: name} = bound = text(a, %{bind: true})
    assert %{ok: true} = text(a, replace(bound, "First"))
    {values, versions, _} = collect_title(pid)
    assert %{ok: true} = text(a, replace(text(a, %{bind: true}), "Latest"))
    save(a, "page", form_params(render(a), "#page_form_form"))
    assert Repo.reload!(page).title == "Latest"

    stored = page |> Ecto.Changeset.change(values) |> Repo.update!()
    EditSession.sync_saved(stored)
    returned = Brando.EditSession.Text.written(stored, versions, %{})
    :ok = EditSession.text(pid, {:committed, %{}, %{}, returned})
    :ok = EditSession.text(pid, :release_rows)
    assert %{name: ^name, value: "Latest"} = text(a, %{bind: true})

    # A timed out collection is released by cast from the same process.
    assert {%{title: "Latest"}, _, _} = collect_title(pid)
    GenServer.cast(pid, {:release_rows, self()})
    assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text) == %{title: "Latest"}
    assert %{name: ^name, value: "Latest"} = text(a, %{bind: true})
  end

  defp collect_title(pid) do
    {:check, checked} = EditSession.text(pid, :collect_for_save)
    EditSession.text(pid, {:collect_for_save, checked, [:title]})
  end

  test "a late callback keeps the title typed after the last writer collected", c do
    {page, a, b, name, last, ref} = pause_title_render(c)
    assert %{ok: true} = text(a, insert(text(a, %{bind: true}), "New "))
    await(fn -> shown(a) == "New First" end)
    first = pause_after_save(a, "page")
    assert_receive {:written, %{title: "New First"}}, 5_000
    assert Repo.reload!(page).title == "New First"
    send(b.pid, {:write, ref})
    Task.await(last)
    assert Repo.reload!(page).title == "First"
    assert %{name: ^name, value: "New First"} = text(b, %{bind: true})
    send(a.pid, :announce)
    Task.await(first)

    assert %{name: ^name, value: "New First"} = next = text(b, %{bind: true})
    assert shown(a) == "New First"
    assert %{ok: true} = text(b, insert(next, "Still "))
    await(fn -> shown(a) == "Still New First" end)
    save(b, "page", form_params(render(b), "#page_form_form"))
    assert Repo.reload!(page).title == "Still New First"
  end

  defp page_reader(page) do
    user = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    {reader, _} = live_form(log_in_user(build_conn(), user), "/admin/pages/update/#{page.id}")
    reader
  end

  for restart <- [:never, :before_restore, :after_restore, :after_both] do
    @tag restart: restart
    test "a delayed third editor keeps an outside restore after both writers leave, restart #{restart}", c do
      %{page: page, a: a, b: b} = c
      reader = page_reader(page)
      assert %{ok: true} = text(a, replace(text(a, %{bind: true}), "First"))
      task = pause_after_save(a, "page", &submit_and_exit/2)
      assert_receive {:written, %{title: "First"}}, 5_000
      assert %{ok: true} = text(b, replace(text(b, %{bind: true}), "Second"))
      await(fn -> shown(reader) == "Second" end)
      settle(reader)
      hold(reader)

      try do
        Task.await(submit_and_exit(b, "page"))
        assert_redirect(b)
        assert %{title: "Second"} = saved = Repo.reload!(page)
        if c.restart == :before_restore, do: kill_session(page)
        saved |> Ecto.Changeset.change(title: "First") |> Brando.Content.Transfer.update_entry!()
        if c.restart == :after_restore, do: kill_session(page)
        send(a.pid, :announce)
        Task.await(task)
        assert_redirect(a)
        if c.restart == :after_both, do: kill_session(page)
      after
        release(reader)
      end

      pid = await_joined(reader, page)
      settle(reader)
      assert Repo.reload!(page).title == "First"
      assert shown(reader) == "First"
      refute Map.has_key?(Brando.EditSession.Text.dirty(:sys.get_state(pid).text), :title)
      save(reader, "page", form_params(render(reader), "#page_form_form"))
      assert Repo.reload!(page).title == "First"
    end
  end

  for restart <- [:never, :between, :callback, :after_both], later <- ["Second", "First"] do
    @tag restart: restart, later: later
    test "a delayed third editor keeps #{later} after both writers leave, restart #{restart}", c do
      submit = fn view, root -> pause_after_save(view, root, &submit_and_exit/2) end
      {page, a, b, _, task, ref} = pause_title_render(c, submit)
      reader = page_reader(page)
      await_selector(reader, "[data-block-uid]")
      pid = EditSession.whereis(EditSession.ref_for(page))
      first = EditSession.text(pid, :operations).title.operation
      assert %{ok: true} = text(a, replace(text(a, %{bind: true}), c.later))
      latest = EditSession.text(pid, :operations).title.operation
      refute first == latest
      await(fn -> shown(reader) == c.later end)
      settle(reader)

      # Both notices will be read against the same row, after the older
      # edit has overwritten the newer one. Only the reader stays open.
      hold(reader)

      try do
        Task.await(submit_and_exit(a, "page"))
        assert_redirect(a)
        assert Repo.reload!(page).title == c.later
        if c.restart == :between, do: kill_session(page)
        send(b.pid, {:write, ref})
        assert_receive {:written, %{title: "First"}}, 5_000
        if c.restart == :callback, do: kill_session(page)
        send(b.pid, :announce)
        Task.await(task)
        assert_redirect(b)
        if c.restart == :after_both, do: kill_session(page)
      after
        release(reader)
      end

      pid = await_joined(reader, page)
      settle(reader)
      assert %{title: "First"} = stored = Repo.reload!(page)
      stored |> Ecto.Changeset.change(uri: "unrelated") |> Repo.update!() |> EditSession.sync_saved()
      await(fn -> form_assigns(reader).entry.uri == "unrelated" end)
      assert shown(reader) == c.later
      assert %{operation: ^latest, pending?: pending?} = EditSession.text(pid, :operations).title
      assert pending? == (c.later != stored.title)
      save(reader, "page", form_params(render(reader), "#page_form_form"))
      assert %{title: title, uri: "unrelated"} = Repo.reload!(page)
      assert title == c.later
    end
  end

  test "a transfer during an older write's callback keeps the newer saved title", c do
    late_title_write(c, false)
  end

  test "redelivery before the older write commits still keeps the newer saved title", c do
    late_title_write(c, true)
  end

  defp late_title_write(c, redeliver?) do
    alias Brando.EditSession.Text, as: SessionText

    {page, a, b, name, task, ref} = pause_title_render(c, &pause_after_save/2)
    pid = EditSession.whereis(EditSession.ref_for(page))
    update = replace(text(a, %{bind: true}), "Second")
    assert %{ok: true} = text(a, update)
    save(a, "page", form_params(render(a), "#page_form_form"))
    assert Repo.reload!(page).title == "Second"
    if redeliver?, do: assert(%{ok: true} = text(a, update))

    send(b.pid, {:write, ref})
    assert_receive {:written, %{title: "First"}}, 5_000

    before_announcement(b, task, fn ->
      assert %{title: "First"} = stored = Repo.reload!(page)
      stored |> Ecto.Changeset.change(uri: "unrelated") |> Repo.update!() |> EditSession.sync_saved()
      assert %{name: ^name, value: "Second"} = text(a, %{bind: true})
      assert SessionText.dirty(:sys.get_state(pid).text).title == "Second"
    end)

    for view <- [a, b] do
      assert %{name: ^name, value: "Second"} = text(view, %{bind: true})
      assert shown(view) == "Second"
    end

    assert SessionText.dirty(:sys.get_state(pid).text).title == "Second"
    save(a, "page", form_params(render(a), "#page_form_form"))
    assert %{title: "Second", uri: "unrelated"} = Repo.reload!(page)
    refute Map.has_key?(SessionText.dirty(:sys.get_state(pid).text), :title)
    for view <- [a, b], do: assert(%{name: ^name, value: "Second"} = text(view, %{bind: true}))
  end

  test "a title transfer after a late URI collision keeps the newer URI pending", c do
    page = Brando.ProposalFixtures.context().identity
    uri = "collision-#{page.id}"
    Factory.insert(:page, creator: c.me, title: "Taken", language: page.language, uri: uri)
    path = ~w(page uri)
    {_, a, b, name, task, ref} = pause_page_render(c, page, path, uri, &pause_after_save/2)
    pid = EditSession.whereis(EditSession.ref_for(page))
    later = "later-#{page.id}"
    assert %{ok: true} = text(a, replace(text(a, %{bind: true}, path), later), path)
    save(a, "page", form_params(render(a), "#page_form_form"))
    assert Repo.reload!(page).uri == later
    render_hook(with_target(a, cid_of(a, "#page_form-el")), "skip_permalink_redirect", %{})
    send(b.pid, {:write, ref})
    suffix = "#{uri}-1"
    assert_receive {:written, %{uri: ^suffix}}, 5_000

    before_announcement(b, task, fn ->
      assert %{uri: ^suffix} = stored = Repo.reload!(page)
      stored |> Ecto.Changeset.change(title: "Outside") |> Brando.Content.Transfer.update_entry!()
      assert %{name: ^name, value: ^later} = text(a, %{bind: true}, path)
      assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text).uri == later
    end)

    render_hook(with_target(b, cid_of(b, "#page_form-el")), "skip_permalink_redirect", %{})

    for view <- [a, b] do
      assert %{name: ^name, value: ^later} = text(view, %{bind: true}, path)
      assert get_in(form_params(render(view), "#page_form_form"), path) == later
      assert shown(view) == "Outside"
    end

    assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text).uri == later
    save(a, "page", form_params(render(a), "#page_form_form"))
    assert %{title: "Outside", uri: ^later} = Repo.reload!(page)
    refute Map.has_key?(Brando.EditSession.Text.dirty(:sys.get_state(pid).text), :uri)
    for view <- [a, b], do: assert(%{name: ^name, value: ^later} = text(view, %{bind: true}, path))
  end

  test "a late write keeps the newer server-adjusted URI on its replacement binding", c do
    {page, a, b, name, adjusted, older, task} = normalized_uri(c, &submit_async/2)
    Task.await(task)
    assert Repo.reload!(page).uri == older
    assert_pending_uri(page, a, b, name, adjusted)
  end

  test "a distinct outside URI replaces a normalized one during an earlier writer's callback", c do
    replace_normalized_uri(c, :after_save)
  end

  test "a distinct outside URI survives verification before the earlier writer returns", c do
    replace_normalized_uri(c, :after_commit)
  end

  defp replace_normalized_uri(c, stage) do
    submit = if stage == :after_commit, do: &pause_after_commit/2, else: &pause_after_save/2
    {page, a, b, name, _, older, task} = normalized_uri(c, submit)
    path = ~w(page uri)
    outside = "outside-#{page.id}"

    if stage == :after_commit do
      assert_receive :committed, 5_000
    else
      assert_receive {:written, %{uri: ^older}}, 5_000
    end

    before_announcement(b, task, fn ->
      assert %{uri: ^older} = stored = Repo.reload!(page)
      stored |> Ecto.Changeset.change(uri: outside) |> Brando.Content.Transfer.update_entry!()

      if stage == :after_save do
        assert %{name: fresh, value: ^outside} = text(a, %{bind: true}, path)
        refute fresh == name
      end
    end)

    render_hook(with_target(b, cid_of(b, "#page_form-el")), "skip_permalink_redirect", %{})

    for view <- [a, b] do
      assert %{name: fresh, value: ^outside} = text(view, %{bind: true}, path)
      refute fresh == name
      assert get_in(form_params(render(view), "#page_form_form"), path) == outside
    end

    pid = EditSession.whereis(EditSession.ref_for(page))
    refute Map.has_key?(Brando.EditSession.Text.dirty(:sys.get_state(pid).text), :uri)
    save(a, "page", form_params(render(a), "#page_form_form"))
    assert Repo.reload!(page).uri == outside
  end

  defp normalized_uri(c, submit) do
    page = Brando.ProposalFixtures.context().identity
    uri = "collision-#{page.id}"
    Factory.insert(:page, creator: c.me, title: "Taken", language: page.language, uri: uri)
    path = ~w(page uri)
    older = "older-#{page.id}"
    {_, a, b, old, task, ref} = pause_page_render(c, page, path, older, submit)

    assert %{ok: true} = text(a, replace(text(a, %{bind: true}, path), uri), path)
    save(a, "page", form_params(render(a), "#page_form_form"))
    adjusted = Repo.reload!(page).uri
    refute adjusted in [uri, page.uri, older]
    render_hook(with_target(a, cid_of(a, "#page_form-el")), "skip_permalink_redirect", %{})
    assert %{name: name, value: ^adjusted} = text(a, %{bind: true}, path)
    refute name == old
    assert get_in(form_params(render(a), "#page_form_form"), path) == adjusted

    send(b.pid, {:write, ref})
    {page, a, b, name, adjusted, older, task}
  end

  test "a callback reading a late collision before the context returns keeps the newer URI", c do
    page = Brando.ProposalFixtures.context().identity
    uri = "collision-#{page.id}"
    Factory.insert(:page, creator: c.me, title: "Taken", language: page.language, uri: uri)
    path = ~w(page uri)
    {_, a, b, name, last, ref} = pause_page_render(c, page, path, uri, &pause_after_commit/2)
    later = "later-#{page.id}"
    assert %{ok: true} = text(a, replace(text(a, %{bind: true}, path), later), path)
    save(a, "page", form_params(render(a), "#page_form_form"))
    assert Repo.reload!(page).uri == later
    render_hook(with_target(a, cid_of(a, "#page_form-el")), "skip_permalink_redirect", %{})
    assert %{name: ^name, value: ^later} = text(a, %{bind: true}, path)
    assert %{ok: true} = text(a, replace(text(a, %{bind: true}), "Title only"))
    first = pause_after_save(a, "page")
    assert_receive {:written, %{title: "Title only", uri: ^later}}, 5_000

    send(b.pid, {:write, ref})
    assert_receive :committed, 5_000
    assert %{uri: adjusted, title: "Title only"} = Repo.reload!(page)
    refute adjusted in [uri, page.uri, later]
    send(a.pid, :announce)
    Task.await(first)

    before_announcement(b, last, fn ->
      assert %{name: ^name, value: ^later} = text(a, %{bind: true}, path)
      assert get_in(form_params(render(a), "#page_form_form"), path) == later
      pid = EditSession.whereis(EditSession.ref_for(page))
      assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text).uri == later
    end)

    assert_pending_uri(page, a, b, name, later)
    assert Repo.reload!(page).title == "Title only"
  end

  defp assert_pending_uri(page, a, b, name, value) do
    pid = EditSession.whereis(EditSession.ref_for(page))
    path = ~w(page uri)
    render_hook(with_target(b, cid_of(b, "#page_form-el")), "skip_permalink_redirect", %{})

    for view <- [a, b] do
      assert %{name: ^name, value: ^value} = text(view, %{bind: true}, path)
      assert get_in(form_params(render(view), "#page_form_form"), path) == value
    end

    assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text).uri == value
    save(b, "page", form_params(render(b), "#page_form_form"))
    assert Repo.reload!(page).uri == value
    refute Map.has_key?(Brando.EditSession.Text.dirty(:sys.get_state(pid).text), :uri)
    for view <- [a, b], do: assert(%{name: ^name, value: ^value} = text(view, %{bind: true}, path))
  end

  test "an outside save during rendering preserves an undo after title collection", c do
    {page, a, b, name, task, ref} = pause_title_render(c)
    pid = EditSession.whereis(EditSession.ref_for(page))
    title = page.title

    try do
      assert %{ok: true} = text(a, replace(text(a, %{bind: true}), title))
      # The session acknowledges the undo before Fields draws it.
      await(fn -> shown(a) == title end)
      page |> Ecto.Changeset.change(title: "Outside") |> Repo.update!() |> EditSession.sync_saved()
      assert Repo.reload!(page).title == "Outside"
      assert %{name: ^name, value: ^title} = text(a, %{bind: true})
      assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text).title == title
    after
      send(b.pid, {:write, ref})
      Task.await(task)
    end

    assert Repo.reload!(page).title == "First"

    for view <- [a, b] do
      assert %{name: ^name, value: ^title} = text(view, %{bind: true})
      assert shown(view) == title
    end

    save(a, "page", form_params(render(a), "#page_form_form"))
    assert Repo.reload!(page).title == title
    refute Map.has_key?(Brando.EditSession.Text.dirty(:sys.get_state(pid).text), :title)
  end

  @tag :capture_log
  test "validation and a rejected save leave no guard against a later outside title", %{a: a, page: page} do
    pid = EditSession.whereis(EditSession.ref_for(page))
    assert %{ok: true} = text(a, replace(text(a, %{bind: true}), ""))
    params = form_params(render(a), "#page_form_form")
    a |> element("#page_form_form") |> render_change(Map.put(params, "_target", ~w(page title)))
    refute Map.has_key?(:sys.get_state(pid).clients[a.pid], :text_written)
    save(a, "page", params)
    assert source(a).errors[:title]
    refute Map.has_key?(:sys.get_state(pid).clients[a.pid], :text_written)
    assert %{ok: true} = text(a, insert(text(a, %{bind: true}), page.title))
    page |> Ecto.Changeset.change(title: "Outside") |> Repo.update!() |> EditSession.sync_saved()
    assert %{value: "Outside"} = text(a, %{bind: true})
  end

  def pause_render(_, _, _, {test, view, ref}) when view == self(), do: pause_writer(test, ref)
  def pause_render(_, _, _, _), do: :ok

  defp pause_writer(test, ref) do
    :telemetry.detach(ref)
    send(test, {:collected, ref})

    receive do
      {:write, ^ref} -> :ok
    after
      5_000 -> flunk("the first writer never committed")
    end
  end

  test "a title save before the outside notice keeps unsupported stored HTML byte for byte", c do
    outside = "<table><tr><td>Outside</td></tr></table>"
    assert {:ok, "<table><tbody><tr><td>Outside</td></tr></tbody></table>"} = Brando.RichText.sanitize_html(outside)
    assert :error = Brando.EditSession.RichText.seed(Yex.Doc.get_xml_fragment(Yex.Doc.new(), "check"), outside)
    {note, view, pid} = bound_note(c)
    stale = form_params(render(view), "#note_form_form")
    stored = note |> Ecto.Changeset.change(subtitle: outside) |> Repo.update!()
    assert Repo.reload!(note).subtitle == outside

    # The session has seen the restore, but the form still casts on the old note.
    :sys.replace_state(view.pid, fn state ->
      :ok = EditSession.sync_saved(stored)

      receive do
        {:edit_text, ^pid, :saved} -> state
      after
        5_000 -> flunk("the outside save was never delivered")
      end
    end)

    path = ~w(note subtitle)
    assert source(view).data.subtitle == note.subtitle
    assert get_in(stale, path) == note.subtitle
    assert %{unsupported: _, value: ^outside} = text(view, %{bind: true}, path)
    save(view, "note", put_in(stale, ~w(note title), "Renamed"), false)
    assert %{title: "Renamed", subtitle: ^outside} = Repo.reload!(note)
    GenServer.stop(view.pid)
    {reloaded, _} = live_form(c.conn, "/admin/rich-notes/update/#{note.id}", "note_form")
    params = form_params(render(reloaded), "#note_form_form")
    assert get_in(params, ~w(note title)) == "Renamed"
    assert get_in(params, path) == outside
    assert %{unsupported: _} = text(reloaded, %{bind: true}, path)
  end

  test "a plain input for a retained rich subtitle reports the read-only value and keeps it on submit", c do
    outside = ~s(<p data-version="legacy">Outside</p>)
    {note, rich, _pid} = bound_note(c)
    note |> Ecto.Changeset.change(subtitle: outside) |> Repo.update!() |> EditSession.sync_saved()
    path = ~w(note subtitle)
    assert %{unsupported: _} = text(rich, %{bind: true}, path)

    {plain, _} = live_form(c.other_conn, "/admin/rich-notes/update/#{note.id}/plain", "note_form")
    assert has_element?(plain, ~s(input[type="text"][name="note[subtitle]"][readonly]))
    assert has_element?(plain, "#note_subtitle-instructions [role=status]")
    assert %{unsupported: message, value: ^outside} = binding = text(plain, %{bind: true}, path)
    assert is_binary(message)
    refute Map.has_key?(binding, :snapshot)
    params = form_params(render(plain), "#note_form_form")
    assert get_in(params, path) == outside
    typed = put_in(params, path, "New subtitle")
    plain |> element("#note_form_form") |> render_change(Map.put(typed, "_target", path))
    assert get_in(form_params(render(plain), "#note_form_form"), path) == outside
    refute Map.has_key?(source(plain).changes, :subtitle)
    refute :subtitle in form_assigns(plain).unshipped_fields
    save(plain, "note", typed, false)
    assert Repo.reload!(note).subtitle == outside
    save(plain, "note", put_in(params, ~w(note title), "Renamed"), false)
    assert %{title: "Renamed", subtitle: ^outside} = Repo.reload!(note)

    GenServer.stop(plain.pid)
    {omitted, _} = live_form(c.other_conn, "/admin/rich-notes/update/#{note.id}/omitted", "note_form")
    assert %{error: true} == text(omitted, %{bind: true}, path)
    refute render(omitted) =~ "Outside"
  end

  test "a plain input open before the first rich binding locks and follows the rich edits", c do
    note = Repo.insert!(%Brando.RichTextDefaultFormTest.Note{title: "Note", subtitle: "<p>Stored</p>"})
    url = "/admin/rich-notes/update/#{note.id}"
    {plain, _} = live_form(c.other_conn, url <> "/plain", "note_form")
    selector = ~s(input[name="note[subtitle]"][readonly])
    refute has_element?(plain, selector)
    {rich, _} = live_form(c.conn, url, "note_form")
    path = ~w(note subtitle)
    field = text(rich, %{bind: true}, path)
    await_selector(plain, selector)
    assert %{unsupported: _, value: "<p>Stored</p>"} = reply = text(plain, %{bind: true}, path)
    refute Map.has_key?(reply, :snapshot)
    assert %{ok: true} = text(rich, append_rich(field, " edit"), path)
    await(fn -> get_in(form_params(render(plain), "#note_form_form"), path) == "<p>Stored edit</p>" end)
    save(plain, "note", form_params(render(plain), "#note_form_form"), false)
    assert Repo.reload!(note).subtitle == "<p>Stored edit</p>"
  end

  test "a locked single-line input cannot strip a pristine rich subtitle on validate or save", c do
    html = "<p>One\ntwo</p>"
    note = Repo.insert!(%Brando.RichTextDefaultFormTest.Note{title: "Note", subtitle: html})
    url = "/admin/rich-notes/update/#{note.id}"
    {rich, _} = live_form(c.conn, url, "note_form")
    path = ~w(note subtitle)
    assert %{kind: :rich, value: ^html} = field = text(rich, %{bind: true}, path)
    {plain, _} = live_form(c.other_conn, url <> "/plain", "note_form")
    assert has_element?(plain, ~s(input[name="note[subtitle]"][readonly]))

    params =
      plain
      |> render()
      |> form_params("#note_form_form")
      |> put_in(path, "<p>Onetwo</p>")
      |> put_in(~w(note title), "Renamed")

    plain |> element("#note_form_form") |> render_change(Map.put(params, "_target", ~w(note title)))
    assert Ecto.Changeset.get_field(source(plain), :subtitle) == html
    refute :subtitle in form_assigns(plain).unshipped_fields
    save(plain, "note", params, false)
    assert %{title: "Renamed", subtitle: ^html} = Repo.reload!(note)
    assert %{ok: true} = text(rich, append_rich(field, " edit"), path)
    save(plain, "note", params, false)
    assert Repo.reload!(note).subtitle == "<p>One\ntwo edit</p>"
  end

  @tag :capture_log
  test "a rejected title save before the first rich binding cannot strip the untouched subtitle", c do
    html = "<p>One\ntwo</p>"
    note = Repo.insert!(%Brando.RichTextDefaultFormTest.Note{title: "Note", subtitle: html})
    url = "/admin/rich-notes/update/#{note.id}"
    {plain, _} = live_form(c.other_conn, url <> "/plain", "note_form")
    path = ~w(note subtitle)
    selector = ~s(input[name="note[subtitle]"][readonly])
    refute has_element?(plain, selector)

    params =
      plain
      |> render()
      |> form_params("#note_form_form")
      |> put_in(path, "<p>Onetwo</p>")
      |> put_in(~w(note title), "")

    save(plain, "note", params, false)
    assert {_, [validation: :required]} = source(plain).errors[:title]
    assert Repo.reload!(note).subtitle == html
    {rich, _} = live_form(c.conn, url, "note_form")
    assert %{kind: :rich, value: ^html} = text(rich, %{bind: true}, path)
    await_selector(plain, selector)

    corrected = put_in(params, ~w(note title), "Corrected")
    plain |> element("#note_form_form") |> render_change(Map.put(corrected, "_target", ~w(note title)))
    save(plain, "note", corrected, false)
    assert %{title: "Corrected", subtitle: ^html} = Repo.reload!(note)
  end

  test "a single-line copy without line breaks is an edit only when the subtitle is targeted", c do
    note = Repo.insert!(%Brando.RichTextDefaultFormTest.Note{title: "Note", subtitle: "<p>One\ntwo</p>"})
    {plain, _} = live_form(c.other_conn, "/admin/rich-notes/update/#{note.id}/plain", "note_form")
    path = ~w(note subtitle)
    params = plain |> render() |> form_params("#note_form_form") |> put_in(path, "<p>Onetwo</p>")
    form = element(plain, "#note_form_form")

    render_change(form, Map.put(params, "_target", ~w(note title)))
    refute :subtitle in form_assigns(plain).unshipped_fields
    render_change(form, Map.put(params, "_target", path))
    save(plain, "note", params, false)
    assert Repo.reload!(note).subtitle == "<p>Onetwo</p>"
  end

  test "a plain subtitle with no retained value still accepts and checks edits", c do
    note = Repo.insert!(%Brando.RichTextDefaultFormTest.Note{title: "Note", subtitle: "<p>Stored</p>"})
    {plain, _} = live_form(c.conn, "/admin/rich-notes/update/#{note.id}/plain", "note_form")
    refute has_element?(plain, ~s(input[name="note[subtitle]"][readonly]))
    path = ~w(note subtitle)
    assert %{kind: :plain} = field = text(plain, %{bind: true}, path)
    assert %{ok: true} = text(plain, replace(field, "<p>a<br/>b</p>"), path)
    save(plain, "note", form_params(render(plain), "#note_form_form"), false)
    assert Repo.reload!(note).subtitle == "<p>a<br>b</p>"
  end

  defp bound_note(c) do
    note = Repo.insert!(%Brando.RichTextDefaultFormTest.Note{title: "Note", subtitle: "<p>Stored</p>"})
    {view, _} = live_form(c.conn, "/admin/rich-notes/update/#{note.id}", "note_form")
    assert %{snapshot: _} = text(view, %{bind: true}, ~w(note subtitle))
    {note, view, EditSession.whereis(EditSession.ref_for(note))}
  end

  test "a retained working copy stays pending when an earlier subtitle write commits last", c do
    restored = ~s(<p data-version="legacy">Restored</p>)
    {note, a, pid} = bound_note(c)
    url = "/admin/rich-notes/update/#{note.id}"
    {b, _} = live_form(c.other_conn, url, "note_form")
    path = ~w(note subtitle)
    store_note_revision(a, note)
    assert %{ok: true} = text(b, append_rich(text(b, %{bind: true}, path), " earlier"), path)
    {:ok, ^pid, _, _} = EditSession.join_text(EditSession.ref_for(note), [])
    {:check, checked} = EditSession.text(pid, :collect_for_save)
    {older, versions, seen} = EditSession.text(pid, {:collect_for_save, checked, [:subtitle]})
    assert older.subtitle == "<p>Stored earlier</p>"

    select_note_revision(a)
    save(a, "note", put_in(form_params(render(a), "#note_form_form"), path, restored), false)
    assert Repo.reload!(note).subtitle == restored
    assert %{unsupported: _, value: ^restored} = text(a, %{bind: true}, path)
    assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text) == %{}

    {:ok, stored} = Brando.RichTextDefaultFormTest.update_note(note.id, older, c.me)
    returned = Brando.EditSession.Text.written(stored, versions, %{})
    :ok = EditSession.text(pid, {:committed, %{}, %{}, returned})
    mode = {:save, versions, %{}}
    {:verify, read} = EditSession.text(pid, {:saved, stored, mode, %{}, seen})
    :ok = EditSession.text(pid, {:saved, Repo.reload!(note), mode, %{}, {:verified, read}})
    assert Repo.reload!(note).subtitle == older.subtitle
    assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text) == %{subtitle: restored}

    for view <- [a, b] do
      send(view.pid, {:edit_text, pid, :saved})
      await(fn -> source(view).data.subtitle == older.subtitle end)
      assert get_in(form_params(render(view), "#note_form_form"), path) == restored
      assert %{unsupported: _, value: ^restored} = text(view, %{bind: true}, path)
    end

    params = form_params(render(b), "#note_form_form")
    save(b, "note", put_in(params, ~w(note title), "Renamed"), false)
    assert %{title: "Renamed", subtitle: ^restored} = Repo.reload!(note)
    assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text) == %{}

    for view <- [a, b] do
      await(fn -> source(view).data.title == "Renamed" end)
      assert get_in(form_params(render(view), "#note_form_form"), path) == restored
      GenServer.stop(view.pid)
    end

    kill_session(note)
    {fresh, _} = live_form(c.conn, url, "note_form")
    assert await_joined(fresh, note) != pid
    assert get_in(form_params(render(fresh), "#note_form_form"), path) == restored
    assert %{unsupported: _} = text(fresh, %{bind: true}, path)
  end

  @tag :capture_log
  test "a retained subtitle alone keeps the final submit's required error through a saved notice", c do
    restored = ~s(<p data-version="legacy">Restored</p>)
    {note, view, pid} = bound_note(c)
    saved = note |> Ecto.Changeset.change(subtitle: restored) |> Repo.update!()
    :ok = EditSession.sync_saved(saved)
    await(fn -> source(view).data.subtitle == restored end)
    assert %{subtitle: :stored} = Brando.EditSession.Text.versions(:sys.get_state(pid).text)

    params = form_params(render(view), "#note_form_form")
    save(view, "note", put_in(params, ~w(note title), ""), false)
    assert source(view).params["title"] == ""
    assert {_, [validation: :required]} = source(view).errors[:title]
    saved |> Ecto.Changeset.change(title: "Other") |> Repo.update!() |> EditSession.sync_saved()
    await(fn -> source(view).data.title == "Other" end)
    assert source(view).params["title"] == ""
    assert {_, [validation: :required]} = source(view).errors[:title]
    assert get_in(form_params(render(view), "#note_form_form"), ~w(note subtitle)) == restored
    save(view, "note", put_in(params, ~w(note title), "Corrected"), false)
    assert %{title: "Corrected", subtitle: ^restored} = Repo.reload!(note)
    refute source(view).errors[:title]
  end

  test "a refused earlier save lets both forms take outside HTML the shared editor cannot represent", c do
    outside = ~s(<p data-version="legacy">Outside</p>)
    assert :error = Brando.EditSession.RichText.seed(Yex.Doc.get_xml_fragment(Yex.Doc.new(), "check"), outside)
    {note, a, b, pid, field} = deferred_subtitle(c, outside)
    path = ~w(note subtitle)
    name = field.name
    stale = form_params(render(a), "#note_form_form")
    assert get_in(stale, path) == field.value
    assert :ok = EditSession.text(pid, :release_rows)

    # A bind can reach the session before the reset reaches the form.
    assert {:read_only, %{name: retained, value: ^outside} = reply} =
             EditSession.text(pid, {:bind, {:entry, :subtitle}, :rich, field.value})

    refute Map.has_key?(reply, :snapshot)
    refute retained == name

    for view <- [a, b] do
      assert_push_event(view, "b:text:reset", %{names: [^name]}, 5_000)
      assert get_in(form_params(render(view), "#note_form_form"), path) == outside
      assert %{unsupported: _, name: ^retained, value: ^outside} = text(view, %{bind: true}, path)
    end

    assert %{error: true} = text(a, append_rich(field, " stale"), path)
    save(a, "note", put_in(stale, ~w(note title), "Renamed"), false)
    assert %{title: "Renamed", subtitle: ^outside} = stored = Repo.reload!(note)
    GenServer.stop(a.pid)
    {reloaded, _} = live_form(c.conn, "/admin/rich-notes/update/#{note.id}", "note_form")
    assert get_in(form_params(render(reloaded), "#note_form_form"), path) == outside
    assert %{unsupported: _} = text(reloaded, %{bind: true}, path)

    stored |> Ecto.Changeset.change(subtitle: "<p>New</p>") |> Repo.update!() |> EditSession.sync_saved()
    await(fn -> Ecto.Changeset.get_field(source(b), :subtitle) == "<p>New</p>" end)
    assert %{value: "<p>New</p>"} = fresh = text(b, %{bind: true}, path)
    assert %{ok: true} = text(b, append_rich(fresh, " edit"), path)
    save(b, "note", form_params(render(b), "#note_form_form"), false)
    assert Repo.reload!(note).subtitle == "<p>New edit</p>"
  end

  test "typing after an outside subtitle was read stays pending when the earlier save is refused", c do
    {note, a, b, pid, field} = deferred_subtitle(c, "<p>Outside</p>")
    path = ~w(note subtitle)
    name = field.name
    assert %{ok: true} = text(a, append_rich(field, " later"), path)
    assert :ok = EditSession.text(pid, :release_rows)
    assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text) == %{subtitle: "<p>One two three later</p>"}
    assert %{name: ^name, value: "<p>One two three later</p>"} = text(b, %{bind: true}, path)
    save(b, "note", form_params(render(b), "#note_form_form"), false)
    assert Repo.reload!(note).subtitle == "<p>One two three later</p>"
  end

  defp deferred_subtitle(c, outside) do
    note = Repo.insert!(%Brando.RichTextDefaultFormTest.Note{title: "Note", subtitle: "<p>One</p>"})
    url = "/admin/rich-notes/update/#{note.id}"
    {a, _} = live_form(c.conn, url, "note_form")
    {b, _} = live_form(c.other_conn, url, "note_form")
    path = ~w(note subtitle)
    assert %{ok: true} = text(b, append_rich(text(b, %{bind: true}, path), " two"), path)
    {:ok, pid, _, _} = EditSession.join_text(EditSession.ref_for(note), [])
    {:check, checked} = EditSession.text(pid, :collect_for_save)
    assert {%{subtitle: "<p>One two</p>"}, _, _} = EditSession.text(pid, {:collect_for_save, checked, [:subtitle]})
    assert %{ok: true} = text(a, append_rich(text(a, %{bind: true}, path), " three"), path)
    save(a, "note", form_params(render(a), "#note_form_form"), false)
    assert %{subtitle: "<p>One two three</p>"} = saved = Repo.reload!(note)
    saved |> Ecto.Changeset.change(subtitle: outside) |> Repo.update!() |> EditSession.sync_saved()
    assert Repo.reload!(note).subtitle == outside

    # Both forms have read the outside value and carried the deferred revision over it.
    for view <- [a, b] do
      await(fn ->
        assigns = form_assigns(view)

        assigns.form.source.data.subtitle == outside and
          Ecto.Changeset.get_field(assigns.form.source, :subtitle) == saved.subtitle
      end)
    end

    field = text(a, %{bind: true}, path)
    assert field.value == saved.subtitle
    {note, a, b, pid, field}
  end

  test "a late callback on a form without blocks keeps pending rich text and its marks", c do
    note = Repo.insert!(%Brando.RichTextDefaultFormTest.Note{title: "Note", subtitle: "<p><strong>One</strong></p>"})
    url = "/admin/rich-notes/update/#{note.id}"
    {a, _} = live_form(c.conn, url, "note_form")
    {b, _} = live_form(c.other_conn, url, "note_form")
    path = ~w(note subtitle)
    %{name: name} = field = text(b, %{bind: true}, path)
    assert %{ok: true} = text(b, append_rich(field, " two"), path)
    {:ok, pid, _, _} = EditSession.join_text(EditSession.ref_for(note), [])
    {older, versions, seen} = EditSession.text(pid, :collect)
    assert older.subtitle == "<p><strong>One</strong> two</p>"
    assert %{ok: true} = text(a, append_rich(text(a, %{bind: true}, path), " three"), path)
    first = pause_after_save(a, "note")
    assert_receive {:written, %{subtitle: "<p><strong>One</strong> two three</p>"}}, 5_000

    # Finish the earlier collection through the context while A waits.
    {:ok, stored} = Brando.RichTextDefaultFormTest.update_note(note.id, older, c.me)
    assert stored.subtitle == older.subtitle
    mode = {:save, versions, %{}}
    assert {:verify, read} = EditSession.text(pid, {:saved, stored, mode, %{}, seen})
    assert :ok = EditSession.text(pid, {:saved, Repo.reload!(note), mode, %{}, {:verified, read}})
    send(a.pid, :announce)
    Task.await(first)
    assert Repo.reload!(note).subtitle == older.subtitle
    assert %{name: ^name, value: "<p><strong>One</strong> two three</p>"} = next = text(b, %{bind: true}, path)
    assert %{ok: true} = text(b, append_rich(next, " four"), path)
    save(b, "note", form_params(render(b), "#note_form_form"), false)
    assert Repo.reload!(note).subtitle == "<p><strong>One</strong> two three four</p>"
  end

  # Stop inside the context, while a committed write is already visible
  # but the form has not yet received its result.
  defp pause_after_commit(view, root \\ "article") do
    ref = make_ref()
    config = {self(), view.pid, ref, form_assigns(view).schema.__schema__(:source)}
    :ok = :telemetry.attach(ref, [:brando_integration, :repo, :query], &__MODULE__.pause_commit/4, config)
    on_exit(fn -> :telemetry.detach(ref) end)
    submit_async(view, root)
  end

  def pause_commit(_, _, %{source: source, query: "UPDATE " <> _}, {test, view, ref, source}) when view == self() do
    :telemetry.detach(ref)

    Brando.Repo.after_commit(fn ->
      send(test, :committed)

      receive do
        :announce -> :ok
      after
        5_000 -> flunk("the first save never finished")
      end
    end)
  end

  def pause_commit(_, _, _, _), do: :ok

  test "a late callback sees a replacement before the last writer's context returns", c do
    third_write(c, :after_commit)
  end

  test "a late callback sees a third writer's replacement before that writer announces", c do
    third_write(c, :after_save)
  end

  defp third_write(c, pause) do
    {article, a, b, _, key, path} = focused_quote(c)
    {peer, form} = third_editor(article, path)
    hold_notice(article, b)
    %{name: name} = text(peer, %{bind: true}, path)
    first = pause_after_save(a)
    assert_receive {:written, %{quotes: [_, _, %{id: x}]}}, 5_000
    save(peer, "article", article_params(peer))
    assert_receive {:entry_saved, %{keys: %{quotes: %{^key => current}}}}
    assert [_, _, %{id: y}] = Repo.reload!(article).quotes
    refute y == x
    assert current == "id-#{y}"
    assert get_in(article_params(b), ~w(article quotes 2 _key)) == key
    last = if pause == :after_commit, do: pause_after_commit(b), else: pause_after_save(b)

    written =
      if pause == :after_commit do
        assert_receive :committed, 5_000
        Repo.reload!(article)
      else
        assert_receive {:written, result}, 5_000
        result
      end

    assert %{quotes: [_, _, %{id: z, text: "First"}]} = written
    refute z in [x, y]
    assert [_, _, %{id: ^z}] = Repo.reload!(article).quotes
    saved = "id-#{z}"
    assert %{name: ^name} = bound = text(peer, %{bind: true}, path)
    assert %{ok: true} = text(peer, insert(bound, "Late "), path)
    send(a.pid, :announce)
    Task.await(first)
    pid = EditSession.whereis(EditSession.ref_for(article))

    delayed =
      before_announcement(b, last, fn ->
        assert EditSession.text(pid, :values) == %{{:quotes, saved, :text} => "Late First"}
        assert_receive {:entry_saved, %{keys: %{quotes: %{^key => ^saved}}}} = delayed
        assert %{name: ^name, value: "Late First"} = next = text(peer, %{bind: true}, path)
        assert %{ok: true} = text(peer, insert(next, "More "), path)
        delayed
      end)

    assert_receive {:entry_saved, %{keys: %{quotes: %{^key => ^saved}}}}
    send(peer.pid, delayed)
    render_hook(form, "blur", %{"field" => "article[quotes][2][text]"})

    for view <- [a, b, peer] do
      await(fn ->
        params = article_params(view)
        get_in(params, ~w(article quotes 2 id)) == z and get_in(params, path) == "More Late First"
      end)

      assert %{name: ^name, value: "More Late First"} = text(view, %{bind: true}, path)
    end

    assert %{ok: true} = text(peer, insert(text(peer, %{bind: true}, path), "Still "), path)
    save(peer, "article", article_params(peer))
    assert [_, _, %{id: ^z, text: "Still More Late First"}] = Repo.reload!(article).quotes
    for {_, client} <- :sys.get_state(pid).clients, do: refute(Map.has_key?(client, :text_written))
  end

  test "a late first writer's announcement cannot move the surviving quote back to an obsolete ID", c do
    {article, a, b, form, key, path} = focused_quote(c)
    {peer, _} = third_editor(article, path)
    hold_notice(article, b)
    %{name: name} = text(b, %{bind: true}, path)
    first = pause_after_save(a)
    assert_receive {:written, %{quotes: [_, _, %{id: old}]}}, 5_000
    assert [_, _, %{id: ^old}] = Repo.reload!(article).quotes
    save(peer, "article", article_params(peer))
    assert_receive {:entry_saved, %{keys: %{quotes: %{^key => current}}}} = notice
    assert [_, _, %{id: id, text: "First"}] = Repo.reload!(article).quotes
    refute id == old
    assert current == "id-#{id}"
    assert get_in(article_params(peer), ~w(article quotes 2 id)) == id
    assert %{name: ^name} = text(peer, %{bind: true}, path)
    send(a.pid, :announce)
    Task.await(first)
    assert_receive {:entry_saved, %{keys: %{quotes: %{^key => ^current}}}} = late_notice
    assert [_, _, %{id: ^id}] = Repo.reload!(article).quotes
    assert get_in(article_params(a), ~w(article quotes 2 id)) == id
    assert %{name: ^name, value: "First"} = bound = text(peer, %{bind: true}, path)
    assert %{ok: true} = text(peer, insert(bound, "Next "), path)
    await(fn -> get_in(article_params(b), path) == "Next First" end)
    pid = EditSession.whereis(EditSession.ref_for(article))
    late = insert(text(peer, %{bind: true}, path), "During ")
    accept_during_write(peer, pid, {:update, {:entry, {:quotes, current, :text}}, name, late.update, nil}, article)
    save(peer, "article", article_params(peer))
    assert_receive {:late, :ok}
    assert [_, _, %{id: ^id, text: "Next First"}] = Repo.reload!(article).quotes
    assert EditSession.text(pid, :values) == %{{:quotes, current, :text} => "During Next First"}
    deliver_held_notice(b, late_notice, key, current)
    send(b.pid, notice)
    render_hook(form, "blur", %{"field" => "article[quotes][2][text]"})

    for view <- [a, b, peer] do
      assert get_in(article_params(view), ~w(article quotes 2 id)) == id
      assert get_in(article_params(view), path) == "During Next First"
      assert %{name: ^name, value: "During Next First"} = text(view, %{bind: true}, path)
    end

    assert %{ok: true} = text(b, insert(text(b, %{bind: true}, path), "Still "), path)
    await(fn -> get_in(article_params(peer), path) == "Still During Next First" end)
    save(b, "article", article_params(b))
    assert [_, _, %{id: ^id, text: "Still During Next First"}] = Repo.reload!(article).quotes
    assert Map.keys(:sys.get_state(pid).text.fields) == [{:entry, {:quotes, current, :text}}]
  end

  @tag :capture_log
  test "a rejected write with blocks keeps a new shared quote through an outside save", c do
    article = rich_article(c)
    {view, _} = live_form(c.conn, "/admin/articles/update/#{article.id}/rich_quotes", "article_form")
    rejected_quote(view, article, "article", true)
  end

  @tag :capture_log
  test "a rejected write without blocks keeps a new shared quote through an outside save", c do
    entry = Repo.insert!(%Brando.RichTextRows.Disagreeing{title: "Rows"})
    {view, _} = live_form(c.conn, "/admin/rich-rows/update/#{entry.id}", "disagreeing_form")
    rejected_quote(view, entry, "disagreeing", false)
  end

  defp rejected_quote(view, entry, root, blocks?) do
    params = fn -> form_params(render(view), "##{root}_form_form") end
    path = [root, "quotes", "0", "text"]
    key_path = [root, "quotes", "0", "_key"]
    view |> element("##{root}_quotes-table .add-entry-button") |> render_click()
    assert "new-" <> _ = key = get_in(params.(), key_path)
    %{name: name} = bound = text(view, %{bind: true}, path)
    assert %{ok: true} = text(view, append_rich(bound, "First"), path)
    # The text session acknowledges the edit before the fields draw it.
    await(fn -> get_in(params.(), path) == "<p>First</p>" end)
    assert form_assigns(view).row_edits.quotes.typed == %{}
    assert key in form_assigns(view).row_edits.quotes.added
    context = entry.__struct__.__modules__().context

    :sys.replace_state(view.pid, fn state ->
      Process.put({context, :prepare_update}, &Ecto.Changeset.add_error(&1, :title, "rejected at write"))
      state
    end)

    save(view, root, params.(), blocks?)
    assert {"rejected at write", _} = source(view).errors[:title]
    assert Repo.reload!(entry).quotes == []
    pid = EditSession.whereis(EditSession.ref_for(entry))
    refute Map.has_key?(:sys.get_state(pid).clients[view.pid], :text_written)
    assert :sys.get_state(pid).interrupted_rows == %{}
    assert get_in(params.(), path) == "<p>First</p>"
    entry |> Ecto.Changeset.change(title: "Renamed") |> Repo.update!() |> EditSession.sync_saved()
    await(fn -> get_in(params.(), [root, "title"]) == "Renamed" end)
    assert %{"0" => %{"_key" => ^key, "text" => "<p>First</p>"}} = get_in(params.(), [root, "quotes"])
    assert %{name: ^name, value: "<p>First</p>"} = next = text(view, %{bind: true}, path)
    assert %{ok: true} = text(view, append_rich(next, " more"), path)
    save(view, root, params.(), blocks?)
    assert %{title: "Renamed", quotes: [%{id: id, text: "<p>First more</p>"}]} = Repo.reload!(entry)
    assert get_in(params.(), [root, "quotes", "0", "id"]) == id
    assert %{name: ^name, value: "<p>First more</p>"} = text(view, %{bind: true}, path)
  end

  defp write_first(a, b, path) do
    %{name: name} = field = text(b, %{bind: true}, path)
    assert %{ok: true} = text(b, replace(field, "First"), path)
    await(fn -> get_in(article_params(a), path) == "First" end)
    task = pause_after_save(a)
    assert_receive {:written, written}, 5_000
    {name, written, task}
  end

  test "a title transfer without items cannot settle a pending item undo", c do
    item_undo(c, :unloaded)
  end

  test "a title transfer with stale preloaded items cannot settle a pending item undo", c do
    item_undo(c, :stale)
  end

  @tag :capture_log
  test "a title transfer without items keeps an interrupted writer's item undo during grace", c do
    item_undo(c, :interrupted)
  end

  defp item_undo(c, stage) do
    {article, item, a, b} = article_forms(c)
    stale = if stage == :stale, do: Repo.preload(article, :items, force: true)
    path = ~w(article items 0 label)
    key = {:items, "id-#{item.id}", :label}
    pid = EditSession.whereis(EditSession.ref_for(article))
    {name, %{items: [%{label: "First"}]}, task} = write_first(a, b, path)
    assert %{ok: true} = text(b, replace(text(b, %{bind: true}, path), "Item"), path)

    transfer = fn ->
      base = stale || Repo.get!(Brando.SyncTest.Article, article.id)
      result = base |> Ecto.Changeset.change(title: "Outside") |> Brando.Content.Transfer.update_entry!()
      baseline = :sys.get_state(pid).text.fields[{:entry, key}].initial

      if stale do
        assert [%{label: "Item"}] = result.items
        assert baseline == "First"
      else
        refute Ecto.assoc_loaded?(result.items)
        assert baseline == "Item"
      end

      assert Repo.reload!(item).label == "First"
      assert %{name: ^name, value: "Item"} = text(b, %{bind: true}, path)
    end

    views =
      if stage == :interrupted do
        :sys.replace_state(pid, &%{&1 | grace_ms: 30_000})
        fail_callback(a, task)
        await(fn -> not Map.has_key?(:sys.get_state(pid).clients, a.pid) end)
        :sys.replace_state(pid, &%{&1 | grace_ms: 0})
        transfer.()
        article |> Repo.reload!() |> Repo.preload(:items) |> EditSession.sync_saved()
        assert :sys.get_state(pid).interrupted_rows == %{}
        [b]
      else
        before_announcement(a, task, transfer)
        [a, b]
      end

    for view <- views do
      assert %{name: ^name, value: "Item"} = text(view, %{bind: true}, path)
      assert get_in(article_params(view), path) == "Item"
      assert get_in(article_params(view), ~w(article title)) == "Outside"
    end

    assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text)[key] == "Item"
    save(b, "article", article_params(b))
    assert %{title: "Outside", items: [%{label: "Item"}]} = article |> Repo.reload!() |> Repo.preload(:items)
    refute Map.has_key?(Brando.EditSession.Text.dirty(:sys.get_state(pid).text), key)
  end

  test "a title transfer preserves an undo after collection on an existing quote", c do
    {article, _, a, b} = article_forms(c)
    [quote, sibling] = article.quotes
    path = ~w(article quotes 0 text)
    title = ~w(article title)
    pristine = text(b, %{bind: true}, title)
    pid = EditSession.whereis(EditSession.ref_for(article))
    key = {:quotes, "id-#{quote.id}", :text}
    {name, %{quotes: [%{text: "First"}, _]}, task} = write_first(a, b, path)

    before_announcement(a, task, fn ->
      assert %{ok: true} = text(b, replace(text(b, %{bind: true}, path), "Start"), path)
      result = article |> Ecto.Changeset.change(title: "Outside") |> Brando.Content.Transfer.update_entry!()
      assert result.quotes == article.quotes
      assert [%{text: "First"}, _] = Repo.reload!(article).quotes
      await(fn -> get_in(article_params(b), title) == "Outside" end)
      assert %{value: "Outside"} = fresh = text(b, %{bind: true}, title)
      refute fresh.name == pristine.name
      assert %{name: ^name, value: "Start"} = text(b, %{bind: true}, path)
      assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text)[key] == "Start"
    end)

    for view <- [a, b] do
      assert %{name: ^name, value: "Start"} = text(view, %{bind: true}, path)
      assert get_in(article_params(view), path) == "Start"
    end

    assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text)[key] == "Start"
    save(b, "article", article_params(b))
    assert %{title: "Outside", quotes: [^quote, ^sibling]} = Repo.reload!(article)
    assert %{name: ^name, value: "Start"} = text(a, %{bind: true}, path)
    refute Map.has_key?(Brando.EditSession.Text.dirty(:sys.get_state(pid).text), key)
  end

  test "an outside write preserves a title undo while the form save is still in flight", c do
    {article, _, a, b} = article_forms(c)
    path = ~w(article title)
    {name, %{title: "First"} = written, task} = write_first(a, b, path)

    before_announcement(a, task, fn ->
      assert %{ok: true} = text(b, replace(text(b, %{bind: true}, path), "Rows"), path)
      written |> Ecto.Changeset.change(slug: "outside") |> Brando.Content.Transfer.update_entry!()
      assert %{name: ^name, value: "Rows"} = text(b, %{bind: true}, path)
    end)

    assert %{name: ^name, value: "Rows"} = text(a, %{bind: true}, path)
    save(b, "article", article_params(b))
    assert %{title: "Rows", slug: "outside"} = Repo.reload!(article)

    # Once saved, this same binding is pristine despite its nonzero revision.
    article |> Repo.reload!() |> Ecto.Changeset.change(title: "Replacement") |> Brando.Content.Transfer.update_entry!()
    assert %{value: "Replacement"} = text(b, %{bind: true}, path)
  end

  test "a peer save that omitted the title undo leaves it pending through an outside transfer", c do
    {article, _, a, b} = article_forms(c)
    path = ~w(article title)
    pid = EditSession.whereis(EditSession.ref_for(article))
    {name, %{title: "First"}, task} = write_first(a, b, path)

    before_announcement(a, task, fn ->
      assert %{ok: true} = text(b, replace(text(b, %{bind: true}, path), "Rows"), path)
      save(b, "article", article_params(b))
      # The undo matches B's old base, so Ecto leaves A's title in place.
      assert Repo.reload!(article).title == "First"
      assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text).title == "Rows"
      article |> Ecto.Changeset.change(slug: "outside") |> Brando.Content.Transfer.update_entry!()
      assert %{name: ^name, value: "Rows"} = text(b, %{bind: true}, path)
      assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text).title == "Rows"
    end)

    for view <- [a, b] do
      assert %{name: ^name, value: "Rows"} = text(view, %{bind: true}, path)
      assert get_in(article_params(view), path) == "Rows"
    end

    save(b, "article", article_params(b))
    assert %{title: "Rows", slug: "outside"} = Repo.reload!(article)
    refute Map.has_key?(Brando.EditSession.Text.dirty(:sys.get_state(pid).text), :title)
  end

  test "a peer awaiting the first save notice can omit its undo after the writer finishes", c do
    {article, _, a, b} = article_forms(c)
    path = ~w(article title)
    pid = EditSession.whereis(EditSession.ref_for(article))
    hold_notice(article, b)
    {name, %{title: "First"}, task} = write_first(a, b, path)
    assert %{ok: true} = text(b, replace(text(b, %{bind: true}, path), "Rows"), path)
    send(a.pid, :announce)
    Task.await(task)
    assert_receive {:entry_saved, _} = notice, 5_000
    refute Map.has_key?(:sys.get_state(pid).clients[a.pid], :text_written)
    assert source(b).data.title == "Rows"
    save(b, "article", article_params(b))
    assert Repo.reload!(article).title == "First"
    assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text).title == "Rows"
    article |> Ecto.Changeset.change(slug: "outside") |> Brando.Content.Transfer.update_entry!()

    for view <- [a, b] do
      assert %{name: ^name, value: "Rows"} = text(view, %{bind: true}, path)
      assert get_in(article_params(view), path) == "Rows"
    end

    send(b.pid, notice)
    assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text).title == "Rows"
    save(b, "article", article_params(b))
    assert %{title: "Rows", slug: "outside"} = Repo.reload!(article)
    refute Map.has_key?(Brando.EditSession.Text.dirty(:sys.get_state(pid).text), :title)
  end

  test "an earlier callback cannot block an outside replacement of a title already saved by a peer", c do
    outside_replacement(c, false)
  end

  test "redelivering a peer's saved update still lets an outside replacement through", c do
    outside_replacement(c, true)
  end

  test "an outside restore can match the title a previous writer already committed", c do
    outside_replacement(c, false, "First")
  end

  defp outside_replacement(c, redeliver?, replacement \\ "Outside") do
    {article, _, a, b} = article_forms(c)
    path = ~w(article title)
    pid = EditSession.whereis(EditSession.ref_for(article))
    {old, %{title: "First"}, task} = write_first(a, b, path)

    name =
      before_announcement(a, task, fn ->
        update = replace(text(b, %{bind: true}, path), "Second")
        assert %{ok: true} = text(b, update, path)
        save(b, "article", article_params(b))
        assert %{title: "Second"} = saved = Repo.reload!(article)
        if redeliver?, do: assert(%{ok: true} = text(b, update, path))
        saved |> Ecto.Changeset.change(title: replacement) |> Brando.Content.Transfer.update_entry!()
        assert %{name: name, value: ^replacement} = text(b, %{bind: true}, path)
        refute name == old
        refute Map.has_key?(Brando.EditSession.Text.dirty(:sys.get_state(pid).text), :title)
        name
      end)

    assert_saved_title(article, a, b, name, replacement)
  end

  test "a late callback can observe the outside restore before its notice arrives", c do
    {article, _, a, b} = article_forms(c)
    path = ~w(article title)
    {old, %{title: "First"}, task} = write_first(a, b, path)

    outside =
      before_announcement(a, task, fn ->
        assert %{ok: true} = text(b, replace(text(b, %{bind: true}, path), "Second"), path)
        save(b, "article", article_params(b))
        assert %{title: "Second"} = saved = Repo.reload!(article)
        saved |> Ecto.Changeset.change(title: "First") |> Repo.update!()
      end)

    assert %{name: name, value: "First"} = text(a, %{bind: true}, path)
    refute name == old
    EditSession.sync_saved(outside)
    assert_saved_title(article, a, b, name, "First")
  end

  test "an undo after collection stays pending when a form sees an outside commit before its notice", c do
    {article, _, a, b} = article_forms(c)
    path = ~w(article title)
    {name, %{title: "First"} = saved, task} = write_first(a, b, path)

    outside =
      before_announcement(a, task, fn ->
        assert %{ok: true} = text(b, replace(text(b, %{bind: true}, path), article.title), path)
        saved |> Ecto.Changeset.change(title: "Outside") |> Repo.update!()
      end)

    EditSession.sync_saved(outside)
    pid = EditSession.whereis(EditSession.ref_for(article))
    assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text).title == article.title
    for view <- [a, b], do: assert(%{name: ^name, value: "Rows"} = text(view, %{bind: true}, path))
    save(b, "article", article_params(b))
    assert Repo.reload!(article).title == article.title
    refute Map.has_key?(Brando.EditSession.Text.dirty(:sys.get_state(pid).text), :title)
  end

  test "a saved title follows an outside commit noticed before the form verifies", c do
    outside_during_verification(c, :before)
  end

  test "a saved title follows an outside commit noticed after the form verifies", c do
    outside_during_verification(c, :after)
  end

  defp outside_during_verification(c, order) do
    {article, _, a, b} = article_forms(c)
    path = ~w(article title)
    %{name: old} = bound = text(a, %{bind: true}, path)
    assert %{ok: true} = text(a, replace(bound, "First"), path)
    save(a, "article", article_params(a))
    assert %{title: "First"} = saved = Repo.reload!(article)
    assert %{name: ^old, value: "First"} = text(a, %{bind: true}, path)

    params = put_in(article_params(a), ~w(article year), "2026")
    a |> element("#article_form_form") |> render_change(Map.put(params, "_target", ~w(article year)))
    task = pause_after_save(a)
    assert_receive {:written, %{title: "First", year: 2026}}, 5_000

    # Commit independently and choose when to deliver the post-commit notice.
    outside =
      before_announcement(a, task, fn ->
        outside = saved |> Ecto.Changeset.change(title: "Outside") |> Repo.update!()
        if order == :before, do: EditSession.sync_saved(outside)
        outside
      end)

    assert %{name: name, value: "Outside"} = text(a, %{bind: true}, path)
    if order == :after, do: EditSession.sync_saved(outside)
    refute name == old
    assert_saved_title(article, a, b, name, "Outside")
    assert Repo.reload!(article).year == 2026
  end

  defp assert_saved_title(article, a, b, name, title) do
    path = ~w(article title)
    pid = EditSession.whereis(EditSession.ref_for(article))

    for view <- [a, b] do
      assert %{name: ^name, value: ^title} = text(view, %{bind: true}, path)
      assert get_in(article_params(view), path) == title
    end

    refute Map.has_key?(Brando.EditSession.Text.dirty(:sys.get_state(pid).text), :title)
    save(b, "article", article_params(b))
    assert Repo.reload!(article).title == title
    for view <- [a, b], do: assert(%{name: ^name, value: ^title} = text(view, %{bind: true}, path))
  end

  @tag :capture_log
  test "a callback failure keeps a later undo on an existing row during grace", c do
    {article, _, a, b} = article_forms(c)
    path = ~w(article quotes 0 text)
    pid = EditSession.whereis(EditSession.ref_for(article))
    :sys.replace_state(pid, &%{&1 | grace_ms: 30_000})
    {name, %{quotes: [%{text: "First"}, _]}, task} = write_first(a, b, path)
    assert %{ok: true} = text(b, replace(text(b, %{bind: true}, path), "Start"), path)
    fail_callback(a, task)
    await(fn -> not Map.has_key?(:sys.get_state(pid).clients, a.pid) end)
    :sys.replace_state(pid, &%{&1 | grace_ms: 0})
    article |> Ecto.Changeset.change(title: "Outside") |> Brando.Content.Transfer.update_entry!()
    assert %{name: ^name, value: "Start"} = text(b, %{bind: true}, path)
    assert :sys.get_state(pid).interrupted_rows == %{}
    save(b, "article", article_params(b))
    assert %{title: "Outside", quotes: [%{text: "Start"}, _]} = Repo.reload!(article)
  end

  test "outside verification keeps a loaded association alongside the refreshed article fields", c do
    {article, item, a, _} = article_forms(c)
    path = ~w(article items 0 label)
    assert %{value: "Item"} = text(a, %{bind: true}, path)
    item |> Ecto.Changeset.change(label: "Changed") |> Repo.update!()

    article
    |> Repo.preload(:items, force: true)
    |> Ecto.Changeset.change(title: "Outside")
    |> Brando.Content.Transfer.update_entry!()

    assert %{value: "Changed"} = text(a, %{bind: true}, path)
    assert get_in(article_params(a), path) == "Changed"
  end

  test "an outside URI change with a stale title leaves the verified page title pristine", c do
    %{a: a, b: b, page: page} = c
    %{name: name} = bound = text(a, %{bind: true})
    assert %{ok: true} = text(a, replace(bound, "First"))
    save(a, "page", form_params(render(a), "#page_form_form"))
    assert Repo.reload!(page).title == "First"
    uri = "outside-#{page.id}"
    stale = page |> Ecto.Changeset.change(uri: uri) |> Brando.Content.Transfer.update_entry!()
    assert stale.title == page.title
    assert %{title: "First", uri: ^uri} = Repo.reload!(page)
    for view <- [a, b], do: assert(%{name: ^name, value: "First"} = text(view, %{bind: true}))
    save(b, "page", form_params(render(b), "#page_form_form"))
    assert %{title: "First", uri: ^uri} = Repo.reload!(page)
  end

  test "outside verification covers an item first bound while the scoped read is running", c do
    {article, item, a, b} = article_forms(c)
    path = ~w(article items 0 label)
    assert %{value: "Rows"} = text(a, %{bind: true}, ~w(article title))
    item |> Ecto.Changeset.change(label: "Changed") |> Repo.update!()
    {writer, ref} = pause_outside_read(Repo.preload(article, :items, force: true))
    assert %{name: old, value: "Item"} = text(b, %{bind: true}, path)
    send(writer.pid, {:write, ref})
    Task.await(writer)

    assert %{name: name, value: "Changed"} = bound = text(b, %{bind: true}, path)
    refute old == name
    assert %{name: ^name, value: "Changed"} = text(a, %{bind: true}, path)
    for view <- [a, b], do: assert(get_in(article_params(view), path) == "Changed")
    assert %{ok: true} = text(b, insert(bound, "Still "), path)
    await(fn -> get_in(article_params(a), path) == "Still Changed" end)
    save(a, "article", article_params(a))
    assert Repo.reload!(item).label == "Still Changed"
  end

  test "an outside verification retried after another transfer keeps the newer title", c do
    {article, _, a, b} = article_forms(c)
    title = ~w(article title)
    assert %{value: "Rows"} = text(a, %{bind: true}, title)
    {first, ref} = pause_outside_read(article |> Ecto.Changeset.change(title: "First") |> Repo.update!())
    article |> Ecto.Changeset.change(title: "Second") |> Brando.Content.Transfer.update_entry!()
    assert %{name: name, value: "Second"} = text(b, %{bind: true}, title)
    send(first.pid, {:write, ref})
    Task.await(first)

    for view <- [a, b] do
      assert %{name: ^name, value: "Second"} = text(view, %{bind: true}, title)
      assert get_in(article_params(view), title) == "Second"
    end

    save(a, "article", article_params(a))
    assert Repo.reload!(article).title == "Second"
  end

  defp pause_outside_read(written) do
    test = self()
    ref = make_ref()
    on_exit(fn -> :telemetry.detach(ref) end)

    writer =
      Task.async(fn ->
        config = {test, self(), ref, Brando.SyncTest.Article.__schema__(:source)}
        :ok = :telemetry.attach(ref, [:brando_integration, :repo, :query], &__MODULE__.pause_verification/4, config)
        EditSession.sync_saved(written)
      end)

    assert_receive {:collected, ^ref}, 5_000
    {writer, ref}
  end

  def pause_verification(_, _, %{source: source, query: "SELECT " <> _}, {test, writer, ref, source})
      when writer == self(),
      do: pause_writer(test, ref)

  def pause_verification(_, _, _, _), do: :ok

  test "outside saves preserve an undo accepted after the new quote was collected", c do
    {article, a, b, form, key, path} = focused_quote(c)
    %{name: name} = bound = text(b, %{bind: true}, path)
    task = pause_after_save(a)
    assert_receive {:written, %{quotes: [_, _, %{id: x, text: "First"}]}}, 5_000
    pid = EditSession.whereis(EditSession.ref_for(article))
    saved = {:quotes, "id-#{x}", :text}

    before_announcement(a, task, fn ->
      assert %{ok: true} = text(b, replace(bound, ""), path)
      assert get_in(article_params(b), ~w(article quotes 2 _key)) == key

      for title <- ["Outside", "Again"] do
        article |> Repo.reload!() |> Ecto.Changeset.change(title: title) |> Repo.update!() |> EditSession.sync_saved()
        await(fn -> get_in(article_params(b), ~w(article title)) == title end)
        assert %{name: ^name, value: ""} = text(b, %{bind: true}, path)
        assert get_in(article_params(b), path) == ""
        assert Brando.EditSession.Text.dirty(:sys.get_state(pid).text)[saved] == ""
      end
    end)

    render_hook(form, "blur", %{"field" => "article[quotes][2][text]"})

    for view <- [a, b] do
      await(fn -> get_in(article_params(view), ~w(article quotes 2 id)) == x end)
      assert get_in(article_params(view), path) == ""
      assert %{name: ^name, value: ""} = text(view, %{bind: true}, path)
    end

    assert %{ok: true} = text(b, insert(text(b, %{bind: true}, path), "Next"), path)
    await(fn -> get_in(article_params(a), path) == "Next" end)
    save(b, "article", article_params(b))
    assert %{title: "Again", quotes: [_, _, %{id: ^x, text: "Next"}]} = Repo.reload!(article)
  end

  test "a transfer returning stale quotes keeps the committed replacement and pending edit", c do
    {article, a, b, path, name, z, task} = writing_quote(c, true)

    before_announcement(b, task, fn ->
      assert %{name: ^name} = field = text(a, %{bind: true}, path)
      assert %{ok: true} = text(a, append_rich(field, " late"), path)
      result = article |> Ecto.Changeset.change(title: "Outside") |> Brando.Content.Transfer.update_entry!()
      assert result.quotes == []
      assert [%{id: ^z, text: "<p>First</p>"}] = Repo.reload!(article).quotes
      await(fn -> get_in(article_params(a), ~w(article title)) == "Outside" end)
      assert get_in(article_params(a), path) == "<p>First late</p>"
      assert %{name: ^name, value: "<p>First late</p>"} = next = text(a, %{bind: true}, path)
      assert %{ok: true} = text(a, append_rich(next, " more"), path)
    end)

    assert %{name: ^name, value: "<p>First late more</p>"} = text(b, %{bind: true}, path)
    save(a, "article", article_params(a))
    assert %{title: "Outside", quotes: [%{id: ^z, text: "<p>First late more</p>"}]} = Repo.reload!(article)
    article |> Repo.reload!() |> Ecto.Changeset.change(quotes: []) |> Brando.Content.Transfer.update_entry!()
    await(fn -> get_in(article_params(a), ~w(article quotes)) == "" end)
    assert :sys.get_state(EditSession.whereis(EditSession.ref_for(article))).text.fields == %{}
  end

  @tag :capture_log
  test "a raised after_save leaves the committed replacement bound for a joining editor", c do
    c |> interrupted_write() |> save_interrupted_quote()
  end

  @tag :capture_log
  test "a sibling broadcast after expiry keeps the committed ID through an outside transfer", c do
    {article, a, peer, path, name, z, pid} = joined = interrupted_write(c)
    a |> element(".add-entry-button") |> render_click()
    key = get_in(article_params(a), ~w(article quotes 1 _key))
    assert "new-" <> _ = key
    await(fn -> get_in(article_params(peer), ~w(article quotes 1 _key)) == key end)
    assert get_in(article_params(peer), ~w(article quotes 0 id)) == z
    article |> Ecto.Changeset.change(title: "Outside") |> Brando.Content.Transfer.update_entry!()

    for view <- [a, peer] do
      await(fn -> get_in(article_params(view), ~w(article title)) == "Outside" end)
      assert get_in(article_params(view), ~w(article quotes 0 id)) == z
      assert %{name: ^name, value: "<p>First late more</p>"} = text(view, %{bind: true}, path)
      assert get_in(article_params(view), path) == "<p>First late more</p>"
    end

    assert get_in(article_params(a), ~w(article quotes 1 _key)) == key
    assert Map.keys(:sys.get_state(pid).text.fields) == [{:entry, {:quotes, "id-#{z}", :text}}]
    save_interrupted_quote(joined)
    assert Repo.reload!(article).title == "Outside"
  end

  defp interrupted_write(c) do
    {article, a, b, path, name, z, task} = writing_quote(c, true)
    pid = EditSession.whereis(EditSession.ref_for(article))
    :sys.replace_state(pid, &%{&1 | grace_ms: 30_000})
    assert %{name: ^name} = field = text(a, %{bind: true}, path)
    assert %{ok: true} = text(a, append_rich(field, " late"), path)
    fail_callback(b, task)
    await(fn -> not Map.has_key?(:sys.get_state(pid).clients, b.pid) end)

    id = "id-#{z}"
    {:ok, ^pid, _, _} = EditSession.join_text(EditSession.ref_for(article), rows: [{:quotes, id}])
    bind = {:bind, {:entry, {:quotes, id, :text}}, :rich, "<p>First</p>"}
    assert {:ok, %{name: ^name, value: "<p>First late</p>"}} = EditSession.text(pid, bind)
    EditSession.leave(pid, :shared_text)

    user = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    conn = log_in_user(Phoenix.ConnTest.build_conn(), user)
    {peer, _} = live_form(conn, "/admin/articles/update/#{article.id}/rich_quotes", "article_form")
    await(fn -> form_assigns(peer).field_clocks[:quotes] != nil end)
    assert get_in(article_params(peer), ~w(article quotes 0 id)) == z
    assert %{name: ^name, value: "<p>First late</p>"} = next = text(peer, %{bind: true}, path)
    assert get_in(article_params(peer), path) == "<p>First late</p>"
    assert map_size(:sys.get_state(pid).text.fields) == 1
    [token] = Map.keys(:sys.get_state(pid).interrupted_rows)
    send(pid, {:expire_rows, token})
    assert :sys.replace_state(pid, &%{&1 | grace_ms: 0}).interrupted_rows == %{}
    assert %{ok: true} = text(peer, append_rich(next, " more"), path)
    await(fn -> get_in(article_params(a), path) == "<p>First late more</p>" end)

    {article, a, peer, path, name, z, pid}
  end

  defp save_interrupted_quote({article, a, peer, path, name, z, pid}) do
    save(peer, "article", article_params(peer))
    assert [%{id: ^z, text: "<p>First late more</p>"}] = Repo.reload!(article).quotes

    for view <- [a, peer] do
      assert %{name: ^name, value: "<p>First late more</p>"} = text(view, %{bind: true}, path)
    end

    assert Map.keys(:sys.get_state(pid).text.fields) == [{:entry, {:quotes, "id-#{z}", :text}}]
  end

  defp fail_callback(view, task) do
    prior = Process.flag(:trap_exit, true)
    ref = Process.monitor(view.pid)
    {_, _, proxy} = view.proxy

    try do
      send(view.pid, :fail_callback)
      assert_receive {:DOWN, ^ref, :process, _, {%RuntimeError{message: "after_save failed"}, _}}, 5_000
      assert_receive {:EXIT, ^proxy, _}, 5_000
      assert {:exit, _} = Task.yield(task, 5_000)
    after
      Process.flag(:trap_exit, prior)
    end
  end

  test "a refused write releases its candidate ID and the next save keeps the binding", c do
    {article, a, b, _, key, path} = focused_quote(c)
    %{name: name} = text(b, %{bind: true}, path)
    pid = EditSession.whereis(EditSession.ref_for(article))
    source = source(a)
    form = %{assigns: form_assigns(a)}

    :sys.replace_state(a.pid, fn state ->
      alias BrandoAdmin.Components.Form.SharedText

      assert {:error, :forbidden} =
               SharedText.with_row_ids(form, source, %{}, fn changeset, save ->
                 row = List.last(changeset.changes.quotes)
                 id = "id-#{Ecto.Changeset.get_field(row, :id)}"
                 assert save.written_rows == %{quotes: %{key => id}}
                 assert :sys.get_state(pid).clients[self()].text_written.keys == save.written_rows
                 {:error, :forbidden}
               end)

      state
    end)

    refute Map.has_key?(:sys.get_state(pid).clients[a.pid], :text_written)
    assert %{name: ^name} = field = text(a, %{bind: true}, path)
    assert %{ok: true} = text(a, insert(field, "Next "), path)
    save(a, "article", article_params(a))
    assert [_, _, %{text: "Next First"}] = Repo.reload!(article).quotes
    assert %{name: ^name, value: "Next First"} = text(b, %{bind: true}, path)
  end

  defp before_announcement(view, task, check) do
    check.()
  after
    send(view.pid, :announce)
    Task.await(task)
  end

  defp writing_quote(c, replace?) do
    article = rich_article(c)
    {b, _} = live_form(c.other_conn, "/admin/articles/update/#{article.id}/rich_quotes", "article_form")
    {a, path, name} = rich_quote(c, article)
    await(fn -> get_in(article_params(b), path) == "<p>First</p>" end)
    key = get_in(article_params(b), ~w(article quotes 0 _key))

    if replace? do
      hold_notice(article, b)
      save(a, "article", article_params(a))
      assert [%{id: y}] = Repo.reload!(article).quotes
      assert get_in(article_params(a), ~w(article quotes 0 id)) == y
    end

    assert get_in(article_params(b), ~w(article quotes 0 _key)) == key
    task = pause_after_save(b)
    assert_receive {:written, %{quotes: [%{id: z}]}}, 5_000
    assert [%{id: ^z}] = Repo.reload!(article).quotes
    {article, a, b, path, name, z, task}
  end

  test "a joiner on the committed ID shares the temporary quote before the notice", c do
    join_during_write(c, false)
  end

  test "a joiner on a replacement ID shares the previous quote before the notice", c do
    join_during_write(c, true)
  end

  defp join_during_write(c, replace?) do
    {article, a, b, path, name, z, task} = writing_quote(c, replace?)
    id = "id-#{z}"
    key = {:entry, {:quotes, id, :text}}
    {:ok, pid, _, _} = EditSession.join_text(EditSession.ref_for(article), rows: [{:quotes, id}])
    bind = {:bind, key, :rich, "<p>First</p>"}
    cursor = %{"anchor" => %{}, "head" => %{}}

    before_announcement(b, task, fn ->
      assert {:ok, joined} = EditSession.text(pid, bind)
      assert %{name: ^name} = field = text(a, %{bind: true}, path)
      assert %{ok: true} = text(a, append_rich(field, " A"), path)
      assert joined.name == name
      assert_receive {:edit_text, ^pid, {:change, ^key, %{name: ^name, value: "<p>First A</p>"}, _}}
      assert {:ok, %{name: ^name, value: "<p>First A</p>"} = next} = EditSession.text(pid, bind)
      delta = append_rich(Map.put(next, :kind, :rich), " C")
      assert :ok = EditSession.text(pid, {:update, key, name, delta.update, nil})
      await(fn -> get_in(article_params(a), path) == "<p>First A C</p>" end)
      assert :ok = EditSession.text(pid, {:cursor, key, name, %{id: c.me.id}, cursor})
      assert_push_event(a, "b:text:cursor", %{name: ^name, cursor: ^cursor})
    end)

    assert %{name: ^name, value: "<p>First A C</p>", cursors: [%{cursor: ^cursor}]} =
             latest = text(a, %{bind: true}, path)

    assert %{ok: true} = text(a, append_rich(latest, " more"), path)
    await(fn -> get_in(article_params(b), path) == "<p>First A C more</p>" end)
    save(a, "article", article_params(a))
    assert [%{id: ^z, text: "<p>First A C more</p>"}] = Repo.reload!(article).quotes
    state = :sys.get_state(pid)
    assert Map.keys(state.text.fields) == [key]

    for {_, client} <- state.clients do
      refute Map.has_key?(client, :text_written)
      assert client.text_rows == %{{:quotes, id} => :local}
    end
  end

  test "an outside save can see the replacement quote before its writer announces", c do
    {article, a, b, path, name, z, task} = writing_quote(c, true)
    cursor = %{"anchor" => %{}, "head" => %{}}

    before_announcement(b, task, fn ->
      title = text(a, %{bind: true}, ~w(article title))
      assert %{name: ^name} = field = text(a, %{bind: true}, path)
      assert %{ok: true} = text(a, append_rich(field, " late"), path)
      text(a, %{name: name, cursor: cursor}, path)
      article |> Repo.reload!() |> Ecto.Changeset.change(title: "Outside") |> Repo.update!() |> EditSession.sync_saved()
      await(fn -> get_in(article_params(a), ~w(article title)) == "Outside" end)
      refute text(a, %{bind: true}, ~w(article title)).name == title.name
      assert %{name: ^name, value: "<p>First late</p>"} = next = text(a, %{bind: true}, path)
      assert %{ok: true} = text(a, append_rich(next, " more"), path)
    end)

    assert %{name: ^name, value: "<p>First late more</p>", cursors: [%{cursor: ^cursor}]} = text(b, %{bind: true}, path)
    save(a, "article", article_params(a))
    assert %{title: "Outside", quotes: [%{id: ^z, text: "<p>First late more</p>"}]} = Repo.reload!(article)
  end

  test "a stale submit inserting a note cannot acknowledge a quote dropped before casting", c do
    entry = Repo.insert!(%Brando.RichTextRows.Disagreeing{title: "Lists"})
    url = "/admin/rich-rows/update/#{entry.id}"
    {a, _} = live_form(c.conn, url, "disagreeing_form")
    {b, _} = live_form(c.other_conn, url, "disagreeing_form")
    params = fn view -> form_params(render(view), "#disagreeing_form_form") end
    path = ~w(disagreeing quotes 0 text)
    a |> element("#disagreeing_quotes-table .add-entry-button") |> render_click()
    assert %{ok: true} = text(a, append_rich(text(a, %{bind: true}, path), "Quote"), path)
    await(fn -> get_in(params.(b), path) == "<p>Quote</p>" end)
    hold_notice(entry, a)
    b |> element("#disagreeing_notes-table .add-entry-button") |> render_click()
    stale = put_in(params.(b), ~w(disagreeing notes 0 credit), "Note")
    save(a, "disagreeing", params.(a), false)
    assert %{quotes: [%{id: y}], notes: []} = Repo.reload!(entry)
    await(fn -> get_in(params.(b), ~w(disagreeing quotes 0 id)) == y end)
    refute params.(b)["_form_rev"] == stale["_form_rev"]
    %{name: name} = field = text(a, %{bind: true}, path)
    late = append_rich(field, " late")
    pid = EditSession.whereis(EditSession.ref_for(entry))
    key = {:entry, {:quotes, "id-#{y}", :text}}

    :sys.replace_state(b.pid, fn state ->
      :ok = EditSession.text(pid, {:update, key, name, late.update, nil})

      receive do
        {:edit_text, ^pid, {:change, ^key, _, _}} -> state
      after
        5_000 -> flunk("the quote edit was never delivered")
      end
    end)

    assert get_in(params.(b), path) == "<p>Quote</p>"
    save(b, "disagreeing", stale, false)
    assert %{quotes: [%{id: ^y, text: "<p>Quote</p>"}], notes: [%{id: id, credit: "Note"}]} = Repo.reload!(entry)
    assert %{name: ^name, value: "<p>Quote late</p>"} = next = text(b, %{bind: true}, path)
    assert %{ok: true} = text(b, append_rich(next, " more"), path)
    await(fn -> get_in(params.(a), path) == "<p>Quote late more</p>" end)
    save(b, "disagreeing", params.(b), false)

    assert %{quotes: [%{id: ^y, text: "<p>Quote late more</p>"}], notes: [%{id: ^id, credit: "Note"}]} =
             Repo.reload!(entry)
  end

  test "a late writer promotes the surviving note even when another save superseded its quote", c do
    entry = Repo.insert!(%Brando.RichTextRows.Disagreeing{title: "Lists"})
    url = "/admin/rich-rows/update/#{entry.id}"
    open = fn conn -> elem(live_form(conn, url, "disagreeing_form"), 0) end
    params = fn view -> form_params(render(view), "#disagreeing_form_form") end
    a = open.(c.conn)
    b = open.(c.other_conn)
    user = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    peer = open.(log_in_user(Phoenix.ConnTest.build_conn(), user))
    quote_path = ~w(disagreeing quotes 0 text)
    quote_key = ~w(disagreeing quotes 0 _key)
    note_key = ~w(disagreeing notes 0 _key)
    note = ~w(disagreeing notes 0 credit)
    a |> element("#disagreeing_quotes-table .add-entry-button") |> render_click()
    key = get_in(params.(a), quote_key)
    assert "new-" <> _ = key
    await(fn -> match?(%{"0" => %{"_key" => ^key}}, get_in(params.(peer), ~w(disagreeing quotes))) end)
    %{name: quote_name} = quote_field = text(peer, %{bind: true}, quote_path)
    assert %{ok: true} = text(peer, append_rich(quote_field, "Quote"), quote_path)
    await(fn -> get_in(params.(a), quote_path) == "<p>Quote</p>" end)
    hold_notice(entry, peer)
    a |> element("#disagreeing_notes-table .add-entry-button") |> render_click()
    other = get_in(params.(a), note_key)
    assert "new-" <> _ = other
    await(fn -> match?(%{"0" => %{"_key" => ^other}}, get_in(params.(b), ~w(disagreeing notes))) end)
    assert get_in(params.(peer), ~w(disagreeing notes)) == ""
    assert %{ok: true} = text(b, insert(text(b, %{bind: true}, note), "Note"), note)
    await(fn -> get_in(params.(a), note) == "Note" end)
    %{name: name} = bound = text(b, %{bind: true}, note)
    first = pause_after_save(a, "disagreeing")
    assert_receive {:written, %{quotes: [%{id: old}], notes: [%{id: id, credit: "Note"}]}}, 5_000
    assert %{ok: true} = text(b, insert(bound, "Late "), note)
    save(peer, "disagreeing", params.(peer), false)
    assert_receive {:entry_saved, %{keys: %{quotes: %{^key => current}}}}
    assert %{quotes: [%{id: quote_id, text: "<p>Quote</p>"}], notes: [%{id: ^id, credit: "Note"}]} = Repo.reload!(entry)
    refute quote_id == old
    assert current == "id-#{quote_id}"
    assert %{name: ^quote_name} = latest = text(peer, %{bind: true}, quote_path)
    assert %{ok: true} = text(peer, append_rich(latest, " after"), quote_path)
    send(a.pid, :announce)
    Task.await(first)
    assert_receive {:entry_saved, %{keys: %{quotes: %{^key => ^current}, notes: %{^other => saved}}}} = notice
    assert saved == "id-#{id}"
    send(peer.pid, notice)
    pid = EditSession.whereis(EditSession.ref_for(entry))
    assert EditSession.text(pid, :values)[{:notes, saved, :credit}] == "Late Note"

    for view <- [a, b, peer] do
      await(fn ->
        form = params.(view)

        get_in(form, ~w(disagreeing quotes 0 id)) == quote_id and get_in(form, ~w(disagreeing notes 0 id)) == id and
          get_in(form, quote_path) == "<p>Quote after</p>" and get_in(form, note) == "Late Note"
      end)

      assert %{name: ^quote_name, value: "<p>Quote after</p>"} = text(view, %{bind: true}, quote_path)
      assert %{name: ^name, value: "Late Note"} = text(view, %{bind: true}, note)
    end

    assert %{ok: true} = text(peer, insert(text(peer, %{bind: true}, note), "More "), note)
    await(fn -> get_in(params.(b), note) == "More Late Note" end)
    save(b, "disagreeing", params.(b), false)

    assert %{quotes: [%{id: ^quote_id, text: "<p>Quote after</p>"}], notes: [%{id: ^id, credit: "More Late Note"}]} =
             Repo.reload!(entry)
  end

  test "a late writer cannot retire a replacement after the original quote is gone", c do
    {article, a, b, _, key, path} = focused_quote(c)
    {peer, form} = third_editor(article, path)
    hold_notice(article, b)
    first = pause_after_save(a)
    assert_receive {:written, %{quotes: [_, _, %{id: old}]}}, 5_000
    save(peer, "article", article_params(peer))
    assert_receive {:entry_saved, %{keys: %{quotes: %{^key => current}}}}
    assert [_, _, %{id: interim}] = Repo.reload!(article).quotes
    assert current == "id-#{interim}"
    refute old == interim
    drop_quote(peer, form, "2")
    peer |> with_target(cid_of(peer, ~s(input[name="article[quotes][0][text]"]))) |> render_click("add_subentry", %{})
    assert %{ok: true} = text(peer, insert(text(peer, %{bind: true}, path), "Replacement"), path)
    save(peer, "article", article_params(peer))
    assert_receive {:entry_saved, _}
    assert [_, _, %{id: id, text: "Replacement"}] = Repo.reload!(article).quotes
    refute id in [old, interim]
    %{name: name} = bound = text(peer, %{bind: true}, path)
    assert %{ok: true} = text(peer, insert(bound, "Pending "), path)
    await(fn -> get_in(article_params(peer), path) == "Pending Replacement" end)
    send(a.pid, :announce)
    Task.await(first)
    assert_receive {:entry_saved, %{keys: %{quotes: %{^key => nil}}}} = notice
    send(peer.pid, notice)
    assert get_in(article_params(peer), ~w(article quotes 2 id)) == id
    assert get_in(article_params(peer), path) == "Pending Replacement"
    assert %{name: ^name, value: "Pending Replacement"} = next = text(peer, %{bind: true}, path)
    assert %{ok: true} = text(peer, insert(next, "Still "), path)
    await(fn -> get_in(article_params(a), path) == "Still Pending Replacement" end)
    assert %{error: true} = text(b, %{bind: true}, path)
    save(peer, "article", article_params(peer))
    assert [_, _, %{id: ^id, text: "Still Pending Replacement"}] = Repo.reload!(article).quotes
  end

  test "a writer missing the save notice cannot retire an unseen saved quote by saving the title", c do
    {article, _, a, b} = article_forms(c)
    hold_notice(article, b)
    path = ~w(article quotes 2 text)
    a |> with_target(cid_of(a, ~s(input[name="article[quotes][0][text]"]))) |> render_click("add_subentry", %{})
    assert %{ok: true} = text(a, insert(text(a, %{bind: true}, path), "Quote"), path)
    save(a, "article", article_params(a))
    assert [_, _, %{id: id, text: "Quote"}] = Repo.reload!(article).quotes
    assert is_nil(get_in(article_params(b), path))
    %{name: name} = bound = text(a, %{bind: true}, path)
    assert %{ok: true} = text(a, insert(bound, "Late "), path)
    save(b, "article", put_in(article_params(b), ~w(article title), "Changed"))
    assert %{title: "Changed", quotes: [_, _, %{id: ^id, text: "Quote"}]} = Repo.reload!(article)
    await(fn -> get_in(article_params(a), ~w(article title)) == "Changed" end)
    assert %{name: ^name, value: "Late Quote"} = next = text(a, %{bind: true}, path)
    assert %{ok: true} = text(a, insert(next, "Still "), path)
    await(fn -> get_in(article_params(b), path) == "Still Late Quote" end)
    save(a, "article", article_params(a))
    assert [_, _, %{id: ^id, text: "Still Late Quote"}] = Repo.reload!(article).quotes
  end

  test "blur between the two notices takes the surviving ID", c do
    {article, a, b, form, key, path} = focused_quote(c)
    {peer, _} = third_editor(article, path)
    %{name: name} = text(b, %{bind: true}, path)
    hold_notice(article, [b, peer])
    save(a, "article", article_params(a))
    assert_receive {:entry_saved, %{keys: %{quotes: %{^key => first}}}} = notice
    deliver_held_notice(b, notice, key, first)
    save(peer, "article", article_params(peer))
    assert_receive {:entry_saved, _} = second
    assert [_, _, %{id: id}] = Repo.reload!(article).quotes
    render_hook(form, "blur", %{"field" => "article[quotes][2][text]"})
    assert get_in(article_params(b), ~w(article quotes 2 id)) == id
    assert %{name: ^name} = bound = text(b, %{bind: true}, path)
    assert %{ok: true} = text(b, insert(bound, "More "), path)
    send(b.pid, second)
    send(b.pid, notice)
    assert %{name: ^name, value: "More First"} = text(b, %{bind: true}, path)
    save(b, "article", article_params(b))
    assert [_, _, %{id: ^id, text: "More First"}] = Repo.reload!(article).quotes
  end

  test "the original writer can stay focused while a second save replaces the first ID", c do
    original_writer(c, :blur)
  end

  test "the original writer can save before the replacement ID reaches the form", c do
    original_writer(c, :save)
  end

  defp original_writer(c, action) do
    {article, a, b, _, key, path} = focused_quote(c)
    hold_notice(article, [a, b])
    save(a, "article", article_params(a))
    assert_receive {:entry_saved, %{keys: %{quotes: %{^key => first}}}}
    form = with_target(a, cid_of(a, "#article_form-el"))
    render_hook(form, "focus", %{"field" => "article[quotes][2][text]"})
    %{name: name} = original = text(a, %{bind: true}, path)
    save(b, "article", article_params(b))
    assert_receive {:entry_saved, %{keys: %{quotes: %{^key => second}}}} = notice
    assert [_, _, %{id: id}] = Repo.reload!(article).quotes
    assert second == "id-#{id}"
    assert %{ok: true} = text(a, insert(original, "Late "), path)
    await(fn -> get_in(article_params(b), path) == "Late First" end)

    if action == :blur do
      send(a.pid, notice)
      await(fn -> get_in(form_assigns(a), [:held_remote, :quotes, :keys, first]) == second end)
      assert %{name: ^name, value: "Late First"} = text(a, %{bind: true}, path)
      render_hook(form, "blur", %{"field" => "article[quotes][2][text]"})
      assert get_in(article_params(a), ~w(article quotes 2 id)) == id
    end

    assert %{name: ^name, value: "Late First"} = text(a, %{bind: true}, path)
    save(a, "article", article_params(a))
    assert [_, _, %{id: ^id, text: "Late First"}] = Repo.reload!(article).quotes
    send(a.pid, notice)
    assert %{name: ^name, value: "Late First"} = text(a, %{bind: true}, path)
  end

  test "a peer saving a received removal retires the discarded temporary quote", c do
    {article, a, b, _, key, path} = new_quote(c)
    old = text(a, %{bind: true}, path)
    assert %{ok: true} = text(a, insert(old, "Discard"), path)
    await(fn -> get_in(article_params(b), path) == "Discard" end)
    pid = EditSession.whereis(EditSession.ref_for(article))
    assert {:ok, ^pid, _, _} = EditSession.join_text(EditSession.ref_for(article), [])
    drop_quote(a, with_target(a, cid_of(a, "#article_form-el")), "2")
    await(fn -> is_nil(get_in(article_params(b), path)) end)
    GenServer.stop(a.pid)
    assert EditSession.text(pid, :values) == %{{:quotes, key, :text} => "Discard"}
    save(b, "article", put_in(article_params(b), ~w(article title), "Renamed"))
    assert %{title: "Renamed", quotes: [_, _]} = Repo.reload!(article)
    assert {values, versions, _} = EditSession.text(pid, :collect)
    assert {values, versions} == {%{}, %{}}
    late = insert(old, "Late ")
    assert :error = EditSession.text(pid, {:update, {:entry, {:quotes, key, :text}}, old.name, late.update, nil})
    assert :sys.get_state(pid).text.fields == %{}
  end

  test "a read recheck keeps a received removal until the peer saves", c do
    {article, a, b, _, _, path} = new_quote(c)
    assert %{ok: true} = text(a, insert(text(a, %{bind: true}, path), "Discard"), path)
    await(fn -> get_in(article_params(b), path) == "Discard" end)
    drop_quote(a, with_target(a, cid_of(a, "#article_form-el")), "2")
    await(fn -> is_nil(get_in(article_params(b), path)) end)
    GenServer.stop(a.pid)
    Phoenix.LiveView.send_update(b.pid, BrandoAdmin.Components.Form, id: "article_form", event: "recheck_reads")
    save(b, "article", put_in(article_params(b), ~w(article title), "Renamed"))
    assert %{title: "Renamed", quotes: [_, _]} = Repo.reload!(article)
    pid = EditSession.whereis(EditSession.ref_for(article))
    assert :sys.get_state(pid).text.fields == %{}
  end

  test "a read recheck preserves the removal even while a focused peer still displays the quote", c do
    {article, a, b, _, key, path} = new_quote(c)
    assert %{ok: true} = text(a, insert(text(a, %{bind: true}, path), "First"), path)
    await(fn -> get_in(article_params(b), path) == "First" end)
    {peer, _} = third_editor(article, path)
    pending = insert(text(peer, %{bind: true}, path), "Late ")
    drop_quote(a, with_target(a, cid_of(a, "#article_form-el")), "2")
    await(fn -> is_nil(get_in(article_params(b), path)) end)
    assert get_in(article_params(peer), ~w(article quotes 2 _key)) == key
    Phoenix.LiveView.send_update(b.pid, BrandoAdmin.Components.Form, id: "article_form", event: "recheck_reads")
    save(b, "article", put_in(article_params(b), ~w(article title), "Renamed"))
    assert %{title: "Renamed", quotes: [_, _]} = Repo.reload!(article)
    assert %{error: true} = text(peer, pending, path)
    pid = EditSession.whereis(EditSession.ref_for(article))
    assert :sys.get_state(pid).text.fields == %{}
  end

  test "a recovery cannot reuse the key of a received removal still awaiting save", c do
    recover_removed(c, :same_form)
  end

  test "a reconnect after receiving a removal recovers offline text on a fresh document", c do
    recover_removed(c, :reconnect)
  end

  test "a reconnect after a removal keeps offline text while a third editor still displays the quote", c do
    recover_removed(c, :held)
  end

  test "a removal before first bind keeps a reconnect's offline quote separate from a focused peer", c do
    recover_removed(c, :unopened)
  end

  test "the last holder leaving frees a removal recorded before any text was bound", c do
    {article, a, b, _, key, path} = new_quote(c)
    {peer, _} = third_editor(article, path, "")
    pid = EditSession.whereis(EditSession.ref_for(article))
    drop_quote(a, with_target(a, cid_of(a, "#article_form-el")), "2")
    await(fn -> is_nil(get_in(article_params(b), path)) end)
    assert Map.has_key?(:sys.get_state(pid).text_removals, {:quotes, key})
    GenServer.stop(peer.pid)
    await(fn -> :sys.get_state(pid).text_removals == %{} end)
    assert is_nil(:sys.get_state(pid).text)
  end

  defp recover_removed(c, stage) do
    conn = fn seq ->
      if stage == :unopened,
        do: put_connect_params(c.other_conn, %{"brando_tab" => "receiver", "brando_tab_seq" => seq}),
        else: c.other_conn
    end

    {article, a, b, _, key, path} = new_quote(%{c | other_conn: conn.(1)})
    pid = EditSession.whereis(EditSession.ref_for(article))

    {old, peer} =
      if stage == :unopened do
        {peer, _} = third_editor(article, path, "")
        {nil, peer}
      else
        old = text(a, %{bind: true}, path)
        assert %{ok: true} = text(a, insert(old, "Discard"), path)
        await(fn -> get_in(article_params(b), path) == "Discard" end)
        if stage == :held, do: third_editor(article, path, "Discard")
        {old, nil}
      end

    params = article_params(b)
    drop_quote(a, with_target(a, cid_of(a, "#article_form-el")), "2")
    await(fn -> is_nil(get_in(article_params(b), path)) end)

    if stage != :same_form do
      GenServer.stop(b.pid)
      await(fn -> not Map.has_key?(:sys.get_state(pid).clients, b.pid) end)
    end

    old =
      if peer do
        assert is_nil(:sys.get_state(pid).text)
        first = text(peer, %{bind: true}, path)
        assert %{ok: true} = text(peer, insert(first, "Peer"), path)
        await(fn -> get_in(article_params(peer), path) == "Peer" end)
        first
      else
        old
      end

    b =
      if stage == :same_form do
        b
      else
        elem(live_form(conn.(2), "/admin/articles/update/#{article.id}", "article_form"), 0)
      end

    form = with_target(b, cid_of(b, "#article_form-el"))

    recovered =
      params
      |> put_in(path, "Other")
      |> Map.put("__offline_edits", "article[quotes][2][text]")
      |> Map.put("_target", ["image_editor_upload"])

    render_hook(form, "recover_form", recovered)
    assert get_in(article_params(b), path) == "Other"
    assert %{value: "Other", name: fresh} = bound = text(b, %{bind: true}, path)
    refute fresh == old.name
    refute get_in(article_params(b), ~w(article quotes 2 _key)) == key
    assert %{ok: true} = text(b, insert(bound, "Keep "), path)
    await(fn -> get_in(article_params(b), path) == "Keep Other" end)

    if peer do
      assert get_in(article_params(peer), path) == "Peer"
      assert %{name: original, value: "Peer"} = text(peer, %{bind: true}, path)
      assert original == old.name
    end

    save(b, "article", article_params(b))
    assert [_, _, %{text: "Keep Other"}] = Repo.reload!(article).quotes
    assert :sys.get_state(pid).text_removals == %{}
    refute Map.has_key?(:sys.get_state(pid).text.fields, {:entry, {:quotes, key, :text}})
  end

  test "a submitted row cannot borrow a temporary key another form still holds after promotion", c do
    {article, a, b, form, key, path} = focused_quote(c)
    %{name: original} = old = text(b, %{bind: true}, path)
    hold_notice(article, b)
    save(a, "article", article_params(a))
    assert_receive {:entry_saved, %{keys: %{quotes: %{^key => saved}}}} = notice
    assert [_, _, %{id: id}] = Repo.reload!(article).quotes

    other = submit_other_quote(a, key)
    assert %{value: "Other", name: fresh} = other_field = text(a, %{bind: true}, other)
    refute fresh == old.name
    assert %{error: true} = text(a, insert(old, "Wrong "), other)
    assert %{ok: true} = text(a, insert(other_field, "Keep "), other)
    assert %{ok: true} = text(b, insert(old, "Still "), path)
    await(fn -> get_in(article_params(a), path) == "Still First" end)
    save(a, "article", article_params(a))
    assert_receive {:entry_saved, _} = second
    assert [_, _, %{id: ^id, text: "Still First"}, %{id: other_id, text: "Keep Other"}] = Repo.reload!(article).quotes

    deliver_held_notice(b, second, key, saved)
    send(b.pid, notice)
    send(b.pid, second)
    assert %{name: ^original, value: "Still First"} = text(b, %{bind: true}, path)
    render_hook(form, "blur", %{"field" => "article[quotes][2][text]"})
    assert %{name: ^original, value: "Still First"} = text(b, %{bind: true}, path)
    assert %{name: ^fresh, value: "Keep Other"} = text(b, %{bind: true}, other)
    save(b, "article", article_params(b))
    assert [_, _, %{id: ^id, text: "Still First"}, %{id: ^other_id, text: "Keep Other"}] = Repo.reload!(article).quotes
  end

  test "a repeated local key on a focused form keeps two quotes editable across reorder and save", c do
    {article, a, b, form, key, path} = focused_quote(c)
    %{name: original} = text(b, %{bind: true}, path)
    hold_notice(article, b)
    save(a, "article", article_params(a))
    assert_receive {:entry_saved, %{keys: %{quotes: %{^key => saved}}}} = notice
    assert [_, _, %{id: id}] = Repo.reload!(article).quotes
    other = submit_other_quote(b, key)
    assert get_in(article_params(b), path) == "First"
    assert %{value: "First", name: ^original} = first = text(b, %{bind: true}, path)
    assert %{value: "Other", name: fresh} = extra = text(b, %{bind: true}, other)
    refute fresh == original
    assert %{ok: true} = text(b, insert(extra, "Keep "), other)
    assert %{ok: true} = text(b, insert(first, "Still "), path)
    await(fn -> get_in(article_params(a), path) == "Still First" end)

    params =
      b
      |> article_params()
      |> put_in(~w(article sort_quotes_ids), ~w(0 1 3 2))
      |> Map.put("_target", ~w(article sort_quotes_ids))

    render_hook(form, "validate", params)
    assert get_in(article_params(b), path) == "Keep Other"
    assert get_in(article_params(b), other) == "Still First"
    send(b.pid, notice)
    await(fn -> get_in(form_assigns(b), [:held_remote, :quotes, :keys, key]) == saved end)
    render_hook(form, "blur", %{"field" => "article[quotes][2][text]"})
    assert %{name: ^fresh, value: "Keep Other"} = text(b, %{bind: true}, path)
    assert %{name: ^original, value: "Still First"} = text(b, %{bind: true}, other)
    save(b, "article", article_params(b))

    assert [%{text: "Start"}, %{text: "Sibling"}, %{id: other_id, text: "Keep Other"}, %{id: ^id, text: "Still First"}] =
             Repo.reload!(article).quotes

    refute other_id == id
    assert %{name: ^fresh, value: "Keep Other"} = text(b, %{bind: true}, path)
    assert %{name: ^original, value: "Still First"} = text(b, %{bind: true}, other)
  end

  test "a duplicate notice after blur cannot merge a new quote into a row already taken", c do
    {article, a, b, form, key, path} = focused_quote(c)
    hold_notice(article, b)
    save(a, "article", article_params(a))
    assert_receive {:entry_saved, %{keys: %{quotes: %{^key => saved}}}} = notice
    deliver_held_notice(b, notice, key, saved)
    render_hook(form, "blur", %{"field" => "article[quotes][2][text]"})
    assert [_, _, %{id: id}] = Repo.reload!(article).quotes
    assert get_in(article_params(b), ~w(article quotes 2 id)) == id
    other = submit_other_quote(b, key)
    assert %{value: "Other", name: fresh} = text(b, %{bind: true}, other)
    send(b.pid, notice)
    render(b)
    assert get_in(article_params(b), path) == "First"
    assert %{value: "Other", name: ^fresh} = text(b, %{bind: true}, other)
    save(b, "article", article_params(b))
    assert [_, _, %{id: ^id, text: "First"}, %{text: "Other"}] = Repo.reload!(article).quotes
  end

  test "recovering an extra row cannot reuse the temporary key of a saved quote", c do
    {article, a, b, _, key, path} = focused_quote(c)
    %{name: original} = text(b, %{bind: true}, path)
    hold_notice(article, b)
    save(a, "article", article_params(a))
    assert [_, _, %{id: id}] = Repo.reload!(article).quotes
    other = submit_other_quote(a, key, "recover_form")
    assert %{value: "Other", name: fresh} = text(a, %{bind: true}, other)
    refute fresh == original
    assert %{name: ^original, value: "First"} = text(a, %{bind: true}, path)
    save(a, "article", article_params(a))
    assert [_, _, %{id: ^id, text: "First"}, %{text: "Other"}] = Repo.reload!(article).quotes
  end

  test "a reconnect recovers an unsaved quote on the same document", c do
    {article, a, b, _, key, path} = focused_quote(c)
    %{name: name} = text(b, %{bind: true}, path)
    params = article_params(b)
    GenServer.stop(b.pid)
    {reopened, _} = live_form(c.other_conn, "/admin/articles/update/#{article.id}", "article_form")
    form = with_target(reopened, cid_of(reopened, "#article_form-el"))
    render_hook(form, "recover_form", Map.put(params, "_target", ["image_editor_upload"]))
    await(fn -> get_in(article_params(reopened), ~w(article quotes 2 _key)) == key end)
    assert %{value: "First", name: ^name} = bound = text(reopened, %{bind: true}, path)
    assert %{ok: true} = text(reopened, insert(bound, "After "), path)
    await(fn -> get_in(article_params(a), path) == "After First" end)
    save(a, "article", article_params(a))
    assert [_, _, %{text: "After First"}] = Repo.reload!(article).quotes
  end

  test "the last editor recovers an unsaved quote during session grace", c do
    recover_during_grace(c, :alone)
  end

  test "a waiting tab's receipt does not discard the editing tab's focused quote during grace", c do
    recover_during_grace(c, :waiting)
  end

  test "a waiting tab without browser storage leaves the editing tab's recovery alone", c do
    recover_during_grace(c, :no_storage)
  end

  defp recover_during_grace(c, stage) do
    conn = fn tab, seq ->
      if stage == :waiting,
        do: put_connect_params(c.other_conn, %{"brando_tab" => tab, "brando_tab_seq" => seq}),
        else: c.other_conn
    end

    {article, a, b, _, key, path} = focused_quote(%{c | other_conn: conn.("editing", 1)})
    %{name: name} = text(b, %{bind: true}, path)
    params = article_params(b)
    pid = EditSession.whereis(EditSession.ref_for(article))

    if stage != :alone do
      waiting_conn = conn.("waiting", 1)
      {waiting, _} = live_form(waiting_conn, "/admin/articles/update/#{article.id}", "article_form")
      assert form_assigns(waiting).tab_access.mode == :waiting
      await(fn -> get_in(article_params(waiting), path) == "First" end)
      clients = :sys.get_state(pid).clients
      assert clients[waiting.pid].read_only

      if stage == :waiting do
        assert clients[waiting.pid].text_editor == {form_assigns(waiting).current_user.id, "waiting"}
        assert clients[b.pid].text_editor == {form_assigns(b).current_user.id, "editing"}
      end

      drop_quote(a, with_target(a, cid_of(a, "#article_form-el")), "2")
      await(fn -> is_nil(get_in(article_params(waiting), path)) end)
      assert get_in(article_params(b), path) == "First"
      assert %{name: ^name} = text(b, %{bind: true}, path)
      GenServer.stop(waiting.pid)
    end

    # Test sessions normally stop as soon as the last editor leaves.
    :sys.replace_state(pid, &%{&1 | grace_ms: 10_000})
    GenServer.stop(a.pid)
    GenServer.stop(b.pid)
    await(fn -> :sys.get_state(pid).clients == %{} end)
    {reopened, _} = live_form(conn.("editing", 2), "/admin/articles/update/#{article.id}", "article_form")
    :sys.replace_state(pid, &%{&1 | grace_ms: 0})
    form = with_target(reopened, cid_of(reopened, "#article_form-el"))
    render_hook(form, "recover_form", Map.put(params, "_target", ["image_editor_upload"]))
    assert get_in(article_params(reopened), ~w(article quotes 2 _key)) == key
    assert %{value: "First", name: ^name} = bound = text(reopened, %{bind: true}, path)
    assert %{ok: true} = text(reopened, insert(bound, "After "), path)
    save(reopened, "article", article_params(reopened))
    assert [_, _, %{text: "After First"}] = Repo.reload!(article).quotes
  end

  defp submit_other_quote(view, key, event \\ "validate") do
    other = ~w(article quotes 3 text)

    params =
      view
      |> article_params()
      |> put_in(~w(article quotes 3), %{"_key" => key, "text" => "Other"})
      |> put_in(~w(article sort_quotes_ids), ~w(0 1 2 3))

    params =
      if event == "recover_form",
        do:
          params |> Map.put("__offline_edits", "article[quotes][3][text]") |> Map.put("_target", ["image_editor_upload"]),
        else: Map.put(params, "_target", other)

    render_hook(with_target(view, cid_of(view, "#article_form-el")), event, params)
    assert get_in(article_params(view), other) == "Other"
    other
  end

  test "a third focused editor gets the promoted delta before either save notice and continues on that document", c do
    {article, a, b, _, key, path} = focused_quote(c)
    {peer, form} = third_editor(article, path)
    %{name: name, snapshot: snapshot} = text(peer, %{bind: true}, path)
    queued = insert(text(b, %{bind: true}, path), "Queued ")
    hold_notice(article, [b, peer])
    save(a, "article", article_params(a))
    assert_receive {:entry_saved, %{keys: %{quotes: %{^key => saved_key}}}} = notice
    pid = EditSession.whereis(EditSession.ref_for(article))
    assert get_in(article_params(peer), ~w(article quotes 2 _key)) == key

    wrong = {:change, {:entry, {:quotes, saved_key, :credit}}, Map.put(queued, :value, "Wrong"), b.pid}
    send(peer.pid, {:edit_text, pid, wrong})
    render(peer)
    refute_push_event(peer, "b:text", %{name: ^name})
    assert %{ok: true} = text(b, queued, path)
    assert_push_event(peer, "b:text", %{name: ^name, update: delta}, 2_000)
    assert get_in(article_params(peer), path) == "Queued First"

    # Apply only the pushed delta to the document the peer already has.
    doc = Yex.Doc.new()
    :ok = Yex.apply_update(doc, Base.decode64!(snapshot))
    :ok = Yex.apply_update(doc, Base.decode64!(delta))
    assert Text.to_string(Yex.Doc.get_text(doc, name)) == "Queued First"

    for view <- [peer, b], do: deliver_held_notice(view, notice, key, saved_key)
    next = insert(%{name: name, snapshot: Base.encode64(Yex.encode_state_as_update!(doc))}, "More ")
    assert %{ok: true} = text(peer, next, path)
    assert_push_event(b, "b:text", %{name: ^name})
    send(peer.pid, notice)
    await(fn -> Enum.all?([a, b, peer], &(get_in(article_params(&1), path) == "More Queued First")) end)
    render_hook(form, "blur", %{"field" => "article[quotes][2][text]"})
    assert get_in(article_params(peer), path) == "More Queued First"
    save(peer, "article", article_params(peer))
    assert [_, _, %{id: id, text: "More Queued First"}] = Repo.reload!(article).quotes
    assert saved_key == "id-#{id}"
    assert map_size(:sys.get_state(pid).text.fields) == 1
  end

  test "a focused peer's queued update reaches the saved quote before its save notice", c do
    {article, a, b, form, key, path} = focused_quote(c)
    queued = insert(text(b, %{bind: true}, path), "Queued ")
    hold_notice(article, b)
    save(a, "article", article_params(a))
    assert_receive {:entry_saved, %{keys: %{quotes: %{^key => saved_key}}}} = notice
    assert [_, _, %{id: id, text: "First"}] = Repo.reload!(article).quotes
    assert saved_key == "id-#{id}"
    assert get_in(article_params(b), ~w(article quotes 2 _key)) == key
    assert %{error: true} = text(b, queued, ~w(article quotes 1 text))
    assert %{ok: true} = text(b, queued, path)
    assert text(b, %{bind: true}, path).name == queued.name
    pid = EditSession.whereis(EditSession.ref_for(article))
    assert EditSession.text(pid, :values) == %{{:quotes, saved_key, :text} => "Queued First"}
    assert map_size(:sys.get_state(pid).text.fields) == 1
    send(b.pid, notice)

    await(fn ->
      get_in(article_params(a), path) == "Queued First" and get_in(article_params(b), path) == "Queued First"
    end)

    assert text(b, %{bind: true}, path).name == queued.name
    render_hook(form, "blur", %{"field" => "article[quotes][2][text]"})
    assert get_in(article_params(b), ~w(article quotes 2 id)) == id
    assert text(b, %{bind: true}, path).value == "Queued First"
    save(b, "article", article_params(b))
    assert [%{text: "Start"}, %{text: "Sibling"}, %{id: ^id, text: "Queued First"}] = Repo.reload!(article).quotes
  end

  test "a late rebind cannot recreate a promoted quote that was since deleted", c do
    deleted_quote(c, :before)
  end

  test "a held first-save notice cannot let a focused peer recreate a deleted quote", c do
    deleted_quote(c, :held)
  end

  test "blur before a deletion notice cannot reintroduce the first saved ID", c do
    deleted_quote(c, :blur)
  end

  test "a focused peer can rebind a restored promoted quote while the notice is in transit", c do
    {article, a, b, form, key, path} = focused_quote(c)
    %{name: name} = old = text(b, %{bind: true}, path)
    hold_notice(article, b)
    save(a, "article", article_params(a))
    assert_receive {:entry_saved, %{keys: %{quotes: %{^key => saved_key}}}} = notice
    target = with_target(a, cid_of(a, "#article_form-el"))
    copy = capture_article(target, a, article, c.me, put_in(article_params(a), path, "Restored"))
    render_click(target, "draft_restore", %{"id" => copy.id})
    assert_push_event(b, "b:text:reset", %{names: [^name]}, 5_000)
    assert %{error: true} = text(b, insert(old, "Late "), path)
    assert %{value: "Restored", name: fresh_name} = fresh = text(b, %{bind: true}, path)
    refute fresh_name == name
    deliver_held_notice(b, notice, key, saved_key)
    assert %{ok: true} = text(b, insert(fresh, "Keep "), path)
    await(fn -> get_in(article_params(a), path) == "Keep Restored" end)
    render_hook(form, "blur", %{"field" => "article[quotes][2][text]"})
    assert text(b, %{bind: true}, path).name == fresh_name
    save(b, "article", article_params(b))
    assert [_, _, %{id: id, text: "Keep Restored"}] = Repo.reload!(article).quotes
    assert saved_key == "id-#{id}"
  end

  defp deleted_quote(c, stage) do
    {article, a, b, form, key, path} = focused_quote(c)
    queued = insert(text(b, %{bind: true}, path), "Late ")
    hold_notice(article, b)
    save(a, "article", article_params(a))
    assert_receive {:entry_saved, %{keys: %{quotes: %{^key => saved_key}}}} = notice
    if stage in [:held, :blur], do: deliver_held_notice(b, notice, key, saved_key)

    drop_quote(a, with_target(a, cid_of(a, "#article_form-el")), "2")
    save(a, "article", article_params(a))
    assert_receive {:entry_saved, _} = deletion
    if stage == :blur, do: render_hook(form, "blur", %{"field" => "article[quotes][2][text]"})
    assert [_, _] = Repo.reload!(article).quotes
    assert %{error: true} = text(b, queued, path)
    assert %{error: true} = text(b, %{bind: true}, path)
    assert %{error: true} = text(b, queued, path)
    pid = EditSession.whereis(EditSession.ref_for(article))
    assert :sys.get_state(pid).text.fields == %{}
    send(b.pid, deletion)
    render_hook(form, "blur", %{"field" => "article[quotes][2][text]"})
    await(fn -> is_nil(get_in(article_params(b), path)) end)
    assert [_, _] = Repo.reload!(article).quotes
  end

  test "a locked leaf cannot bind or write with a new quote's name", c do
    {:ok, article} = Brando.SyncTest.create_article(%{title: "Rows", slug: "rows", status: "draft", language: "en"}, c.me)
    {view, _} = live_form(c.conn, "/admin/articles/update/#{article.id}/locked_rows", "article_form")
    view |> element("#article_quotes-table .add-entry-button") |> render_click()
    field = text(view, %{bind: true}, ~w(article quotes 0 text))
    assert %{error: true} = text(view, %{bind: true, name: field.name}, ~w(article quotes 0 credit))
    assert %{error: true} = text(view, insert(field, "Forbidden"), ~w(article quotes 0 credit))
  end

  test "a reused key cannot revive the binding of a row removed before the save notice", c do
    reuse_key(c, :before)
  end

  test "a reused key cannot revive the binding of a row removed while holding a save", c do
    reuse_key(c, :held)
  end

  defp reuse_key(c, stage) do
    {article, a, b, form, key, path} = focused_quote(c)
    queued = insert(text(b, %{bind: true}, path), "Stale ")
    hold_notice(article, b)
    save(a, "article", article_params(a))
    assert_receive {:entry_saved, %{keys: %{quotes: %{^key => saved_key}}}} = notice

    if stage == :held do
      send(b.pid, notice)
      render(b)
      assert text(b, %{bind: true}, path).name == queued.name
    end

    original = article_params(b)
    drop_quote(b, form, "2")
    assert %{error: true} = text(b, queued, path)
    render_hook(form, "validate", Map.put(article_params(b), "_target", ~w(article title)))

    # Reuse the submitted key at the same index, even passing the old root name.
    params =
      article_params(b)
      |> put_in(~w(article quotes), original["article"]["quotes"])
      |> put_in(~w(article sort_quotes_ids), ~w(0 1 2))
      |> put_in(path, "Other")

    render_hook(form, "validate", Map.put(params, "_target", path))
    assert "new-" <> _ = fresh_key = get_in(article_params(b), ~w(article quotes 2 _key))
    refute fresh_key == key
    assert %{error: true} = text(b, queued, path)
    fresh = text(b, %{bind: true, name: queued.name}, path)
    assert fresh.name != queued.name
    assert fresh.value == "Other"
    pid = EditSession.whereis(EditSession.ref_for(article))
    assert EditSession.text(pid, :values)[{:quotes, saved_key, :text}] == "First"
    assert %{ok: true} = text(b, insert(fresh, "Keep "), path)
    await(fn -> get_in(article_params(b), path) == "Keep Other" end)
    if stage == :before, do: send(b.pid, notice)
    render_hook(form, "blur", %{"field" => "article[quotes][2][text]"})
    assert get_in(article_params(b), path) == "Keep Other"
    save(b, "article", article_params(b))
    assert [_, _, %{id: id, text: "Keep Other"}] = Repo.reload!(article).quotes
    refute saved_key == "id-#{id}"
  end

  defp drop_quote(view, form, index) do
    params =
      view
      |> article_params()
      |> put_in(~w(article drop_quotes_ids), [index, ""])
      |> Map.put("_target", ~w(article drop_quotes_ids))

    render_hook(form, "validate", params)
  end

  defp capture_article(form, view, article, user, params) do
    render_hook(form, "draft_capture", %{
      "main" => Plug.Conn.Query.encode(params),
      "blocks" => %{},
      "generation" => 1,
      "request_id" => 1
    })

    assert_push_event(view, "b:draft-saved", %{}, 5_000)
    [copy] = Drafts.list(Drafts.identity(article.__struct__, article.id, user.id))
    copy
  end

  test "a draft brings back removed quotes with their captured text, including a cleared value", c do
    {article, _, a, b} = article_forms(c, [%{text: "Clear me"}])
    form = with_target(a, cid_of(a, "#article_form-el"))
    first = ~w(article quotes 0 text)
    sibling = ~w(article quotes 1 text)
    last = ~w(article quotes 2 text)
    keep = text(b, %{bind: true}, sibling)
    params = a |> article_params() |> put_in(first, "Restored") |> put_in(last, "")
    copy = capture_article(form, a, article, c.me, params)

    for path <- [first, last] do
      assert %{ok: true} = text(b, insert(text(b, %{bind: true}, path), "Stale "), path)
      await(fn -> String.starts_with?(get_in(article_params(a), path), "Stale ") end)
    end

    for index <- ["2", "0"], do: drop_quote(a, form, index)
    assert get_in(article_params(a), first) == "Sibling"
    refute get_in(article_params(a), sibling)
    render_click(form, "draft_restore", %{"id" => copy.id})
    await(fn -> get_in(article_params(a), first) == "Restored" end)
    assert Enum.map([first, last], &text(a, %{bind: true}, &1).value) == ["Restored", ""]
    assert text(a, %{bind: true}, sibling).name == keep.name
    save(a, "article", article_params(a))
    assert [%{text: "Restored"}, %{text: "Sibling"}, %{text: nil}] = Repo.reload!(article).quotes
  end

  test "restoring a draft replaces bound quote and item text without resetting a sibling", c do
    {article, item, a, b} = article_forms(c, [%{text: "Clear me"}])
    cleared = ~w(article quotes 2 text)
    quote_path = ~w(article quotes 0 text)
    sibling = ~w(article quotes 1 text)
    item_path = ~w(article items 0 label)
    sibling_field = text(b, %{bind: true}, sibling)
    assert %{ok: true} = text(b, insert(sibling_field, "Keep "), sibling)
    await(fn -> get_in(article_params(a), sibling) == "Keep Sibling" end)

    params =
      a
      |> article_params()
      |> put_in(quote_path, "Restored quote")
      |> put_in(item_path, "Restored item")
      |> put_in(cleared, "")

    form = with_target(a, cid_of(a, "#article_form-el"))

    copy = capture_article(form, a, article, c.me, params)

    for path <- [quote_path, item_path, cleared] do
      assert %{ok: true} = text(b, insert(text(b, %{bind: true}, path), "Earlier "), path)
      await(fn -> String.starts_with?(get_in(article_params(a), path), "Earlier ") end)
    end

    render_click(form, "draft_restore", %{"id" => copy.id})
    await(fn -> get_in(article_params(a), quote_path) == "Restored quote" end)
    assert get_in(article_params(a), item_path) == "Restored item"
    rebound = for path <- [quote_path, item_path, cleared], do: text(b, %{bind: true}, path).value
    assert rebound == ["Restored quote", "Restored item", ""]
    assert text(b, %{bind: true}, sibling).name == sibling_field.name
    save(a, "article", article_params(a))
    assert [%{text: "Restored quote"}, %{text: "Keep Sibling"}, %{text: nil}] = Repo.reload!(article).quotes
    assert Repo.reload!(item).label == "Restored item"
  end

  defp accept_during_write(view, pid, request, %schema{}) do
    id = make_ref()
    config = {self(), view.pid, pid, request, schema.__schema__(:source)}
    :ok = :telemetry.attach(id, [:brando_integration, :repo, :query], &__MODULE__.during_write/4, config)
    on_exit(fn -> :telemetry.detach(id) end)
  end

  def during_write(_, _, %{source: source, query: "UPDATE " <> _}, {test, view, pid, request, source})
      when view == self() do
    send(test, {:late, EditSession.text(pid, request)})
  end

  def during_write(_, _, _, _), do: :ok

  test "record and group changes govern an existing membership", %{me: owner} do
    put_test_env(:authorization_mode, :groups)
    put_test_env(:tenancy_mode, :none)
    user = Brando.Test.Users.insert_user(permissions: ~w(brando.admin.access authorization.policy_pages.read))
    group = Brando.Test.Users.grant_permissions(user, ["authorization.policy_pages.update"])
    saved = Factory.insert(:page, creator: user, uri: "policy-#{user.id}", title: "Initial")
    entry = Repo.get!(Brando.AuthorizationTestResources.Page, saved.id)

    socket = %Phoenix.LiveView.Socket{
      transport_pid: self(),
      assigns: %{
        __changed__: %{},
        layout: :entry,
        blocks_detached?: false,
        current_user: user,
        id: "policy",
        singular: "page",
        entry: entry,
        form_blueprint: Page.__form__(),
        form: Phoenix.Component.to_form(Ecto.Changeset.change(entry))
      }
    }

    alias BrandoAdmin.Components.Form.SharedText
    {socket, []} = SharedText.join(socket)
    pid = EditSession.whereis(EditSession.ref_for(entry))
    bind = %{"path" => ~w(page title), "bind" => true}
    field = SharedText.event(socket, bind)
    change = insert(field, "Private ")
    payload = %{"path" => bind["path"], "name" => field.name, "update" => change.update}
    assert %{ok: true} = SharedText.event(socket, payload)
    assert_receive {:edit_text, ^pid, message}
    assert {_, [%{value: "Private Initial"}]} = SharedText.receive_message(socket, pid, message)
    transferred = saved |> Ecto.Changeset.change(creator_id: owner.id) |> Repo.update!()
    assert Brando.Authorization.can?(user, :update, entry.__struct__)
    assert %{error: true} = SharedText.event(socket, payload)
    assert %{error: true} = SharedText.event(socket, bind)
    refute SharedText.may_save?(socket)
    assert {^socket, []} = SharedText.receive_message(socket, pid, message)
    assert SharedText.overlay(%{}, socket) == {%{}, [], %{}}
    transferred |> Ecto.Changeset.change(creator_id: user.id) |> Repo.update!()
    assert %{value: "Private Initial"} = SharedText.event(socket, bind)
    Repo.delete!(Repo.get_by!(Brando.Authorization.Membership, group_id: group.id, user_id: user.id))
    assert %{error: true} = SharedText.event(socket, payload)
  end

  test "a shared rich block survives a session restart and is saved", %{conn: conn, other_conn: other} do
    alias Brando.EditSessionEditors
    page = Brando.ProposalFixtures.context().identity
    uid = hd(EditSessionEditors.rows(page)).block.uid
    {a, _} = live_form(conn, "/admin/pages/update/#{page.id}")
    {b, _} = live_form(other, "/admin/pages/update/#{page.id}")

    send_text = fn view, params ->
      view
      |> with_target(cid_of(view, "#entry_block_form-#{uid}"))
      |> render_hook("shared_text", Map.put(params, :path, EditSessionEditors.text_path()))

      assert_reply(view, reply)
      reply
    end

    for view <- [a, b], do: await_selector(view, "#entry_block_form-#{uid}")
    first = send_text.(a, %{bind: true})
    doc = Yex.Doc.new()
    :ok = Yex.apply_update(doc, Base.decode64!(first.snapshot))
    para = Yex.XmlFragment.get(Yex.Doc.get_xml_fragment(doc, first.name), 0)
    Yex.XmlText.insert(Yex.XmlElement.get(para, 0), 0, "Shared ")
    edit = %{name: first.name, update: Base.encode64(Yex.encode_state_as_update!(doc))}
    assert %{ok: true} = send_text.(a, edit)
    expected = String.replace_prefix(first.value, "<p>", "<p>Shared ")
    await(fn -> EditSessionEditors.shown_text(b, uid) == expected end)
    kill_session(page)
    assert await_joined(a, page) == await_joined(b, page)
    second = send_text.(b, %{bind: true})
    refute second.name == first.name
    assert second.value == expected
    assert %{error: true} = send_text.(a, edit)
    save(b, "page", form_params(render(b), "#page_form_form"))
    assert hd(hd(EditSessionEditors.rows(page)).block.refs).data.data.text == expected
  end

  test "restoring a recovery copy replaces a peer's already bound rich field", c do
    note = Repo.insert!(%Brando.RichTextDefaultFormTest.Note{title: "Note", subtitle: "<p>Before</p>"})
    url = "/admin/rich-notes/update/#{note.id}"
    {a, _} = live_form(c.conn, url, "note_form")
    {b, _} = live_form(c.other_conn, url, "note_form")
    path = ~w(note subtitle)
    old = text(b, %{bind: true}, path)
    restored = "<p>Recovered <strong>text</strong></p>"
    params = a |> render() |> form_params("#note_form_form") |> put_in(path, restored)
    form = with_target(a, cid_of(a, "#note_form-el"))

    render_hook(form, "draft_capture", %{
      "main" => Plug.Conn.Query.encode(params),
      "blocks" => %{},
      "generation" => 1,
      "request_id" => 1
    })

    assert_push_event(a, "b:draft-saved", %{}, 5_000)
    [copy] = Drafts.list(Drafts.identity(note.__struct__, note.id, c.me.id))
    assert copy.payload["main"]["subtitle"] == restored
    render_click(form, "draft_restore", %{"id" => copy.id})
    assert_push_event(b, "b:text:reset", %{}, 5_000)
    fresh = text(b, %{bind: true}, path)
    refute fresh.name == old.name
    assert fresh.value == restored
    save(b, "note", form_params(render(b), "#note_form_form"), false)
    assert Repo.reload!(note).subtitle == restored
  end

  @shorten "button[phx-value-field=subtitle][phx-value-action=shorten]"
  @panel "[data-testid=field-ai-suggestion]"

  defp subtitle_actions(c) do
    Brando.AIStub.configure()
    Brando.AIStub.reply("Shorter")
    attrs = %{title: "Article", slug: "article", subtitle: "<p>Before</p>", language: "en", status: "draft"}
    {:ok, article} = Brando.SyncTest.create_article(attrs, c.me)
    url = "/admin/articles/update/#{article.id}"
    {plain, _} = live_form(c.conn, url, "article_form")
    {rich, _} = live_form(c.other_conn, url <> "/notes", "article_form")
    {article, plain, rich}
  end

  defp retain_subtitle(article, rich) do
    path = ~w(article subtitle)
    assert %{kind: :rich} = text(rich, %{bind: true}, path)
    restored = ~s(<p data-version="legacy">Restored</p>)
    article |> Ecto.Changeset.change(subtitle: restored) |> Repo.update!() |> EditSession.sync_saved()
    assert %{unsupported: _, value: ^restored} = text(rich, %{bind: true}, path)
    restored
  end

  test "a title save keeps a suggestion accepted before the first rich binding locks the subtitle", c do
    {article, plain, rich} = subtitle_actions(c)
    plain |> element(@shorten) |> render_click()
    await_selector(plain, "#{@panel} .ai-proposal[data-status=ready]")
    plain |> element("#{@panel} button", "Accept") |> render_click()

    for view <- [plain, rich] do
      await(fn -> Ecto.Changeset.get_field(source(view), :subtitle) == "Shorter" end)
    end

    assert %{unsupported: _, value: "Shorter"} = text(rich, %{bind: true}, ~w(article subtitle))
    await_selector(plain, "textarea[name='article[subtitle]'][readonly]")
    params = put_in(article_params(plain), ~w(article title), "Renamed")
    plain |> element("#article_form_form") |> render_change(Map.put(params, "_target", ~w(article title)))
    assert Ecto.Changeset.get_field(source(plain), :subtitle) == "Shorter"
    save(plain, "article", put_in(params, ~w(article subtitle), article.subtitle))
    assert %{title: "Renamed", subtitle: "Shorter"} = Repo.reload!(article)

    for view <- [plain, rich] do
      await(fn -> source(view).data.title == "Renamed" end)
      assert source(view).data.subtitle == "Shorter"
      assert get_in(article_params(view), ~w(article subtitle)) == "Shorter"
    end
  end

  test "a fresh session refuses a pending suggestion when the initial rich subtitle cannot bind", c do
    {article, plain, rich} = subtitle_actions(c)
    restored = retain_subtitle(article, rich)
    previous = await_joined(rich, article)
    monitor = Process.monitor(previous)
    GenServer.stop(plain.pid)
    GenServer.stop(rich.pid)
    assert_receive {:DOWN, ^monitor, :process, ^previous, :normal}
    {fresh, _} = live_form(c.other_conn, "/admin/articles/update/#{article.id}/notes", "article_form")
    assert await_joined(fresh, article) != previous
    fresh |> element(@shorten) |> render_click()
    await_selector(fresh, "#{@panel} .ai-proposal[data-status=ready]")
    assert %{unsupported: _} = text(fresh, %{bind: true}, ~w(article subtitle))

    # Accept can be in transit when the binding reply closes the panel.
    Phoenix.LiveView.send_update(fresh.pid, BrandoAdmin.Components.Form,
      id: "article_form",
      event: "accept_field_action",
      field_name: "article[subtitle]",
      field: :subtitle,
      original: restored,
      text: "Shorter"
    )

    settle(fresh)
    assert Ecto.Changeset.get_field(source(fresh), :subtitle) == restored
    refute has_element?(fresh, @shorten)
    refute has_element?(fresh, @panel)
  end

  test "a retained subtitle hides Shorten and any open suggestion on the plain input", c do
    {article, plain, rich} = subtitle_actions(c)
    plain |> element(@shorten) |> render_click()
    await_selector(plain, "#{@panel} .ai-proposal[data-status=ready]")
    assert has_element?(plain, "#{@panel} button", "Accept")
    restored = retain_subtitle(article, rich)
    await_selector(plain, "textarea[name='article[subtitle]'][readonly]")
    await(fn -> Ecto.Changeset.get_field(source(plain), :subtitle) == restored end)
    refute has_element?(plain, @shorten)
    refute has_element?(plain, @panel)
    await(fn -> not has_element?(rich, @shorten) end)

    article |> Ecto.Changeset.change(subtitle: "<p>New</p>") |> Repo.update!() |> EditSession.sync_saved()
    await_selector(rich, @shorten)
    assert %{kind: :rich, value: "<p>New</p>"} = text(rich, %{bind: true}, ~w(article subtitle))
    await(fn -> Ecto.Changeset.get_field(source(plain), :subtitle) == "<p>New</p>" end)
    refute has_element?(plain, @shorten)
  end

  test "a retained subtitle refuses Shorten before the plain form sees the restore", c do
    {article, plain, rich} = subtitle_actions(c)
    test = self()

    Brando.AIStub.reply(fn _ ->
      send(test, :ran)
      "Shorter"
    end)

    restore_before_notice(article, rich, plain)
    plain |> element(@shorten) |> render_click()
    refute_receive :ran, 500
    refute has_element?(plain, "#{@panel} .ai-proposal")
  end

  test "a retained subtitle refuses Accept before the plain form sees the restore", c do
    accept_before_notice(c, "Accept")
  end

  test "a retained subtitle refuses Replace before the plain form sees the restore", c do
    accept_before_notice(c, "Replace")
  end

  defp accept_before_notice(c, action) do
    {article, plain, rich} = subtitle_actions(c)
    plain |> element(@shorten) |> render_click()
    await_selector(plain, "#{@panel} .ai-proposal[data-status=ready]")

    if action == "Replace" do
      # Change the underlying record, so the suggestion conflicts and no
      # pending edit masks the subsequent outside replacement.
      article |> Ecto.Changeset.change(subtitle: "<p>Changed</p>") |> Repo.update!() |> EditSession.sync_saved()
      await(fn -> Ecto.Changeset.get_field(source(plain), :subtitle) == "<p>Changed</p>" end)
      plain |> element("#{@panel} button", "Accept") |> render_click()
      await_selector(plain, "#{@panel} [data-testid=field-ai-conflict]")
    end

    path = ~w(article subtitle)
    before = Ecto.Changeset.get_field(source(plain), :subtitle)
    restored = restore_before_notice(article, rich, plain)
    plain |> element("#{@panel} button", action) |> render_click()
    settle(plain)
    assert Ecto.Changeset.get_field(source(plain), :subtitle) == before
    assert %{unsupported: _, value: ^restored} = text(rich, %{bind: true}, path)
  end

  defp restore_before_notice(article, rich, plain) do
    pid = EditSession.whereis(EditSession.ref_for(article))

    # The suggestion click can already be in transit while the session
    # has switched to the retained field. Hold its notices until then.
    :sys.suspend(plain.pid)

    try do
      restored = retain_subtitle(article, rich)

      :sys.replace_state(plain.pid, fn state ->
        hold_until_reset(pid)
        state
      end)

      restored
    after
      :sys.resume(plain.pid)
    end
  end

  defp hold_until_reset(pid) do
    receive do
      {:edit_text, ^pid, {:reset, _}} -> :ok
      {:edit_text, ^pid, _} -> hold_until_reset(pid)
    after
      5_000 -> flunk("missing reset")
    end
  end

  test "accepting a field suggestion resets the binding before a stale submit", c do
    attrs = %{title: "Article", slug: "suggestion", subtitle: "Before", language: "en", status: "draft"}
    {:ok, article} = Brando.SyncTest.create_article(attrs, c.me)
    url = "/admin/articles/update/#{article.id}/no-blocks"
    {a, _} = live_form(c.conn, url, "article_form")
    {b, _} = live_form(c.other_conn, url, "article_form")
    path = ~w(article subtitle)
    old = text(b, %{bind: true}, path)
    stale = form_params(render(b), "#article_form_form")

    Phoenix.LiveView.send_update(a.pid, BrandoAdmin.Components.Form,
      id: "article_form",
      event: "accept_field_action",
      field_name: "article[subtitle]",
      field: :subtitle,
      text: "Accepted",
      replace: true
    )

    assert_push_event(b, "b:text:reset", %{}, 5_000)
    fresh = text(b, %{bind: true}, path)
    refute fresh.name == old.name
    assert fresh.value == "Accepted"
    save(b, "article", stale)
    assert Repo.reload!(article).subtitle == "Accepted"
  end

  test "saving through a form that locks a field leaves the authorized writer's edit pending", c do
    {article, a, b, path} = locked_subtitle(c)
    params = b |> render() |> form_params("#article_form_form") |> put_in(~w(article title), "Renamed")
    save(b, "article", params)
    assert %{title: "Renamed", subtitle: "Before"} = Repo.reload!(article)
    assert text(a, %{bind: true}, path).value == "Pending"
    save(a, "article", form_params(render(a), "#article_form_form"))
    assert Repo.reload!(article).subtitle == "Pending"
  end

  defp locked_subtitle(c, form \\ "no-blocks") do
    {article, a, b, path} = subtitle_forms(c, form)
    assert %{ok: true} = text(a, replace(text(a, %{bind: true}, path), "Pending"), path)
    {article, a, b, path}
  end

  defp subtitle_forms(c, form) do
    attrs = %{title: "Article", slug: "read-only", subtitle: "Before", language: "en", status: "draft"}
    {:ok, article} = Brando.SyncTest.create_article(attrs, c.me)
    url = "/admin/articles/update/#{article.id}/no-blocks"
    admin = Factory.insert(:random_user, role: :admin, config: %Brando.Users.UserConfig{})
    {a, _} = live_form(c.conn, url, "article_form")

    {b, _} =
      live_form(
        log_in_user(Phoenix.ConnTest.build_conn(), admin),
        "/admin/articles/update/#{article.id}/#{form}",
        "article_form"
      )

    path = ~w(article subtitle)
    assert %{error: true} = text(b, %{bind: true}, path)
    {article, a, b, path}
  end

  test "a stale form cannot reset a locked subtitle first bound after the peer saved", c do
    {article, a, b, path} = subtitle_forms(c, "locked")
    hold_notice(article, b)
    save(a, "article", put_in(article_params(a), path, "Saved"))
    assert_receive {:entry_saved, _}, 5_000
    assert %{name: name, value: "Saved"} = text(a, %{bind: true}, path)
    assert source(b).data.subtitle == "Before"
    save(b, "article", put_in(article_params(b), ~w(article status), "published"))
    assert %{status: :published, subtitle: "Saved"} = Repo.reload!(article)
    assert %{name: ^name, value: "Saved"} = text(a, %{bind: true}, path)
    save(a, "article", article_params(a))
    assert %{status: :published, subtitle: "Saved"} = Repo.reload!(article)
  end

  test "a stale form saving only status cannot rebaseline a locked subtitle", c do
    {article, a, b, path} = locked_subtitle(c, "locked")
    pid = EditSession.whereis(EditSession.ref_for(article))
    hold_notice(article, b)
    save(a, "article", article_params(a))
    assert_receive {:entry_saved, _} = notice, 5_000
    assert Repo.reload!(article).subtitle == "Pending"
    assert source(b).data.subtitle == "Before"
    assert %{name: old, value: "Pending"} = text(a, %{bind: true}, path)
    refute Map.has_key?(Brando.EditSession.Text.dirty(:sys.get_state(pid).text), :subtitle)

    save(b, "article", put_in(article_params(b), ~w(article status), "published"))
    assert %{status: :published, subtitle: "Pending"} = saved = Repo.reload!(article)
    assert %{error: true} = text(b, %{bind: true}, path)
    assert %{name: ^old, value: "Pending"} = text(a, %{bind: true}, path)
    refute Map.has_key?(Brando.EditSession.Text.dirty(:sys.get_state(pid).text), :subtitle)

    saved |> Ecto.Changeset.change(subtitle: "Outside") |> Brando.Content.Transfer.update_entry!()
    send(b.pid, notice)
    assert %{name: name, value: "Outside"} = text(a, %{bind: true}, path)
    refute name == old
    assert get_in(article_params(a), path) == "Outside"
    save(a, "article", article_params(a))
    assert %{status: :published, subtitle: "Outside"} = Repo.reload!(article)
    assert %{name: ^name, value: "Outside"} = text(a, %{bind: true}, path)
    assert %{error: true} = text(b, %{bind: true}, path)
  end

  test "checking a title writer's role cannot guard a locked subtitle", c do
    replace_locked_subtitle(c, :checking)
  end

  test "a title writer in its callback does not guard a locked subtitle", c do
    replace_locked_subtitle(c, :callback)
  end

  defp replace_locked_subtitle(c, stage) do
    {article, a, b, path} = locked_subtitle(c)
    pid = EditSession.whereis(EditSession.ref_for(article))
    title = ~w(article title)
    assert %{ok: true} = text(b, replace(text(b, %{bind: true}, title), "Renamed"), title)
    await(fn -> get_in(article_params(a), title) == "Renamed" end)
    ref = make_ref()

    task =
      if stage == :checking do
        config = {self(), b.pid, ref, pid}
        :ok = :telemetry.attach(ref, [:brando_integration, :repo, :query], &__MODULE__.pause_role/4, config)
        on_exit(fn -> :telemetry.detach(ref) end)
        task = submit_async(b, "article")
        assert_receive {:collected, ^ref}, 5_000
        task
      else
        task = pause_after_save(b)
        assert_receive {:written, %{title: "Renamed"}}, 5_000
        task
      end

    try do
      assert %{ok: true} = text(a, replace(text(a, %{bind: true}, path), "Before"), path)
      article |> Repo.reload!() |> Ecto.Changeset.change(subtitle: "Outside") |> Brando.Content.Transfer.update_entry!()
      assert %{value: "Outside"} = text(a, %{bind: true}, path)
    after
      send(b.pid, if(stage == :checking, do: {:write, ref}, else: :announce))
      Task.await(task)
    end

    assert %{title: "Renamed", subtitle: "Outside"} = Repo.reload!(article)
    assert %{value: "Outside"} = text(a, %{bind: true}, path)
    assert %{error: true} = text(b, %{bind: true}, path)
    save(a, "article", article_params(a))
    assert Repo.reload!(article).subtitle == "Outside"
  end

  def pause_role(_, _, %{source: "users"}, {test, writer, ref, pid}) when writer == self() do
    if :sys.get_state(pid).clients[writer][:text_written], do: pause_writer(test, ref)
  end

  def pause_role(_, _, _, _), do: :ok

  @tag :capture_log
  test "a collection that times out cannot install a guard after a rejected submit", %{a: a, page: page} do
    pid = EditSession.whereis(EditSession.ref_for(page))
    assert %{ok: true} = text(a, replace(text(a, %{bind: true}), "Pending"))
    params = put_in(form_params(render(a), "#page_form_form"), ~w(page uri), "")
    a |> element("#page_form_form") |> render_change(Map.put(params, "_target", ~w(page uri)))
    assert source(a).errors[:uri]
    time_out_collection(a, pid)
    assert %{title: "Pending"} = EditSession.text(pid, :values)

    assert source(a).errors[:uri]
    assert Repo.reload!(page).title == page.title
    refute Map.has_key?(:sys.get_state(pid).clients[a.pid], :text_written)
    assert %{ok: true} = text(a, replace(text(a, %{bind: true}), page.title))
    page |> Ecto.Changeset.change(title: "Outside") |> Repo.update!() |> EditSession.sync_saved()
    assert %{value: "Outside"} = text(a, %{bind: true})
  end

  @tag :capture_log
  test "a collection timeout cannot save an empty required shared title", %{a: a, page: page, me: me} do
    Brando.endpoint().subscribe("user:#{me.id}")
    pid = EditSession.whereis(EditSession.ref_for(page))
    assert %{ok: true} = text(a, replace(text(a, %{bind: true}), ""))
    await(fn -> shown(a) == "" end)
    time_out_collection(a, pid)
    assert_receive %Phoenix.Socket.Broadcast{event: "toast", payload: %{level: :error}}
    assert Repo.reload!(page).title == page.title
    refute Map.has_key?(:sys.get_state(pid).clients[a.pid], :text_written)
    assert %{value: ""} = field = text(a, %{bind: true})
    assert %{ok: true} = text(a, insert(field, "Ready"))
    save(a, "page", form_params(render(a), "#page_form_form"))
    assert Repo.reload!(page).title == "Ready"
  end

  defp time_out_collection(a, pid) do
    writer = a.pid
    test = self()
    ref = make_ref()
    on_exit(fn -> :telemetry.detach(ref) end)

    # Stop just the collection. Earlier requests (e.g. promoted rows)
    # must finish and the editor must stay joined after the rejection.
    pause = fn
      _, {:in, {:"$gen_call", _, {:text, ^writer, {:collect_for_save, _, _}}}}, _ ->
        config = {writer, pid, ref}
        :ok = :telemetry.attach(ref, [:brando_integration, :repo, :query], &__MODULE__.resume_session/4, config)

        receive do
          ^ref ->
            send(test, {:resumed, ref})
            :done
        after
          10_000 -> :done
        end

      state, _, _ ->
        state
    end

    :ok = :sys.install(pid, {pause, nil})
    task = submit_async(a, "page")
    Task.await(task, 10_000)
    assert_receive {:resumed, ^ref}
  end

  # The first query after the timed-out call comes from checking the save.
  def resume_session(_, _, _, {writer, pid, ref}) when writer == self() do
    :telemetry.detach(ref)
    send(pid, ref)
  end

  def resume_session(_, _, _, _), do: :ok

  test "a rich paste with a refused link never reaches the other editor or the save", c do
    note = Repo.insert!(%Brando.RichTextDefaultFormTest.Note{title: "Note", subtitle: "<p>Before</p>"})
    url = "/admin/rich-notes/update/#{note.id}"
    {a, _} = live_form(c.conn, url, "note_form")
    {b, _} = live_form(c.other_conn, url, "note_form")
    path = ~w(note subtitle)
    field = text(a, %{bind: true}, path)
    doc = Yex.Doc.new()
    :ok = Yex.apply_update(doc, Base.decode64!(field.snapshot))
    para = Yex.XmlFragment.get(Yex.Doc.get_xml_fragment(doc, field.name), 0)
    leaf = Yex.XmlElement.get(para, 0)
    Yex.XmlText.insert(leaf, 0, "Pasted ")
    Yex.XmlText.format(leaf, 0, 6, %{"link" => %{"href" => "javascript:bad"}})
    update = Base.encode64(Yex.encode_state_as_update!(doc))
    assert %{error: true} = text(a, %{name: field.name, update: update}, path)
    assert text(b, %{bind: true}, path).value == note.subtitle
    params = b |> render() |> form_params("#note_form_form") |> put_in(~w(note title), "Renamed")
    save(b, "note", params, false)
    assert %{title: "Renamed", subtitle: "<p>Before</p>"} = Repo.reload!(note)
  end
end
