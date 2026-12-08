defmodule BrandoAdmin.EntryFieldSyncTest do
  # Two editors in one entry's fields (title, URI), through real LiveViews.
  # Each edit is an op on the one field the editor changed: an editor ships
  # what it changed since its last shipment, a value set back to the saved
  # one included, and never a value it merely holds.
  # Grouped, one at a time: it inserts the page "om-oss", whose URI
  # concurrent transactions would wait on
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1]
  import Ecto.Query, only: [from: 2]

  alias Brando.Pages.Page

  setup :two_editors

  # Also the setup of the synchronous module below
  def two_editors(%{current_user: me, conn: conn}) do
    page = Factory.insert(:page, creator: me, title: "Om oss", uri: "om-oss")
    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    other_conn = log_in_user(Phoenix.ConnTest.build_conn(), other)

    a = open(conn, page)
    b = open(other_conn, page)

    %{page: page, me: me, other: other, other_conn: other_conn, a: a, b: b}
  end

  defp open(conn, page) do
    {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
    view
  end

  # Both editors open the entry again, as after a reload: the tabs from the
  # setup close first, or the new ones would not edit (one tab per user).
  defp reopen(c) do
    kill_live(c.a)
    kill_live(c.b)
    {open(c.conn, c.page), open(c.other_conn, c.page)}
  end

  # The Form component, which takes the focus and blur of its fields.
  defp form(view), do: with_target(view, cid_of(view, "#page_form-el"))

  defp focus(view, field), do: view |> form() |> render_hook("focus", %{"field" => "page[#{field}]"})

  defp blur(view, field \\ "title"), do: view |> form() |> render_hook("blur", %{"field" => "page[#{field}]"})

  # A keystroke as the browser sends it: the whole form, from what the view
  # shows (or showed: `shown`), with one field changed and named.
  defp type(view, field, value, shown \\ nil) do
    params =
      (shown || render(view))
      |> form_params("#page_form_form")
      |> put_in(["page", field], value)
      |> Map.put("_target", ["page", field])

    view |> element("#page_form_form") |> render_change(params)
  end

  def edit(view, field, value) do
    focus(view, field)
    type(view, field, value)
    blur(view)
  end

  defp shown(view, field), do: view |> render() |> form_params("#page_form_form") |> get_in(["page", field])

  defp shows?(view, field, value), do: shown(view, field) == value

  # A field as the Form component holds it.
  defp form_field(view, field) do
    {components, _, _} = :sys.get_state(view.pid).components

    Enum.find_value(components, fn
      {_cid, {BrandoAdmin.Components.Form, _id, assigns, _private, _prints}} ->
        Ecto.Changeset.get_field(assigns.form.source, field)

      _ ->
        nil
    end)
  end

  def await_shown(view, field, value), do: await(fn -> shows?(view, field, value) end)

  # Both editors end where they should, and stay there once every message
  # has arrived.
  defp assert_both(%{a: a, b: b}, expected) do
    for view <- [a, b], {field, value} <- expected, do: await_shown(view, field, value)
    settle(a) && settle(b)
    for view <- [a, b], {field, value} <- expected, do: assert(shown(view, field) == value)
  end

  test "a title set back to its saved value reaches the other editor, and their next field doesn't undo it", c do
    edit(c.a, "title", "Om oss, A")
    await_shown(c.b, "title", "Om oss, A")

    edit(c.b, "title", "Om oss")
    await_shown(c.a, "title", "Om oss")

    edit(c.a, "uri", "om-oss-a")

    assert_both(c, %{"title" => "Om oss", "uri" => "om-oss-a"})
  end

  # A cleared title doesn't cast: shipped, it would be the title A opened
  # with, which A didn't type. B keeps the last title A sent.
  test "a title cleared after it shipped sends the other editor nothing", c do
    edit(c.a, "title", "Om oss, A")
    await_shown(c.b, "title", "Om oss, A")

    edit(c.a, "title", "")
    edit(c.a, "uri", "om-oss-a")
    await_shown(c.b, "uri", "om-oss-a")
    settle(c.a) && settle(c.b)

    assert shown(c.a, "title") == ""
    assert shown(c.b, "title") == "Om oss, A"
  end

  test "a required field saved blank and cleared again reaches the other editor blank", c do
    page = Factory.insert(:page, creator: c.me, title: "Tom", uri: "")
    a = open(c.conn, page)
    b = open(c.other_conn, page)

    edit(a, "uri", "tom")
    await_shown(b, "uri", "tom")

    edit(a, "uri", "")
    await_shown(b, "uri", "")
  end

  # The expiry flagged by another rule (before the publishing date) has a
  # value A chose: set back to the saved one, it ships.
  test "a field set back to its saved value while another rule flags it reaches the other editor", c do
    Repo.update_all(from(p in Page, where: p.id == ^c.page.id),
      set: [publish_at: ~U[2026-01-01 10:00:00Z], unpublish_at: ~U[2026-03-01 10:00:00Z]]
    )

    {a, b} = reopen(c)

    edit_dates(a, "unpublish_at", %{"publish_at" => "2026-01-01T10:00:00Z", "unpublish_at" => "2026-06-01T10:00:00Z"})
    await(fn -> form_field(b, :unpublish_at) == ~U[2026-06-01 10:00:00Z] end)

    edit_dates(a, "publish_at", %{"publish_at" => "2026-04-01T10:00:00Z", "unpublish_at" => "2026-06-01T10:00:00Z"})
    edit_dates(a, "unpublish_at", %{"publish_at" => "2026-04-01T10:00:00Z", "unpublish_at" => "2026-03-01T10:00:00Z"})
    assert Keyword.has_key?(form_errors(a), :unpublish_at)

    await(fn -> form_field(b, :unpublish_at) == ~U[2026-03-01 10:00:00Z] end)
  end

  # A date that doesn't cast is no change either: B keeps the last one A sent.
  test "a date typed that doesn't cast sends the other editor nothing", c do
    Repo.update_all(from(p in Page, where: p.id == ^c.page.id),
      set: [publish_at: ~U[2026-01-01 10:00:00Z], unpublish_at: ~U[2026-03-01 10:00:00Z]]
    )

    {a, b} = reopen(c)

    edit_dates(a, "unpublish_at", %{"publish_at" => "2026-01-01T10:00:00Z", "unpublish_at" => "2026-06-01T10:00:00Z"})
    await(fn -> form_field(b, :unpublish_at) == ~U[2026-06-01 10:00:00Z] end)

    edit_dates(a, "unpublish_at", %{"publish_at" => "2026-01-01T10:00:00Z", "unpublish_at" => "not a date"})
    assert Keyword.has_key?(form_errors(a), :unpublish_at)
    edit(a, "uri", "om-oss-a")
    await_shown(b, "uri", "om-oss-a")
    settle(a) && settle(b)

    assert form_field(b, :unpublish_at) == ~U[2026-06-01 10:00:00Z]
  end

  # The date inputs don't redraw their value: a keystroke sends the dates as
  # the browser holds them.
  defp edit_dates(view, field, dates) do
    focus(view, field)

    params =
      view
      |> render()
      |> form_params("#page_form_form")
      |> Map.update!("page", &Map.merge(&1, dates))
      |> Map.put("_target", ["page", field])

    view |> element("#page_form_form") |> render_change(params)
    blur(view, field)
  end

  defp form_errors(view) do
    {components, _, _} = :sys.get_state(view.pid).components

    Enum.find_value(components, fn
      {_cid, {BrandoAdmin.Components.Form, _id, assigns, _private, _prints}} -> assigns.form.source.errors
      _ -> nil
    end)
  end

  test "another editor's new title survives the first editor's next field", c do
    edit(c.a, "title", "Om oss, A")
    await_shown(c.b, "title", "Om oss, A")

    edit(c.b, "title", "Om oss, B")
    await_shown(c.a, "title", "Om oss, B")

    edit(c.a, "uri", "om-oss-a")

    assert_both(c, %{"title" => "Om oss, B", "uri" => "om-oss-a"})
  end

  test "three reverts in a row each reach the other editor", c do
    for n <- 1..3 do
      edit(c.a, "title", "Om oss #{n}")
      await_shown(c.b, "title", "Om oss #{n}")

      edit(c.b, "title", "Om oss")
      await_shown(c.a, "title", "Om oss")

      edit(c.a, "uri", "om-oss-#{n}")
      assert_both(c, %{"title" => "Om oss", "uri" => "om-oss-#{n}"})
    end
  end

  test "two editors typing in different fields without leaving them in between", c do
    focus(c.a, "title")
    focus(c.b, "uri")

    type(c.a, "title", "Om oss, A")
    type(c.b, "uri", "om-oss-b")
    type(c.a, "title", "Om oss, AA")
    type(c.b, "uri", "om-oss-bb")

    blur(c.a)
    await_shown(c.b, "title", "Om oss, AA")
    type(c.b, "uri", "om-oss-bbb")
    blur(c.b)

    assert_both(c, %{"title" => "Om oss, AA", "uri" => "om-oss-bbb"})
  end

  # The browser sends the form as it showed it: a keystroke B sent before
  # A's title reached its page carries B's old title.
  test "a keystroke sent before another editor's change arrived does not undo that change", c do
    focus(c.b, "uri")
    before = render(c.b)

    edit(c.a, "title", "Om oss, A")
    await_shown(c.b, "title", "Om oss, A")

    type(c.b, "uri", "om-oss-b", before)
    blur(c.b)

    assert_both(c, %{"title" => "Om oss, A", "uri" => "om-oss-b"})
  end

  test "a change that arrives while the field is focused applies on blur when nothing was typed", c do
    focus(c.a, "title")

    edit(c.b, "title", "Om oss, B")
    settle(c.a)
    blur(c.a)

    assert_both(c, %{"title" => "Om oss, B"})
  end

  # B's block field joins the edit session a moment after its form loads,
  # so its join can reach A after B has shipped. A, holding B's title for
  # the field it is in, must not send B the title its form still shows.
  test "an editor who joins late is sent the held value, not the one on screen", c do
    focus(c.a, "title")

    edit(c.b, "title", "Om oss, B")
    settle(c.a)
    send(c.a.pid, {:editor_joined, %{user_id: c.other.id}})
    settle(c.a)
    settle(c.b)
    blur(c.a)

    assert_both(c, %{"title" => "Om oss, B"})
  end

  test "what was typed in a focused field wins over a change that arrived meanwhile", c do
    focus(c.a, "title")

    edit(c.b, "title", "Om oss, B")
    settle(c.a)
    type(c.a, "title", "Om oss, A")
    blur(c.a)

    assert_both(c, %{"title" => "Om oss, A"})
  end

  test "each editor saves what both see", c do
    edit(c.a, "title", "Om oss, A")
    await_shown(c.b, "title", "Om oss, A")
    edit(c.b, "title", "Om oss")
    await_shown(c.a, "title", "Om oss")
    edit(c.a, "uri", "om-oss-a")
    assert_both(c, %{"title" => "Om oss", "uri" => "om-oss-a"})

    # A save is two submits: the first collects the blocks, the second writes.
    c.b |> element("#page_form_form") |> render_submit()
    assert_push_event(c.b, "b:submit", %{}, 5_000)
    c.b |> element("#page_form_form") |> render_submit()

    await(fn ->
      saved = Repo.get!(Page, c.page.id)
      saved.title == "Om oss" and saved.uri == "om-oss-a"
    end)
  end

  # A's title reaches the joiner from B as well; the other editors are not
  # sent values they already hold.
  test "an editor who joins gets the unsaved fields", c do
    edit(c.a, "title", "Om oss, A")
    await_shown(c.b, "title", "Om oss, A")
    focus(c.b, "uri")
    type(c.b, "uri", "om-oss-b")

    Phoenix.PubSub.subscribe(Brando.pubsub(), Brando.Tenant.Topic.entry("field_sync", Page, c.page.id))
    third = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    joiner = open(log_in_user(Phoenix.ConnTest.build_conn(), third), c.page)

    await_shown(joiner, "title", "Om oss, A")
    await_shown(joiner, "uri", "om-oss-b")
    assert_both(c, %{"title" => "Om oss, A", "uri" => "om-oss-b"})

    to_everyone = for {:fields_shipped, %{to: nil, changes: changes}} <- messages(), change <- changes, do: change.field
    assert to_everyone == [:uri]
  end

  # The reconnected tab's browser sends its old form (`recover_form`); the
  # other editor changed the title meanwhile. The recovered title is not a
  # change of B's and must not undo A's.
  test "a reconnect doesn't ship the browser's old values", c do
    edit(c.b, "title", "Om oss, B")
    await_shown(c.a, "title", "Om oss, B")
    before = render(c.b)
    kill_live(c.b)

    edit(c.a, "title", "Om oss, A")
    b = open(c.other_conn, c.page)
    await_shown(b, "title", "Om oss, A")

    recovered = before |> form_params("#page_form_form") |> Map.put("_target", ["image_editor_upload"])
    b |> form() |> render_hook("recover_form", recovered)
    assert shown(b, "title") == "Om oss, A"

    # After a reconnect the input can still have the focus, so a blur comes
    # without a focus first, and still ships what was typed.
    type(b, "uri", "om-oss-b")
    blur(b, "uri")

    await_shown(c.a, "uri", "om-oss-b")
    assert_both(%{a: c.a, b: b}, %{"title" => "Om oss, A", "uri" => "om-oss-b"})
  end

  test "an editor of an entry without block fields who joins gets the unsaved fields", %{conn: conn, me: me} do
    {:ok, article} =
      Brando.SyncTest.create_article(
        %{title: "No blocks", slug: "no-blocks-sync", language: "en", status: "published", year: 2020},
        me
      )

    path = "/admin/articles/update/#{article.id}/no-blocks"
    {a, _html} = live_form(conn, path, "article_form")
    a_form = with_target(a, cid_of(a, "#article_form-el"))
    a_form |> render_hook("focus", %{"field" => "article[title]"})

    params =
      a
      |> render()
      |> form_params("#article_form_form")
      |> put_in(["article", "title"], "No blocks, typed by A")
      |> Map.put("_target", ["article", "title"])

    a |> element("#article_form_form") |> render_change(params)

    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    {b, _html} = live_form(log_in_user(Phoenix.ConnTest.build_conn(), other), path, "article_form")

    await(fn ->
      b |> render() |> form_params("#article_form_form") |> get_in(["article", "title"]) ==
        "No blocks, typed by A"
    end)
  end

  # Both send the title at once: each gets the other's value while still
  # in the field, and leaving it, the one who typed ships theirs on top. The
  # clocks make both end with the same title.
  test "two editors leaving one field at once end with the same value", c do
    focus(c.a, "title")
    focus(c.b, "title")
    type(c.a, "title", "Om oss, A")
    type(c.b, "title", "Om oss, B")

    blur(c.a)
    blur(c.b)

    settle(c.a) && settle(c.b)
    assert shown(c.a, "title") == shown(c.b, "title")
  end

  # "Save and continue editing": the form stays open after the save. A save
  # is two submits: the first collects the blocks, the second writes.
  defp save_and_stay(view) do
    view |> form() |> render_hook("save_redirect_target", %{})
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
  end

  defp saved_title(page), do: Repo.get!(Page, page.id).title

  # Clocks follow the wall clock, so an edit made after another one wins
  # even when its tab has never heard of the other: here B opens after A's
  # save and knows no clocks, and A's clocks are five edits ahead.
  test "edits after a save and a reload win, both ways", c do
    for n <- 1..5, do: edit(c.a, "title", "Om oss #{n}")
    await_shown(c.b, "title", "Om oss 5")
    save_and_stay(c.a)
    await(fn -> saved_title(c.page) == "Om oss 5" end)

    # B reloads and edits before A has answered its join: B knows none of
    # A's clocks when it ships.
    kill_live(c.b)
    :sys.suspend(c.a.pid)
    b = open(c.other_conn, c.page)
    edit(b, "title", "Om oss, B after reload")
    :sys.resume(c.a.pid)
    await_shown(c.a, "title", "Om oss, B after reload")

    edit(c.a, "title", "Om oss, A again")
    await_shown(b, "title", "Om oss, A again")
    assert_both(%{a: c.a, b: b}, %{"title" => "Om oss, A again"})
  end

  test "an edit after a reconnect wins", c do
    for n <- 1..3, do: edit(c.a, "title", "Om oss #{n}")
    await_shown(c.b, "title", "Om oss 3")

    kill_live(c.a)
    a = open(c.conn, c.page)
    await_shown(a, "title", "Om oss 3")
    edit(a, "title", "Om oss, A after reconnect")

    await_shown(c.b, "title", "Om oss, A after reconnect")
  end

  # The browser lists the fields typed into while offline (`__offline_edits`,
  # see the Form hook); those are fresh edits and win over the older value
  # the others send the reconnected tab.
  test "typing done offline survives the reconnect", c do
    edit(c.b, "title", "Om oss, B")
    await_shown(c.a, "title", "Om oss, B")
    offline = c.b |> render() |> form_params("#page_form_form") |> put_in(["page", "title"], "Om oss, typed offline")
    kill_live(c.b)

    b = open(c.other_conn, c.page)
    await_shown(b, "title", "Om oss, B")

    recovered = offline |> Map.put("__offline_edits", "page[title]") |> Map.put("_target", ["image_editor_upload"])
    b |> form() |> render_hook("recover_form", recovered)

    assert_both(%{a: c.a, b: b}, %{"title" => "Om oss, typed offline"})
  end

  # The same when the others' join reply reaches the tab after its
  # recovered form: the recovery shipped the typing with a new clock,
  # which the older value in the reply doesn't beat (`take_newer/2`).
  test "typing done offline survives a join reply after the recovery", c do
    edit(c.b, "title", "Om oss, B")
    await_shown(c.a, "title", "Om oss, B")
    offline = c.b |> render() |> form_params("#page_form_form") |> put_in(["page", "title"], "Om oss, typed offline")
    kill_live(c.b)

    :sys.suspend(c.a.pid)
    b = open(c.other_conn, c.page)
    recovered = offline |> Map.put("__offline_edits", "page[title]") |> Map.put("_target", ["image_editor_upload"])
    b |> form() |> render_hook("recover_form", recovered)
    :sys.resume(c.a.pid)

    assert_both(%{a: c.a, b: b}, %{"title" => "Om oss, typed offline"})
  end

  # A tab that was alone gets its unsaved form back from the browser. An
  # editor who opens the entry later gets those values too, or their save
  # would revert them.
  test "a value recovered in a tab that was alone reaches a later joiner", c do
    kill_live(c.b)
    edit(c.a, "title", "Om oss, A alone")
    recovered_form = c.a |> render() |> form_params("#page_form_form")
    kill_live(c.a)

    a = open(c.conn, c.page)
    a |> form() |> render_hook("recover_form", Map.put(recovered_form, "_target", ["image_editor_upload"]))
    assert shown(a, "title") == "Om oss, A alone"

    b = open(c.other_conn, c.page)
    await_shown(b, "title", "Om oss, A alone")

    # It is the oldest value there is: any edit beats it.
    edit(b, "title", "Om oss, B")
    await_shown(a, "title", "Om oss, B")
  end

  # A shipped "X" and lost its connection; B then saved "Y". A's recovered
  # "X" is older than B's save, whichever reaches A first: B's join reply
  # (a clock, no value, since B saved) or A's recovered form.
  for order <- [:reply_first, :recovery_first] do
    test "a recovered value older than another editor's save goes back to the save (#{order})", c do
      edit(c.a, "title", "Om oss, X")
      await_shown(c.b, "title", "Om oss, X")
      recovered = c.a |> render() |> form_params("#page_form_form") |> Map.put("_target", ["image_editor_upload"])
      kill_live(c.a)

      edit(c.b, "title", "Om oss, Y")
      save_and_stay(c.b)
      await(fn -> saved_title(c.page) == "Om oss, Y" end)

      a =
        case unquote(order) do
          :reply_first ->
            a = open(c.conn, c.page)
            settle(c.b) && settle(a)
            a |> form() |> render_hook("recover_form", recovered)
            a

          :recovery_first ->
            :sys.suspend(c.b.pid)
            a = open(c.conn, c.page)
            a |> form() |> render_hook("recover_form", recovered)
            :sys.resume(c.b.pid)
            a
        end

      assert_both(%{a: a, b: c.b}, %{"title" => "Om oss, Y"})
      refute shown(a, "title") == "Om oss, X"
    end
  end

  describe "field locks" do
    setup c do
      Phoenix.PubSub.subscribe(Brando.pubsub(), Brando.Tenant.Topic.entry("active_field", Page, c.page.id))
      :ok
    end

    test "a blur releases the field for the other editors", c do
      focus(c.a, "title")
      assert_receive {:active_field, "page[title]", user_id, _tab} when user_id == c.me.id
      assert_push_event(c.b, "b:set_active_field", %{field: "page[title]"})

      blur(c.a)
      assert_receive {:active_field, nil, user_id, _tab} when user_id == c.me.id
      assert_push_event(c.b, "b:set_active_field", %{field: nil})
      await(fn -> presence_meta(c.page, c.me).active_field == nil end)
    end

    # Every presence write is a diff every editor's process handles. The
    # meta only serves editors who join later, so moving between fields
    # writes it once, after the moves settle.
    test "moving between fields writes the tab's presence once", c do
      Phoenix.PubSub.subscribe(Brando.pubsub(), Brando.Tenant.Topic.scoped("url:/admin/pages/update/#{c.page.id}"))

      focus(c.a, "title")
      blur(c.a)
      focus(c.a, "uri")
      await(fn -> presence_meta(c.page, c.me).active_field == "page[uri]" end)
      # time for a second write (`:active_field_write_ms`) to show up
      Process.sleep(2 * Application.fetch_env!(:brando, :active_field_write_ms))

      diffs = for %Phoenix.Socket.Broadcast{event: "presence_diff"} <- messages(), do: :diff
      assert length(diffs) == 1
    end

    # The write goes to the page it was scheduled on, carried in the timer.
    test "the delayed presence write carries the page it is for", c do
      :erlang.trace(c.a.pid, true, [:receive])
      focus(c.a, "title")
      path = "/admin/pages/update/#{c.page.id}"

      assert_receive {:trace, _, :receive, {:brando_active_field_write, _token, ^path, "page[title]"}}, 1_000
    after
      if Process.alive?(c.a.pid), do: :erlang.trace(c.a.pid, false, [:receive])
    end

    test "leaving the entry releases the field", c do
      focus(c.a, "title")
      assert_push_event(c.b, "b:set_active_field", %{field: "page[title]"})
      await(fn -> presence_meta(c.page, c.me).active_field == "page[title]" end)

      kill_live(c.a)
      user_id = c.me.id
      assert_push_event(c.b, "b:clear_user_presence", %{user_id: ^user_id}, 2_000)
    end

    test "an image field is locked while its drawer is open, and every way of closing it releases it", c do
      image = Factory.insert(:image, creator: c.me, focal: %Brando.Images.Focal{x: 50, y: 50}, status: :processed)
      Repo.update_all(from(p in Page, where: p.id == ^c.page.id), set: [meta_image_id: image.id])
      kill_live(c.a)
      a = open(c.conn, c.page)

      # ×, Done and the backdrop; Escape runs the drawer's `data-modal-close`,
      # the same commands as ×.
      for close <- [".drawer-close-button", ".drawer-footer .btn--primary", "+ .media-drawer-backdrop"] do
        a |> element("#page_meta_image-media button[phx-click*=open_image]") |> render_click()
        assert_push_event(c.b, "b:set_active_field", %{field: "page[meta_image]"})

        # The drawer's own inputs are the image's, not the entry's: they
        # neither take the lock nor release it.
        a |> form() |> render_hook("focus", %{"field" => "image[alt][en]"})
        a |> form() |> render_hook("blur", %{"field" => "image[alt][en]"})
        refute_push_event(c.b, "b:set_active_field", %{field: nil}, 100)

        a |> element("#image-drawer #{close}") |> render_click()
        assert_push_event(c.b, "b:set_active_field", %{field: nil})
      end

      assert a |> element("#image-drawer") |> render() =~ ~s(data-modal-close=)
      assert a |> element("#image-drawer") |> render() =~ "&quot;blur&quot;"
    end

    test "removing the image from its drawer ships the removal", c do
      image = Factory.insert(:image, creator: c.me, focal: %Brando.Images.Focal{x: 50, y: 50}, status: :processed)
      Repo.update_all(from(p in Page, where: p.id == ^c.page.id), set: [meta_image_id: image.id])
      {a, b} = reopen(c)

      a |> element("#page_meta_image-media button[phx-click*=open_image]") |> render_click()
      a |> element("#image-drawer button.menu-item--danger") |> render_click()

      await_shown(b, "meta_image_id", "")
    end

    # One editor with the entry open in two tabs: one of them edits (one tab
    # per user), and the other takes no field. Closing the tab that edits
    # releases its field, and the editor stays present in the other.
    test "a tab that doesn't edit takes no field, and closing the other releases only its own", c do
      second_tab = open(c.conn, c.page)

      focus(c.a, "title")
      assert_push_event(c.b, "b:set_active_field", %{field: "page[title]", tab: first})
      focus(second_tab, "uri")
      refute_push_event(c.b, "b:set_active_field", %{field: "page[uri]"}, 300)

      kill_live(c.a)
      assert_push_event(c.b, "b:set_active_field", %{field: nil, tab: ^first}, 2_000)
      refute_push_event(c.b, "b:clear_user_presence", %{}, 300)
    end

    # Moving to another field updates the tab's presence: a leave and a join
    # of the same tab. That must not release the field it moved to.
    test "a tab moving between fields is never released by its own presence update", c do
      _second_tab = open(c.conn, c.page)

      focus(c.a, "title")
      assert_push_event(c.b, "b:set_active_field", %{field: "page[title]", tab: tab})
      focus(c.a, "uri")
      assert_push_event(c.b, "b:set_active_field", %{field: "page[uri]", tab: ^tab})
      await(fn -> Enum.any?(presence_metas(c.page, c.me), &(&1.active_field == "page[uri]")) end)
      settle(c.b)

      refute_push_event(c.b, "b:set_active_field", %{field: nil, tab: ^tab}, 300)
    end
  end

  defp messages, do: self() |> Process.info(:messages) |> elem(1)

  defp presence_meta(page, user), do: page |> presence_metas(user) |> List.first(%{active_field: :absent})

  defp presence_metas(page, user) do
    "url:/admin/pages/update/#{page.id}"
    |> Brando.Tenant.Topic.scoped()
    |> Brando.presence().list()
    |> then(&(Map.get(&1, to_string(user.id)) || Map.get(&1, user.id) || %{metas: []}))
    |> Map.get(:metas)
  end
end

defmodule BrandoAdmin.EntryFieldSyncTest.AITest do
  # Not async: it configures Brando.AI in the application environment
  # (`Brando.AIStub.configure/0`), which every test reads
  use Brando.LiveCase, async: false

  import BrandoAdmin.EntryFieldSyncTest, only: [edit: 3, await_shown: 3]

  setup {BrandoAdmin.EntryFieldSyncTest, :two_editors}

  # A value the form writes itself, with no browser event to follow, ships at
  # once: an accepted AI suggestion here, an image copy or an uploaded video
  # likewise (`update_changeset/3,4`).
  test "a value the form writes itself reaches the other editor", c do
    Brando.AIStub.configure()
    Brando.AIStub.reply("A description by A")
    # The form was open before AI was configured: an edit renders the
    # Meta drawer's actions
    edit(c.a, "title", "Om oss, A")

    c.a
    |> element("button[phx-click='run_field_action'][phx-value-field='meta_description']")
    |> render_click()

    await_selector(c.a, "#page_meta_description-meta-ai-actions .ai-proposal[data-status='ready']")
    c.a |> element("#page_meta_description-meta-ai-actions button", "Accept") |> render_click()

    await_shown(c.b, "meta_description", "A description by A")
  end
end
