defmodule BrandoAdmin.OrderedEntryTest do
  # A real submit collects twice. Hold the browser's earlier form so that
  # a passing assertion cannot depend on a timely DOM patch.
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1]
  import Brando.EditSessionRejoin, only: [await_joined: 2, hold: 1, kill_session: 1, release: 1]

  alias Brando.Authorization.Boundary
  alias Brando.Authorization.Membership
  alias Brando.Authorization.Migration
  alias Brando.EditSession
  alias Brando.SyncTest
  alias Brando.SyncTest.Article
  alias Brando.Test.Users
  alias BrandoAdmin.Components.Form
  alias Ecto.Changeset
  alias Yex.Text

  @access ~w(brando.admin.access brando.synctest_articles.read brando.synctest_articles.publish)
  @edit "brando.synctest_articles.update"

  setup c do
    put_test_env(:collaborative_text, c[:shared] || false)

    if c[:mode] == :groups do
      put_test_env(:authorization_mode, :groups)
      put_test_env(:tenancy_mode, :none)
      Boundary.put_scope(nil)
      {:ok, _} = Migration.run()
    end

    :ok
  end

  defp editor, do: Users.insert_user(role: :superuser)

  defp restricted(:legacy), do: Users.insert_user(role: :editor)
  defp restricted(:groups), do: Users.insert_user(role: :editor, permissions: [@edit | @access])

  defp article(owner) do
    {:ok, article} =
      SyncTest.create_article(
        %{title: "Original", subtitle: "Stored", language: "en", slug: "original", status: "draft"},
        owner
      )

    article
  end

  defp open(user, %Article{id: id}, name), do: open_form(user, "/admin/articles/update/#{id}/#{name}", "article")
  defp page(user, entry), do: open_form(user, "/admin/pages/update/#{entry.id}", "page")

  defp open_form(user, url, root) do
    {view, _} = live_form(log_in_user(build_conn(), user), url, root <> "_form")
    %{view: view, root: root, selector: "##{root}_form_form", target: with_target(view, cid_of(view, "##{root}_form-el"))}
  end

  defp params(e), do: form_params(render(e.view), e.selector)
  defp shown(e, key), do: params(e)[e.root][key]
  defp shows(e, key, value), do: await(fn -> shown(e, key) == value end)

  defp assigns(e) do
    {components, _, _} = :sys.get_state(e.view.pid).components

    Enum.find_value(components, fn
      {_, {Form, _, assigns, _, _}} -> assigns
      _ -> nil
    end)
  end

  defp session(entry), do: EditSession.whereis(EditSession.ref_for(entry))
  defp operations(entry), do: EditSession.text(session(entry), :operations)

  defp type(e, field, value, before \\ nil) do
    path = [e.root | List.wrap(field)]
    change = (before || params(e)) |> put_in(path, value) |> Map.put("_target", path)
    e.view |> element(e.selector) |> render_change(change)
  end

  defp text(e, field, payload) do
    render_hook(e.target, "shared_text", Map.put(payload, :path, [e.root, field]))
    assert_reply(e.view, response)
    response
  end

  defp replace(e, field, value, false), do: type(e, field, value)

  defp replace(e, field, value, true) do
    %{name: name, snapshot: snapshot} = text(e, field, %{bind: true})
    doc = Yex.Doc.new()
    :ok = Yex.apply_update(doc, Base.decode64!(snapshot))
    vector = Yex.encode_state_vector!(doc)
    leaf = Yex.Doc.get_text(doc, name)
    Text.delete(leaf, 0, Text.length(leaf))
    Text.insert(leaf, 0, value)
    update = Base.encode64(Yex.encode_state_as_update!(doc, vector))
    assert %{ok: true} = text(e, field, %{name: name, update: update})
  end

  defp collect(e, form) do
    render_hook(e.target, "save_form", %{"form" => Plug.Conn.Query.encode(form), "stay" => true})
    assert_push_event(e.view, "b:submit", %{token: token}, 5_000)
    token
  end

  defp commit(e, form, token) do
    render_hook(e.target, "save_form", %{"form" => Plug.Conn.Query.encode(form), "token" => token})
    settle(e.view)
  end

  defp save(e, form \\ nil) do
    form = form || params(e)
    commit(e, form, collect(e, form))
  end

  for mode <- [:legacy, :groups], shared <- [false, true], form <- ["entries", "no-blocks"] do
    @tag shared: shared, mode: mode, form_name: form
    test "#{mode} / #{form} / Yjs #{shared}: a title-only save leaves the author's subtitle pending", c do
      owner = editor()
      entry = article(owner)
      a = open(owner, entry, "no-blocks")
      b = open(restricted(c.mode), entry, c.form_name)
      stale = params(b)
      replace(a, "subtitle", "Pending", c.shared)
      render_hook(a.target, "blur", %{"field" => "article[subtitle]"})
      shows(a, "subtitle", "Pending")
      pending = operations(entry).subtitle.operation
      assert pending.author_id == owner.id
      assert pending.path == ["subtitle"]
      assert is_binary(Jason.encode!(pending))

      if c.form_name == "entries",
        do: refute(has_element?(b.view, "[name='article[subtitle]']")),
        else: assert(shown(b, "subtitle") == "Stored")

      type(b, "title", "Reviewed", stale)
      save(b, put_in(stale, ~w(article title), "Reviewed"))
      assert %{title: "Reviewed", subtitle: "Stored"} = Repo.reload!(entry)
      assert Map.keys(assigns(b).saved_operations) == [:title]
      assert operations(entry).subtitle.pending?
      shows(a, "subtitle", "Pending")
      third = open(editor(), entry, "no-blocks")
      assert shown(third, "title") == "Reviewed"
      assert shown(third, "subtitle") == "Pending"
      if c.shared, do: assert(text(third, "subtitle", %{bind: true}).value == "Pending")
      save(a)
      assert %{title: "Reviewed", subtitle: "Pending"} = Repo.reload!(entry)
      assert assigns(a).saved_operations == %{subtitle: pending}
      refute operations(entry).subtitle.pending?
    end
  end

  for shared <- [false, true], form <- ["no-blocks", "entries"] do
    @tag shared: shared, form_name: form
    test "the author leaves during a #{form} save and the exact receipt follows the field, Yjs #{shared}", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "no-blocks")
      b = open(editor(), entry, c.form_name)
      before = params(b)
      replace(a, "subtitle", "From A", c.shared)
      pending = operations(entry).subtitle.operation
      token = collect(b, before)
      GenServer.stop(a.view.pid)
      commit(b, before, token)

      if c.form_name == "entries" do
        assert Repo.reload!(entry).subtitle == "Stored"
        assert assigns(b).saved_operations == %{}
      else
        assert Repo.reload!(entry).subtitle == "From A"
        assert assigns(b).saved_operations == %{subtitle: pending}
      end

      third = open(editor(), entry, "no-blocks")
      assert shown(third, "subtitle") == "From A"
      save(third)
      assert Repo.reload!(entry).subtitle == "From A"
      assert Map.has_key?(assigns(third).saved_operations, :subtitle) == (c.form_name == "entries")
    end
  end

  for mode <- [:legacy, :groups] do
    @tag mode: mode
    test "withdrawn #{mode} access between submits refuses the write without consuming a peer's work", c do
      owner = editor()
      entry = article(owner)

      reviewer =
        if c.mode == :legacy, do: restricted(:legacy), else: Users.insert_user(role: :editor, permissions: @access)

      group = if c.mode == :groups, do: Users.grant_permissions(reviewer, [@edit])
      a = open(owner, entry, "no-blocks")
      b = open(reviewer, entry, "no-blocks")
      type(a, "subtitle", "Pending")
      type(b, "title", "Reviewed")
      form = params(b)
      token = collect(b, form)

      if c.mode == :groups,
        do: Repo.delete!(Repo.get_by!(Membership, group_id: group.id, user_id: reviewer.id)),
        else: reviewer |> Changeset.change(role: :user) |> Repo.update!()

      refute Brando.Authorization.can?(reviewer, :update, entry)
      # A revoked group grant also redirects the reviewer out of the view.
      render_hook(b.target, "save_form", %{"form" => Plug.Conn.Query.encode(form), "token" => token})
      assert %{title: "Original", subtitle: "Stored"} = Repo.reload!(entry)
      assert operations(entry).subtitle.pending?
      save(a)
      assert Repo.reload!(entry).subtitle == "Pending"
    end
  end

  for shared <- [false, true] do
    @tag shared: shared
    test "all editors and a late joiner keep one document through a language save, Yjs #{shared}", c do
      entry = Factory.insert(:page, creator: c.current_user, language: "en", title: "About", uri: "about")
      a = page(c.current_user, entry)
      b = page(editor(), entry)
      pid = session(entry)
      type(a, "language", "no")
      form = params(a)
      token = collect(a, form)
      replace(b, "title", "Om oss", c.shared)
      commit(a, form, token)
      saved = Repo.reload!(entry)
      assert to_string(saved.language) == "no"
      third = page(editor(), saved)
      assert session(saved) == pid
      assert EditSession.ref_for(saved) == EditSession.ref_for(entry)
      for e <- [a, b, third], do: shows(e, "title", "Om oss")
      replace(third, "title", "Fra C", c.shared)
      shows(b, "title", "Fra C")
      replace(b, "title", "Fra B", c.shared)
      shows(third, "title", "Fra B")
      save(third)
      assert Repo.reload!(entry).title == "Fra B"
      assert is_nil(:sys.get_state(pid).text.doc) == not c.shared
    end

    @tag shared: shared, capture_log: true
    test "raw invalid input survives a session restart, a stale sibling and a stale submit, Yjs #{shared}", c do
      expiry = ~U[2026-06-01 10:00:00Z]
      entry = Factory.insert(:page, creator: c.current_user, title: "About", uri: "about", unpublish_at: expiry)
      a = page(c.current_user, entry)
      b = page(editor(), entry)
      stale = params(b)
      type(a, "unpublish_at", "invalid")
      invalid = operations(entry).unpublish_at.operation
      kill_session(entry)
      assert await_joined(a.view, entry) == await_joined(b.view, entry)
      type(b, "uri", "new-uri", stale)
      third = page(editor(), entry)
      save(third, stale)
      assert %{uri: "about", unpublish_at: ^expiry} = Repo.reload!(entry)

      for e <- [a, b, third] do
        source = assigns(e).form.source
        assert Keyword.has_key?(source.errors, :unpublish_at)
        assert source.params["unpublish_at"] == "invalid"
      end

      assert operations(entry).unpublish_at.operation == invalid
      type(b, "unpublish_at", "2026-07-01T10:00:00Z")
      save(third, stale)
      assert %{uri: "new-uri", unpublish_at: ~U[2026-07-01 10:00:00Z]} = Repo.reload!(entry)
    end
  end

  for first <- [:older, :newer, :fresh] do
    @tag first: first
    test "versions seen by different replicas converge when the #{first} editor rejoins first", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "no-blocks")
      b = open(editor(), entry, "no-blocks")
      type(a, "title", "Earlier")
      shows(b, "title", "Earlier")
      earlier = operations(entry)
      hold(b.view)
      type(a, "title", "Latest")
      latest = operations(entry).title.operation
      hold(a.view)
      old_pid = kill_session(entry)
      third = if c.first == :fresh, do: open(editor(), entry, "no-blocks")
      [one, two] = if c.first == :older, do: [b, a], else: [a, b]
      release(one.view)
      pid = await_joined(one.view, entry)
      release(two.view)
      assert await_joined(two.view, entry) == pid
      send(one.view.pid, {:edit_text, old_pid, {:fields, earlier}})
      for e <- Enum.reject([a, b, third], &is_nil/1), do: shows(e, "title", "Latest")
      save(b)
      assert Repo.reload!(entry).title == "Latest"
      assert assigns(b).saved_operations == %{title: latest}
    end
  end

  test "a browser retry keeps its identity and cannot replay over another author after a restart", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "no-blocks")
    b = open(editor(), entry, "no-blocks")
    stream = Ecto.UUID.generate()
    first = Map.put(params(a), "__entry_operation", stream <> ":1")
    type(a, "title", "First", first)
    assert %{id: %{stream: ^stream, sequence: 1}} = operations(entry).title.operation
    type(b, "title", "Second")
    shows(a, "title", "Second")
    kill_session(entry)
    await_joined(a.view, entry)
    await_joined(b.view, entry)
    type(a, "title", "First", first)
    assert shown(a, "title") == "Second"
    assert operations(entry).title.value == "Second"
    type(a, "title", "Third", Map.put(first, "__entry_operation", stream <> ":2"))
    shows(b, "title", "Third")
  end

  test "a control can set an omitted sibling without gaining the right to save a peer's next edit", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "entries")
    b = open(editor(), entry, "no-blocks")
    refute has_element?(a.view, "[name='article[subtitle]']")
    stale = params(a)
    changeset = Changeset.change(assigns(a).form.source, subtitle: "Set by a control")
    Phoenix.LiveView.send_update(a.view.pid, Form, id: "article_form", action: :update_changeset, changeset: changeset)
    shows(b, "subtitle", "Set by a control")
    save(a, stale)
    assert Repo.reload!(entry).subtitle == "Set by a control"
    assert %{subtitle: %{source: :action}} = assigns(a).saved_operations

    type(b, "subtitle", "New peer edit")
    type(a, "title", "Reviewed")
    save(a)
    assert %{title: "Reviewed", subtitle: "Set by a control"} = Repo.reload!(entry)
    assert operations(entry).subtitle.pending?
  end

  test "a conditional input sees the current value while visible and cannot commit it once hidden", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "no-blocks")
    b = open(editor(), entry, "partial")
    type(a, "subtitle", "Pending")
    settle(b.view)
    assert Changeset.get_field(assigns(b).form.source, :subtitle) == "Stored"
    type(b, "featured", "true")
    shows(b, "subtitle", "Pending")
    type(b, "featured", "false")
    type(b, "title", "Reviewed")
    save(b)
    assert %{title: "Reviewed", subtitle: "Stored"} = Repo.reload!(entry)
    assert operations(entry).subtitle.pending?
  end

  test "a stale capture after a field is hidden cannot adopt the displayed peer edit", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "no-blocks")
    reviewer = editor()
    b = open(reviewer, entry, "partial")
    type(a, "subtitle", "Not mine")
    type(b, "featured", "true")
    shows(b, "subtitle", "Not mine")
    type(b, "title", "My own")
    displayed = params(b)
    type(b, "featured", "false")

    render_hook(b.target, "draft_capture", %{
      "main" => Plug.Conn.Query.encode(displayed),
      "blocks" => %{},
      "generation" => 1,
      "request_id" => 1
    })

    assert_push_event(b.view, "b:draft-saved", %{}, 5_000)
    [copy] = Brando.Drafts.list(Brando.Drafts.identity(Article, entry.id, reviewer.id, :partial))
    assert copy.payload["main"]["title"] == "My own"
    refute Map.has_key?(copy.payload["main"], "subtitle")
  end

  test "a controlling input changing on submit cannot commit a now hidden peer field", c do
    entry = c.current_user |> article() |> Changeset.change(featured: true) |> Repo.update!()
    a = open(c.current_user, entry, "no-blocks")
    b = open(editor(), entry, "partial")
    type(a, "subtitle", "Still pending")
    shows(b, "subtitle", "Still pending")
    type(b, "title", "Reviewed")
    save(b, put_in(params(b), ~w(article featured), "false"))
    assert %{featured: false, title: "Reviewed", subtitle: "Stored"} = Repo.reload!(entry)
    assert Map.keys(assigns(b).saved_operations) == [:title]
    assert operations(entry).subtitle.pending?
    shows(a, "subtitle", "Still pending")
  end

  test "a delayed custom changeset only replaces its explicit sibling", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "entries")
    b = open(editor(), entry, "no-blocks")
    stale = Changeset.change(assigns(a).form.source, subtitle: "From the control")
    type(b, "title", "Peer")
    shows(a, "title", "Peer")
    title = operations(entry).title
    Phoenix.LiveView.send_update(a.view.pid, Form, id: "article_form", action: :update_changeset, changeset: stale)
    shows(b, "subtitle", "From the control")
    assert operations(entry).title == title
    assert shown(a, "title") == "Peer"
    save(a)
    assert %{title: "Peer", subtitle: "From the control"} = Repo.reload!(entry)
    assert assigns(a).saved_operations.title == title.operation
  end

  test "a picker holding a previous peer edit does not submit it again", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "entries")
    b = open(editor(), entry, "no-blocks")
    type(b, "title", "Previous")
    shows(a, "title", "Previous")
    stale = Changeset.change(assigns(a).form.source, subtitle: "From the control")
    type(b, "title", "Later")
    shows(a, "title", "Later")
    title = operations(entry).title
    Phoenix.LiveView.send_update(a.view.pid, Form, id: "article_form", action: :update_changeset, changeset: stale)
    shows(b, "subtitle", "From the control")
    assert operations(entry).title == title
    shows(a, "title", "Later")

    explicit = Changeset.put_change(assigns(a).form.source, :title, "A deliberate replacement")
    Phoenix.LiveView.send_update(a.view.pid, Form, id: "article_form", action: :update_changeset, changeset: explicit)
    shows(b, "title", "A deliberate replacement")
    save(a)
    assert %{title: "A deliberate replacement", subtitle: "From the control"} = Repo.reload!(entry)
  end

  test "a conditional input revealed by another editor receives their pending field", c do
    entry = article(c.current_user)
    author = open_form(c.current_user, "/admin/articles/update/#{entry.id}", "article")
    peer = open(editor(), entry, "partial")
    type(author, "subtitle", "Still pending")
    assert Changeset.get_field(assigns(peer).form.source, :subtitle) == "Stored"
    type(author, "featured", "true")
    shows(peer, "subtitle", "Still pending")
    type(author, "featured", "false")
    await(fn -> Changeset.get_field(assigns(peer).form.source, :featured) == false end)
    type(peer, "title", "Visible")
    save(peer)
    assert %{title: "Visible", subtitle: "Stored"} = Repo.reload!(entry)
    assert operations(entry).subtitle.pending?
  end

  for shared <- [false, true] do
    @tag shared: shared
    test "restoring a partial private copy leaves the omitted peer input alone, Yjs #{shared}", c do
      entry = article(c.current_user)
      author = open(c.current_user, entry, "no-blocks")
      peer = open(editor(), entry, "no-blocks")
      replace(peer, "subtitle", "Not mine", c.shared)
      shows(author, "subtitle", "Not mine")
      replace(author, "title", "My title", c.shared)
      shows(author, "title", "My title")

      render_hook(author.target, "draft_capture", %{
        "main" => Plug.Conn.Query.encode(params(author)),
        "blocks" => %{},
        "generation" => 1,
        "request_id" => 1
      })

      assert_push_event(author.view, "b:draft-saved", %{}, 5_000)
      [copy] = Brando.Drafts.list(Brando.Drafts.identity(Article, entry.id, c.current_user.id, :no_blocks))
      assert copy.payload["main"]["title"] == "My title"
      refute Map.has_key?(copy.payload["main"], "subtitle")
      replace(author, "title", "Discard me", c.shared)
      replace(peer, "subtitle", "Even later", c.shared)
      shows(author, "subtitle", "Even later")
      pending = operations(entry).subtitle
      render_click(author.target, "draft_restore", %{"id" => copy.id})

      for e <- [author, peer] do
        shows(e, "title", "My title")
        shows(e, "subtitle", "Even later")
      end

      assert operations(entry).subtitle == pending
      save(author)
      assert %{title: "My title", subtitle: "Even later"} = Repo.reload!(entry)
      assert assigns(author).saved_operations.subtitle == pending.operation
    end
  end

  test "two creations with identical input keep separate identities across recovery and the first save", c do
    a = open_form(c.current_user, "/admin/pages/create", "page")
    b = open_form(c.current_user, "/admin/pages/create", "page")

    for e <- [a, b] do
      type(e, "title", "New page", put_in(params(e), ~w(page uri), "new-page"))
    end

    first = assigns(a).creation_id
    second = assigns(b).creation_id
    refute first == second
    pid = EditSession.whereis(EditSession.ref(Brando.Pages.Page, "new-#{first}"))
    assert %{title: title, uri: slug} = EditSession.text(pid, :operations)
    assert title.operation.creation_id == first
    assert slug.operation.creation_id == first
    assert slug.value == "new-page"
    type(b, "title", "Changed")
    assert shown(a, "title") == "New page"

    # The header's status control belongs to the form via its form attribute.
    recovered = params(a) |> put_in(~w(page status), "draft") |> Map.put("_target", ["image_editor_upload"])
    kill_live(a.view)
    again = open_form(c.current_user, "/admin/pages/create", "page")
    render_hook(again.target, "recover_form", recovered)
    assert assigns(again).creation_id == first
    save(again, put_in(params(again), ~w(page status), "draft"))
    assert %{title: %{creation_id: ^first}, uri: %{creation_id: ^first}} = assigns(again).saved_operations
    assert assigns(again).entry.id
    assert shown(b, "title") == "Changed"
  end

  test "a post-save retry from a new LiveView cannot replace a later operation", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "no-blocks")
    b = open(editor(), entry, "no-blocks")
    first = Map.put(params(a), "__entry_operation", Ecto.UUID.generate() <> ":1")
    type(a, "title", "Before", first)
    save(b)
    kill_live(a.view)
    type(b, "title", "After")
    again = open(c.current_user, entry, "no-blocks")
    type(again, "title", "Before", first)
    assert shown(again, "title") == "After"
    save(again)
    assert Repo.reload!(entry).title == "After"
  end

  for shared <- [false, true] do
    @tag shared: shared
    test "a title edit and a delayed sibling validation preserve an outside status, Yjs #{shared}", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "no-blocks")
      b = open(editor(), entry, "locked")
      before = params(a)
      stale = put_in(params(b), ~w(article status), "draft")

      replace(a, "title", "Changed", c.shared)
      assert Map.keys(operations(entry)) == [:title]
      entry |> Changeset.change(status: :published) |> Repo.update!() |> EditSession.sync_saved()
      for e <- [a, b], do: await(fn -> assigns(e).entry.status == :published end)
      replace(a, "title", entry.title, c.shared)
      undo = operations(entry).title.operation
      type(a, "subtitle", "Delayed", before)
      save(b, stale)
      assert %{title: "Original", status: :published, subtitle: "Stored"} = Repo.reload!(entry)
      assert assigns(b).saved_operations == %{title: undo}
      assert operations(entry).subtitle.pending?
      replace(a, "title", "Final", c.shared)
      save(a)
      assert %{title: "Final", status: :published, subtitle: "Delayed"} = Repo.reload!(entry)
    end
  end

  @tag capture_log: true
  test "restoring an invalid date publishes its raw input and leaves the saved value intact", c do
    expiry = ~U[2026-06-01 10:00:00Z]
    entry = Factory.insert(:page, creator: c.current_user, title: "About", uri: "about", unpublish_at: expiry)
    a = page(c.current_user, entry)
    b = page(editor(), entry)
    raw = put_in(params(a), ~w(page unpublish_at), "not a date")

    render_hook(a.target, "draft_capture", %{
      "main" => Plug.Conn.Query.encode(raw),
      "blocks" => %{},
      "generation" => 1,
      "request_id" => 1
    })

    assert_push_event(a.view, "b:draft-saved", %{}, 5_000)
    [copy] = Brando.Drafts.list(Brando.Drafts.identity(entry.__struct__, entry.id, c.current_user.id))
    assert copy.payload["main"]["unpublish_at"] == "not a date"
    render_click(a.target, "draft_restore", %{"id" => copy.id})
    assert %{unpublish_at: %{value: "not a date"}} = operations(entry)
    await(fn -> assigns(b).form.source.params["unpublish_at"] == "not a date" end)
    save(b)
    assert Keyword.has_key?(assigns(b).form.source.errors, :unpublish_at)
    assert Repo.reload!(entry).unpublish_at == expiry
  end

  test "two language edits keep separate receipts and cannot overwrite an unoffered language", c do
    credits = %{"en" => "Garden", "no" => "Hagen", "other" => "Untouched"}
    image = Factory.insert(:image, path: "images/credits/a.jpg", status: :processed, credits: credits)
    url = "/admin/assets/images/update/#{image.id}"
    a = open_form(c.current_user, url, "image")
    b = open_form(editor(), url, "image")
    stale = params(b)
    type(a, ["credits", "no"], "En hage")
    type(b, ["credits", "en"], "A garden", stale)
    await(fn -> shown(a, "credits")["en"] == "A garden" end)
    assert shown(b, "credits")["no"] == "En hage"
    assert %{{:credits, "en"} => en, {:credits, "no"} => no} = operations(image)
    assert en.operation.path == ["credits", "en"]
    assert no.operation.path == ["credits", "no"]
    refute en.operation.author_id == no.operation.author_id
    submitted = put_in(stale, ~w(image credits other), "Unlisted")
    render_hook(b.target, "save_form", %{"form" => Plug.Conn.Query.encode(submitted), "stay" => true})
    settle(b.view)
    assert Repo.reload!(image).credits == %{"en" => "A garden", "no" => "En hage", "other" => "Untouched"}
    assert assigns(b).saved_operations == %{{:credits, "en"} => en.operation, {:credits, "no"} => no.operation}
  end

  test "normalizing a peer's URL acknowledges that operation and updates the value on both forms", c do
    entry = Factory.insert(:page, creator: c.current_user, language: "en", title: "Page", uri: "page")
    taken = "reserved-#{entry.id}"
    Factory.insert(:page, creator: c.current_user, language: "en", title: "Other", uri: taken)
    a = page(c.current_user, entry)
    b = page(editor(), entry)
    stale = params(b)
    type(a, "uri", taken)
    operation = operations(entry).uri.operation
    save(b, stale)
    saved = Repo.reload!(entry)
    refute saved.uri in [taken, entry.uri]
    assert assigns(b).saved_operations == %{uri: operation}
    refute operations(entry).uri.pending?
    render_hook(b.target, "skip_permalink_redirect", %{})
    for e <- [a, b], do: shows(e, "uri", saved.uri)
  end

  for shared <- [false, true] do
    @tag shared: shared
    test "the context drops one field and transforms a second, Yjs #{shared}", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "no-blocks")
      b = open(editor(), entry, "no-blocks")
      replace(a, "title", "Edit", c.shared)
      replace(a, "subtitle", "Awaiting approval", c.shared)
      %{title: %{operation: title}, subtitle: %{operation: subtitle}} = operations(entry)

      :sys.replace_state(b.view.pid, fn state ->
        Process.put({SyncTest, :prepare_update}, fn changeset ->
          changeset |> Changeset.delete_change(:subtitle) |> Changeset.update_change(:title, &String.upcase/1)
        end)

        state
      end)

      save(b)
      assert %{title: "EDIT", subtitle: "Stored"} = Repo.reload!(entry)
      assert assigns(b).saved_operations == %{title: title}
      assert operations(entry).subtitle.pending?

      for e <- [a, b] do
        shows(e, "title", "EDIT")
        shows(e, "subtitle", "Awaiting approval")
      end

      save(a)
      assert Repo.reload!(entry).subtitle == "Awaiting approval"
      assert assigns(a).saved_operations == %{subtitle: subtitle}
    end
  end

  @tag mode: :groups
  test "a publisher's status and a reviewer's title are authorized independently" do
    owner = editor()
    entry = article(owner)
    rights = [@edit | @access] -- ["brando.synctest_articles.publish"]
    reviewer = Users.insert_user(role: :editor, permissions: rights)
    a = open(owner, entry, "locked")
    b = open(reviewer, entry, "locked")
    refute Brando.Authorization.can?(reviewer, :publish, Article)

    # The status control is in the header. Even explicitly submitting it
    # cannot make a publisher's next save publish a reviewer's edit.
    type(b, "status", "published")
    refute Map.has_key?(operations(entry), :status)
    type(a, "status", "published")
    assert %{status: %{value: "published", pending?: true}} = operations(entry)
    type(b, "title", "Reviewed")
    save(b)
    assert %{status: :draft, title: "Reviewed"} = Repo.reload!(entry)
    assert Map.keys(assigns(b).saved_operations) == [:title]
    assert operations(entry).status.pending?
    save(a)
    assert Repo.reload!(entry).status == :published
  end

  test "a demotion stops ordinary edits before another editor can save them", c do
    owner = editor()
    entry = article(owner)
    a = open(owner, entry, "no-blocks")
    b = open(c.current_user, entry, "no-blocks")
    type(a, "subtitle", "Allowed")
    shows(b, "subtitle", "Allowed")
    owner |> Changeset.change(role: :editor) |> Repo.update!()
    type(a, "subtitle", "Denied")
    type(b, "title", "Reviewed")
    save(b)
    assert %{subtitle: "Allowed", title: "Reviewed"} = Repo.reload!(entry)
  end

  for shared <- [false, true] do
    @tag shared: shared
    test "losing field access between submits still allows a title-only save, Yjs #{shared}", c do
      writer = editor()
      entry = article(c.current_user)
      a = open(c.current_user, entry, "no-blocks")
      b = open(writer, entry, "no-blocks")
      replace(a, "subtitle", "Pending", c.shared)
      shows(b, "subtitle", "Pending")
      replace(b, "title", "Edited", c.shared)
      shows(b, "title", "Edited")
      posted = params(b)
      token = collect(b, posted)
      writer |> Changeset.change(role: :editor) |> Repo.update!()
      commit(b, posted, token)
      assert %{title: "Edited", subtitle: "Stored"} = Repo.reload!(entry)
      assert Map.keys(assigns(b).saved_operations) == [:title]
      assert operations(entry).subtitle.pending?
      save(a)
      assert %{title: "Edited", subtitle: "Pending"} = Repo.reload!(entry)
    end
  end

  @tag shared: true
  test "account grants apply before sending a field or opening a text binding", c do
    account = Users.insert_user(role: :editor)
    admin = Users.insert_user(role: :admin)
    url = "/admin/users/update/#{account.id}"
    a = open_form(admin, url, "user")
    b = open_form(c.current_user, url, "user")
    assert %{error: true} = text(a, "email", %{bind: true})
    type(a, "email", "other@example.org")
    type(a, "role", "superuser")
    type(a, "name", "New name")
    shows(b, "name", "New name")
    assert Map.keys(operations(account)) == [:name]
    assert shown(b, "email") == account.email
    assert shown(b, "role") == "editor"
    type(a, "role", "admin")
    shows(b, "role", "admin")
    assert operations(account).role.operation.author_id == admin.id
  end

  test "a user password, its confirmation and the hash stay local", c do
    new = open_form(c.current_user, "/admin/users/create", "user")
    type(new, "name", "Editor")
    password = "not-public-123"
    type(new, "password", password, put_in(params(new), ~w(user password_confirmation), password))
    ref = EditSession.ref(Brando.Users.User, "new-#{assigns(new).creation_id}")
    pid = EditSession.whereis(ref)
    assert is_pid(pid)
    assert Map.keys(EditSession.text(pid, :operations)) == [:name]
    refute inspect(:sys.get_state(pid).text, limit: :infinity) =~ password
    copy = Form.Drafts.main_params(Brando.Users.User, assigns(new).form_blueprint, assigns(new).form.source)
    refute Map.has_key?(copy, "password")
    refute Map.has_key?(copy, "password_confirmation")
    refute Jason.encode!(copy) =~ password
  end
end
