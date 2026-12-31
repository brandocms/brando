defmodule BrandoAdmin.OrderedEntryTest do
  # A real submit collects twice. Hold the browser's earlier form so that
  # a passing assertion cannot depend on a timely DOM patch.
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1]
  import Brando.EditSessionRejoin, only: [await_joined: 2, hold: 1, kill_session: 1, release: 1]
  import Brando.Test.Combinations
  import Brando.Test.EditSessionFlushes, only: [drafts: 1, edits: 1]

  alias Brando.Authorization.Boundary
  alias Brando.Authorization.Membership
  alias Brando.Authorization.Migration
  alias Brando.Drafts
  alias Brando.EditSession
  alias Brando.SelectCreateTest.Category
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

  # The edits the entry's session knows to be saved, by field
  defp saved(entry), do: for({key, %{pending?: false, operation: op}} <- operations(entry), into: %{}, do: {key, op})

  test "a save on another node refreshes the row without ordering this node's edits", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "no-blocks")
    type(a, "title", "Pending")
    local = operations(entry).title
    {epoch, _} = local.order
    foreign = %{local | operation: %{local.operation | id: Ecto.UUID.generate()}, order: {epoch + 1, 1}}
    proof = {:verified, %{title: foreign.version}, []}
    notice = EditSession.Entry.confirmation(%{title: foreign}, proof, entry)

    entry |> Changeset.change(subtitle: "Saved elsewhere") |> Repo.update!()
    send(a.view.pid, {:entry_saved, %{node: :other, tab: "other", confirmed: notice}})
    shows(a, "subtitle", "Saved elsewhere")
    assert operations(entry).title == local
    save(a)
    assert %{title: "Pending", subtitle: "Saved elsewhere"} = Repo.reload!(entry)
  end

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

  defp replace(e, field, value, true), do: edit_text(e, field, value, true)

  defp edit_text(e, field, value, replace?) do
    %{name: name, snapshot: snapshot} = text(e, field, %{bind: true})
    doc = Yex.Doc.new()
    :ok = Yex.apply_update(doc, Base.decode64!(snapshot))
    vector = Yex.encode_state_vector!(doc)
    leaf = Yex.Doc.get_text(doc, name)
    if replace?, do: Text.delete(leaf, 0, Text.length(leaf))
    Text.insert(leaf, Text.length(leaf), value)
    update = Base.encode64(Yex.encode_state_as_update!(doc, vector))
    assert %{ok: true} = text(e, field, %{name: name, update: update})
  end

  defp collect(e, form, stay \\ true) do
    render_hook(e.target, "save_form", %{"form" => Plug.Conn.Query.encode(form), "stay" => stay})
    assert_push_event(e.view, "b:submit", %{token: token}, 5_000)
    token
  end

  defp write(e, form, token),
    do: render_hook(e.target, "save_form", %{"form" => Plug.Conn.Query.encode(form), "token" => token})

  defp commit(e, form, token) do
    write(e, form, token)
    settle(e.view)
  end

  defp save(e, form \\ nil) do
    form = form || params(e)
    commit(e, form, collect(e, form))
  end

  defp pick_cover(e, cover) do
    Phoenix.LiveView.send_update(e.view.pid, Form,
      id: "article_form",
      event: "entry_field_upload_complete",
      asset_type: :image,
      field: :cover,
      path: [],
      asset: cover
    )

    settle(e.view)
  end

  test "a save collects a second cover while its notification is still in flight", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "media")
    b = open(editor(), entry, "media")
    first = Factory.insert(:image, status: :processed)
    second = Factory.insert(:image, status: :processed)
    pick_cover(b, first)
    await(fn -> Changeset.get_field(assigns(a).form.source, :cover_id) == first.id end)
    assert assigns(a).server_owned_assets.cover_id == :id
    posted = params(a)
    token = collect(a, posted)

    # Leave the session and picker running. Delay only A's notification.
    pid = session(entry)
    test = self()
    hold(a.view)

    try do
      pick_cover(b, second)

      :sys.replace_state(a.view.pid, fn state ->
        receive do
          {:edit_text, ^pid, {:fields, [:cover_id]}} = notice -> send(test, notice)
        after
          0 -> :ok
        end

        state
      end)
    after
      release(a.view)
    end

    assert_receive {:edit_text, ^pid, _} = notice
    operation = operations(entry).cover_id.operation
    commit(a, posted, token)
    send(a.view.pid, notice)
    assert Repo.reload!(entry).cover_id == second.id
    assert saved(entry).cover_id == operation
    refute operations(entry).cover_id.pending?
  end

  test "an older validation of a hidden cover input cannot republish the previous pick", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "media")
    b = open(editor(), entry, "media")
    first = Factory.insert(:image, status: :processed)
    second = Factory.insert(:image, status: :processed)
    pick_cover(b, first)
    await(fn -> Changeset.get_field(assigns(a).form.source, :cover_id) == first.id end)
    posted = params(a)
    pick_cover(b, second)
    await(fn -> Changeset.get_field(assigns(a).form.source, :cover_id) == second.id end)
    operation = operations(entry).cover_id.operation
    type(a, "cover_id", to_string(first.id), posted)
    save(a)
    assert Repo.reload!(entry).cover_id == second.id
    assert saved(entry).cover_id == operation
  end

  test "a context replacing the picked cover does not retire the pick", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "media")
    b = open(editor(), entry, "media")
    picked = Factory.insert(:image, status: :processed)
    other = Factory.insert(:image, status: :processed)
    pick_cover(b, picked)
    await(fn -> Changeset.get_field(assigns(a).form.source, :cover_id) == picked.id end)

    :sys.replace_state(a.view.pid, fn state ->
      Process.put({SyncTest, :prepare_update}, &Changeset.put_change(&1, :cover_id, other.id))
      state
    end)

    save(a)
    assert Repo.reload!(entry).cover_id == other.id
    refute Map.has_key?(saved(entry), :cover_id)
    assert operations(entry).cover_id.pending?
    save(b)
    assert Repo.reload!(entry).cover_id == picked.id
  end

  test "an earlier cover on the form cannot bypass a demotion between submits", c do
    entry = article(c.current_user)
    writer = editor()
    a = open(writer, entry, "superuser_media")
    b = open(c.current_user, entry, "media")
    cover = Factory.insert(:image, status: :processed)
    pick_cover(b, cover)
    await(fn -> Changeset.get_field(assigns(a).form.source, :cover_id) == cover.id end)
    type(a, "title", "Reviewed")
    posted = params(a)
    token = collect(a, posted)
    ignore_authority_news(a.view)
    writer |> Changeset.change(role: :editor) |> Repo.update!()
    commit(a, posted, token)
    assert %{title: "Reviewed", cover_id: nil} = Repo.reload!(entry)
    assert Map.keys(saved(entry)) == [:title]
    assert operations(entry).cover_id.pending?
    save(b)
    assert Repo.reload!(entry).cover_id == cover.id
  end

  # The unsaved work that is stored for this editor, by address
  defp unsaved(e) do
    case drafts(assigns(e).current_user) do
      [] -> %{}
      [draft] -> edits(draft)
    end
  end

  defp field(name, value), do: {[name], %{name => value}}

  # The page that had `html` is back, with typing the server hadn't stored
  defp returns(e, html, typed, opts \\ []) do
    page_returns(e.view, html, e.root <> "_form", for({name, value} <- typed, do: typed_input(name, value, opts)))
  end

  defp after_save(e, callback) do
    cid = cid_of(e.view, "##{e.root}_form-el")

    :sys.replace_state(e.view.pid, fn state ->
      update_in(state.components, fn {components, ids, next} ->
        {module, id, assigns, private, fingerprints} = components[cid]
        assigns = put_in(assigns.form_blueprint.after_save, callback)
        {Map.put(components, cid, {module, id, assigns, private, fingerprints}), ids, next}
      end)
    end)
  end

  defp save_with_paused_observer(writer, observer, entry, phase, before_release \\ &Function.identity/1) do
    if phase == :callback, do: after_save(writer, fn _, _ -> kill_session(entry) end)
    form = params(writer)
    token = collect(writer, form, false)
    hold(observer.view)

    try do
      write(writer, form, token)
      assert_redirect(writer.view)
      if phase == :verified, do: kill_session(entry)
      before_release.(entry)
    after
      release(observer.view)
    end

    await_joined(observer.view, entry)
    settle(observer.view)
  end

  defp during_save(writer, edit) do
    parent = self()
    ref = make_ref()

    after_save(writer, fn _, _ ->
      send(parent, {:written, ref})

      receive do
        {:resume, ^ref} -> :ok
      after
        10_000 -> raise "Timed out waiting for the concurrent edit"
      end
    end)

    form = params(writer)
    token = collect(writer, form, false)

    task = Task.async(fn -> write(writer, form, token) end)

    assert_receive {:written, ^ref}, 5_000

    try do
      edit.()
    after
      send(writer.view.pid, {:resume, ref})
      Task.await(task, 10_000)
    end

    assert_redirect(writer.view)
  end

  defp drop_subtitle(e, operation) do
    :sys.replace_state(e.view.pid, fn state ->
      Process.put({SyncTest, operation}, fn changeset ->
        changeset |> Changeset.delete_change(:subtitle) |> Changeset.update_change(:title, &String.upcase/1)
      end)

      state
    end)
  end

  for shared <- [false, true] do
    @tag shared: shared
    test "a partial save keeps the author's private copy through a session restart, Yjs #{shared}", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "no-blocks")
      replace(a, "title", "Edited", c.shared)
      replace(a, "subtitle", "Pending approval", c.shared)
      shows(a, "subtitle", "Pending approval")
      %{title: %{operation: title}, subtitle: %{operation: subtitle}} = operations(entry)
      assert unsaved(a) == Map.new([field("title", "Edited"), field("subtitle", "Pending approval")])
      drop_subtitle(a, :prepare_update)
      save(a)
      assert %{title: "EDITED", subtitle: "Stored"} = Repo.reload!(entry)
      assert saved(entry) == %{title: title}
      assert operations(entry).subtitle.pending?
      assert unsaved(a) == Map.new([field("subtitle", "Pending approval")])
      kill_session(entry)
      await_joined(a.view, entry)
      assert operations(entry).subtitle.operation == subtitle
      shows(a, "subtitle", "Pending approval")
      before = saved(entry)
      save(a)
      assert Repo.reload!(entry).subtitle == "Pending approval"
      assert saved(entry) == Map.put(before, :subtitle, subtitle)
      assert unsaved(a) == %{}
    end
  end

  # Without the form and the session, the draft alone tells what was saved
  after_save = for stay <- [false, true], restart <- [false, true], do: {stay, restart}

  for {[{stay, restart}, shared], more?} <- combinations([after_save, [false, true]]) do
    @tag shared: shared, stay: stay, restart: restart, every_combination: more?
    test "a callback leaves the overwritten field's draft, stay #{stay}, restart #{restart}, Yjs #{shared}", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "elsewhere")
      replace(a, "subtitle", "My pending note", c.shared)
      replace(a, "title", "Written after save", c.shared)
      shows(a, "title", "Written after save")
      form = params(a)
      token = collect(a, form, c.stay)
      title = operations(entry).title.operation

      if c.restart do
        :sys.replace_state(a.view.pid, fn state ->
          Process.put({SyncTest, :after_save}, fn -> kill_session(entry) end)
          state
        end)
      end

      render_hook(a.target, "save_form", %{"form" => Plug.Conn.Query.encode(form), "token" => token})

      if c.stay do
        settle(a.view)
        assert operations(entry).subtitle.pending?
        assert shown(a, "subtitle") == "My pending note"
        assert saved(entry) == %{title: title}
        refute operations(entry).title.pending?
        kill_live(a.view)
      else
        assert_redirect(a.view)
      end

      assert %{title: "Written after save", subtitle: "Set by after_save"} = Repo.reload!(entry)
      await(fn -> is_nil(session(entry)) end)
      again = open(c.current_user, entry, "elsewhere")
      # The session that ended in the save had marked the title as taken by it
      assert [draft] = drafts(c.current_user)
      assert edits(draft) == Map.new([field("subtitle", "My pending note")])
      assert has_element?(again.view, "[data-testid=draft-notice]")
      render_click(again.target, "draft_restore", %{"id" => draft.id})
      assert shown(again, "subtitle") == "My pending note"
    end
  end

  test "a verified edit stays saved when an observer rejoins before the writer", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "elsewhere")
    b = open(editor(), entry, "no-blocks")
    type(a, "subtitle", "My pending note")
    type(a, "title", "Written after save")
    shows(b, "title", "Written after save")

    :sys.replace_state(a.view.pid, fn state ->
      Process.put({SyncTest, :after_save}, fn ->
        kill_session(entry)
        await_joined(b.view, entry)
      end)

      state
    end)

    save(a)
    refute operations(entry).title.pending?
    assert operations(entry).subtitle.pending?

    entry
    |> Repo.reload!()
    |> Changeset.change(title: "Published separately")
    |> Repo.update!()
    |> EditSession.sync_saved()

    shows(a, "title", "Published separately")
    save(a)
    assert %{title: "Published separately", subtitle: "My pending note"} = Repo.reload!(entry)
  end

  for {[shared, observer], more?} <- combinations([[false, true], [:first, :late, :editing, :collecting, :verified]]) do
    @tag shared: shared, observer: observer, every_combination: more?
    test "a save to listing confirms only the collected edit when the observer is #{observer}, Yjs #{shared}", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "elsewhere")
      b = open(editor(), entry, "no-blocks")
      replace(a, "subtitle", "My pending note", c.shared)
      replace(a, "title", "Written after save", c.shared)
      shows(b, "subtitle", "My pending note")
      shows(b, "title", "Written after save")
      form = params(a)
      token = collect(a, form, false)
      pending = if c.observer == :collecting, do: {params(b), collect(b, params(b))}
      paused = c.observer in [:late, :collecting, :verified]
      if paused, do: hold(b.view)

      try do
        if c.observer != :verified do
          :sys.replace_state(a.view.pid, fn state ->
            Process.put({SyncTest, :after_save}, fn ->
              kill_session(entry)
              if not paused, do: await_joined(b.view, entry)
              if c.observer == :editing, do: type(b, "title", "Newer")
            end)

            state
          end)
        end

        write(a, form, token)
        assert_redirect(a.view)
        if c.observer == :verified, do: kill_session(entry)
      after
        if paused, do: release(b.view)
      end

      await_joined(b.view, entry)
      settle(b.view)
      assert operations(entry).subtitle.pending?
      assert operations(entry).title.pending? == (c.observer == :editing)

      entry
      |> Repo.reload!()
      |> Changeset.change(title: "Published separately")
      |> Repo.update!()
      |> EditSession.sync_saved()

      expected = if c.observer == :editing, do: "Newer", else: "Published separately"

      if pending do
        {posted, token} = pending
        commit(b, posted, token)
      else
        await(fn -> assigns(b).entry.title == "Published separately" end)
        shows(b, "title", expected)
        save(b)
      end

      assert %{title: ^expected, subtitle: "My pending note"} = Repo.reload!(entry)
    end
  end

  for shared <- [false, true] do
    @tag shared: shared
    test "a delayed reader takes an outside change to an acknowledged title, Yjs #{shared}", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "no-blocks")
      b = open(editor(), entry, "no-blocks")
      replace(a, "title", "Verified", c.shared)
      shows(b, "title", "Verified")

      save_with_paused_observer(a, b, entry, :verified, fn entry ->
        assert %{title: "Verified"} = stored = Repo.reload!(entry)
        stored |> Changeset.change(title: "Outside") |> Repo.update!() |> EditSession.sync_saved()
      end)

      assert shown(b, "title") == "Outside"
      refute operations(entry).title.pending?
      save(b)
      assert Repo.reload!(entry).title == "Outside"
    end
  end

  for phase <- [:running, :callback, :verified] do
    @tag phase: phase
    test "a verified unchecked toggle and clear survive the writer leaving, #{phase}", c do
      entry = article(c.current_user) |> Changeset.change(featured: true) |> Repo.update!()
      a = open_form(c.current_user, "/admin/articles/update/#{entry.id}", "article")
      b = open_form(editor(), "/admin/articles/update/#{entry.id}", "article")
      type(a, "subtitle", "")
      type(a, "featured", "false")
      await(fn -> Changeset.get_field(assigns(b).form.source, :featured) == false end)
      save_with_paused_observer(a, b, entry, c.phase)
      assert %{subtitle: nil, featured: false} = Repo.reload!(entry)
      assert %{subtitle: %{pending?: false}, featured: %{pending?: false}} = operations(entry)
    end

    @tag phase: phase, shared: true
    test "rebinding a verified clear still allows an outside replacement, #{phase}", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "no-blocks")
      b = open(editor(), entry, "no-blocks")
      edit_text(a, "subtitle", "", true)
      await(fn -> is_nil(Changeset.get_field(assigns(b).form.source, :subtitle)) end)
      save_with_paused_observer(a, b, entry, c.phase)
      assert Repo.reload!(entry).subtitle == nil
      assert %{value: ""} = text(b, "subtitle", %{bind: true})
      assert %{initial: "", value: "", pending?: false} = operations(entry).subtitle

      Repo.reload!(entry) |> Changeset.change(subtitle: "Outside") |> Repo.update!() |> EditSession.sync_saved()
      await(fn -> assigns(b).entry.subtitle == "Outside" end)
      save(b)
      assert Repo.reload!(entry).subtitle == "Outside"
    end
  end

  for {[shared, restart], more?} <- combinations([[false, true], [false, true]]) do
    @tag shared: shared, restart: restart, every_combination: more?
    test "a pending undo moves onto the verified baseline, restart #{restart}, Yjs #{shared}", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "no-blocks")
      b = open(editor(), entry, "no-blocks")
      replace(a, "title", "Written", c.shared)
      shows(b, "title", "Written")

      during_save(a, fn ->
        replace(b, "title", "Original", c.shared)
        shows(b, "title", "Original")
        # Nothing is stored of the undo while it still matches the old baseline.
        assert unsaved(b) == %{}
        if c.restart, do: kill_session(entry)
      end)

      await_joined(b.view, entry)
      await(fn -> assigns(b).entry.title == "Written" end)
      assert unsaved(b) == Map.new([field("title", "Original")])
      assert %{title: %{initial: "Written", value: "Original", pending?: true}} = operations(entry)
      Repo.reload!(entry) |> Changeset.change(title: "Outside") |> Repo.update!() |> EditSession.sync_saved()
      await(fn -> assigns(b).entry.title == "Outside" end)
      save(b)
      assert Repo.reload!(entry).title == "Original"
    end
  end

  for again <- [false, true] do
    @tag shared: true, again: again
    test "a rejoin settles only the Yjs contributions in the save, first author typed again #{again}", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "no-blocks")
      b = open(editor(), entry, "no-blocks")
      writer = open(editor(), entry, "no-blocks")
      edit_text(a, "title", " A", false)
      for e <- [writer, b], do: shows(e, "title", "Original A")
      assert unsaved(a) == Map.new([field("title", "Original A")])

      during_save(writer, fn ->
        edit_text(b, "title", " B", false)
        shows(a, "title", "Original A B")

        if c.again do
          edit_text(a, "title", " C", false)
          shows(b, "title", "Original A B C")
        end

        kill_session(entry)
      end)

      expected = if c.again, do: "Original A B C", else: "Original A B"

      for e <- [a, b] do
        await_joined(e.view, entry)
        await(fn -> assigns(e).entry.title == "Original A" end)
        shows(e, "title", expected)
      end

      assert unsaved(b) == Map.new([field("title", expected)])
      assert unsaved(a) == if(c.again, do: Map.new([field("title", expected)]), else: %{})
    end
  end

  for stay <- [false, true] do
    @tag stay: stay
    test "an unavailable read after a callback leaves the draft open, stay #{stay}", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "elsewhere")
      type(a, "title", "Written after save")
      type(a, "subtitle", "My pending note")
      form = params(a)
      token = collect(a, form, c.stay)

      :sys.replace_state(a.view.pid, fn state ->
        Process.put({SyncTest, :after_save}, fn ->
          kill_session(entry)
          Repo.delete!(entry)
        end)

        state
      end)

      render_hook(a.target, "save_form", %{"form" => Plug.Conn.Query.encode(form), "token" => token})
      assert_redirect(a.view)
      assert [draft] = drafts(c.current_user)
      assert %{["subtitle"] => %{"subtitle" => "My pending note"}} = edits(draft)
    end
  end

  test "a callback can remove the entry even when the first edit arrives on submit", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "elsewhere")
    form = put_in(params(a), ~w(article title), "Written after save")
    token = collect(a, form)
    assert operations(entry) == %{}

    :sys.replace_state(a.view.pid, fn state ->
      Process.put({SyncTest, :after_save}, fn -> Repo.delete!(entry) end)
      state
    end)

    render_hook(a.target, "save_form", %{"form" => Plug.Conn.Query.encode(form), "token" => token})
    assert_redirect(a.view)
  end

  for {[stay, peer], more?} <- combinations([[false, true], [false, true]]) do
    @tag stay: stay, peer: peer, every_combination: more?
    test "a callback keeps the detached author's unsaved input, stay #{stay}, observer #{peer}", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "elsewhere")
      b = if c.peer, do: open(editor(), entry, "no-blocks")

      Phoenix.LiveView.send_update(a.view.pid, Form,
        id: "article_form",
        action: :load_working_copy,
        revision: 1,
        revision_entry: %{entry | title: "From revision"}
      )

      shows(a, "title", "From revision")
      if b, do: type(b, "title", "Only the peer edited this"), else: await(fn -> is_nil(session(entry)) end)
      type(a, "title", "Written after save")
      type(a, "subtitle", "My pending note")
      form = params(a)
      token = collect(a, form, c.stay)
      render_hook(a.target, "save_form", %{"form" => Plug.Conn.Query.encode(form), "token" => token})

      if c.stay do
        settle(a.view)
        await(fn -> has_element?(a.view, "[data-testid=draft-notice]") end)
        kill_live(a.view)
      else
        assert_redirect(a.view)
      end

      assert %{title: "Written after save", subtitle: "Set by after_save"} = Repo.reload!(entry)
      assert [draft] = drafts(c.current_user)
      assert edits(draft) == Map.new([field("subtitle", "My pending note")])
      if b, do: assert(operations(entry).title.value == "Only the peer edited this")
      # The copy is over: what its save left is work on the entry
      assert draft.copy_id == nil
      again = open(c.current_user, entry, "elsewhere")
      render_click(again.target, "draft_restore", %{"id" => draft.id})
      assert assigns(again).working_copy == nil
      assert shown(again, "title") == if(b, do: "Only the peer edited this", else: "Written after save")
      assert shown(again, "subtitle") == "My pending note"
    end
  end

  test "recovering a partial working copy leaves other languages as they are now", c do
    note =
      Repo.insert!(%Brando.RichTextDefaultFormTest.Note{title: "A note", quotes: %{"en" => "First", "no" => "Først"}})

    path = "/admin/rich-notes/update/#{note.id}/plain"
    a = open_form(c.current_user, path, "note")
    render_hook(a.target, "store_revision", %{})

    await(fn ->
      Repo.get_by(Brando.Revisions.Revision, entry_id: note.id, entry_type: to_string(note.__struct__)) != nil
    end)

    drawer = cid_of(a.view, "#note_form-revisions-drawer-tab-activity")
    a.view |> with_target(drawer) |> render_hook("select_revision", %{"revision" => 0})
    await(fn -> assigns(a).working_copy == 0 end)
    type(a, ["quotes", "no"], "Min tekst")

    callback = fn written, _ ->
      written |> Changeset.change(quotes: Map.put(written.quotes, "no", "Adjusted")) |> Repo.update!()
    end

    after_save(a, callback)

    render_hook(a.target, "save_form", %{"form" => Plug.Conn.Query.encode(params(a)), "stay" => true})
    settle(a.view)
    assert Repo.reload!(note).quotes == %{"en" => "First", "no" => "Adjusted"}
    assert [draft] = drafts(c.current_user)
    assert edits(draft) == %{["quotes", "no"] => %{"quotes" => %{"no" => "Min tekst"}}}
    kill_live(a.view)

    note |> Repo.reload!() |> Changeset.change(quotes: %{"en" => "Later", "no" => "Adjusted"}) |> Repo.update!()
    b = open_form(c.current_user, path, "note")
    render_click(b.target, "draft_restore", %{"id" => draft.id})
    assert shown(b, "quotes")["no"] == "Min tekst"
    render_hook(b.target, "save_form", %{"form" => Plug.Conn.Query.encode(params(b)), "stay" => true})
    settle(b.view)
    assert Repo.reload!(note).quotes == %{"en" => "Later", "no" => "Min tekst"}
  end

  test "a partial insert moves the pending operation and its draft to the new entry", c do
    a = open_form(c.current_user, "/admin/articles/create", "article")
    type(a, "title", "New article", put_in(params(a), ~w(article slug), "new-article"))
    type(a, "subtitle", "Pending approval")
    # This form has no status input, so its custom action sets it.
    status = Changeset.put_change(assigns(a).form.source, :status, :draft)
    Phoenix.LiveView.send_update(a.view.pid, Form, id: "article_form", action: :update_changeset, changeset: status)
    settle(a.view)
    creation = assigns(a).creation_id
    pid = EditSession.whereis(EditSession.ref(Article, "new-#{creation}"))
    subtitle = EditSession.text(pid, :operations).subtitle.operation
    drop_subtitle(a, :prepare_create)
    save(a)
    entry = assigns(a).entry
    assert entry.id
    assert %{title: "NEW ARTICLE", subtitle: nil} = Repo.reload!(entry)
    refute Map.has_key?(saved(entry), :subtitle)
    assert %{subtitle: %{operation: ^subtitle, pending?: true}} = operations(entry)
    assert shown(a, "subtitle") == "Pending approval"
    assert [draft] = drafts(c.current_user)
    assert draft.entry_id == entry.id
    assert edits(draft) == Map.new([field("subtitle", "Pending approval")])
    save(a)
    assert Repo.reload!(entry).subtitle == "Pending approval"
    assert saved(entry) == %{subtitle: subtitle}
    assert unsaved(a) == %{}
  end

  # The session writes what it is given within a second. A save before that has
  # to tell it what is saved, or the draft it was restored from keeps it.
  test "a new entry restored from a draft and saved at once leaves nothing on offer, of its rows either", c do
    new = fn ->
      a = open_form(c.current_user, "/admin/articles/create", "article")
      update = &Phoenix.LiveView.send_update(a.view.pid, Form, Keyword.put(&1, :id, "article_form"))
      update.(action: :update_changeset, changeset: Changeset.put_change(assigns(a).form.source, :status, :draft))
      settle(a.view)
      {a, update, EditSession.whereis(EditSession.ref(Article, "new-#{assigns(a).creation_id}"))}
    end

    {a, update, _} = new.()
    type(a, "title", "New article", put_in(params(a), ~w(article slug), "new-article"))
    update.(event: "append_embed", field: :quotes, attrs: %{text: "First"})
    settle(a.view)
    [draft] = drafts(c.current_user)
    assert {["title"], %{"title" => "New article"}} in edits(draft)
    kill_live(a.view)

    {a, _, session} = new.()
    :sys.replace_state(session, &put_in(&1.recovery.started_at, System.monotonic_time(:millisecond) + 60_000))
    render_hook(a.target, "draft_restore", %{"id" => draft.id})
    shows(a, "title", "New article")
    save(a)
    assert %{title: "New article", quotes: [%{text: "First"}]} = Repo.reload!(assigns(a).entry)
    assert unsaved(a) == %{}
  end

  defp category(user, entry), do: open_form(user, "/admin/categories/update/#{entry.id}", "category")

  defp save_category(e, form) do
    render_hook(e.target, "save_form", %{"form" => Plug.Conn.Query.encode(form), "stay" => true})
    settle(e.view)
  end

  test "a title-only submit collects another editor's array multi-select and subsequent clear", c do
    entry = Repo.insert!(%Category{title: "Original"})
    selected = for tag <- ["One", "Two"], do: to_string(Repo.insert!(%Category{title: tag}).id)
    a = category(c.current_user, entry)
    b = category(editor(), entry)
    stale = params(a)
    type(b, "tags", selected)
    assert shown(b, "tags") == selected
    type(a, "title", "Updated", stale)
    save_category(a, put_in(stale, ~w(category title), "Updated"))
    assert %{title: "Updated", tags: ^selected} = Repo.reload!(entry)
    assert saved(entry).tags.path == ["tags"]

    posted = params(a)
    type(b, "tags", [""])
    cleared = operations(entry).tags.operation
    save_category(a, posted)
    assert Repo.reload!(entry).tags == []
    assert saved(entry).tags == cleared
  end

  test "an array input's name, typed offline, ends with brackets", c do
    entry = Repo.insert!(%Category{title: "Original"})
    a = category(c.current_user, entry)
    b = category(editor(), entry)
    type(b, "tags", [to_string(entry.id)])
    settle(a.view)
    html = render(a.view)
    kill_live(a.view)
    a = category(c.current_user, entry)
    returns(a, html, [{"category[tags][]", [""]}], was: [to_string(entry.id)])
    assert %{tags: %{operation: %{author_id: author}}} = operations(entry)
    assert author == c.current_user.id
    save_category(b, params(b))
    assert Repo.reload!(entry).tags == []
  end

  test "a redacted input survives another editor's save on the originating form alone", c do
    entry = Repo.insert!(%Category{title: "Original", note: "Stored"})
    a = category(c.current_user, entry)
    b = category(editor(), entry)
    type(a, "note", "Private note")
    render_hook(a.target, "blur", %{"field" => "category[note]"})
    type(a, "title", "Authored")
    assert unsaved(a) == Map.new([field("title", "Authored")])
    refute Map.has_key?(operations(entry), :note)
    assert shown(b, "note") == "Stored"
    type(b, "title", "Changed by B")
    save_category(b, params(b))
    assert %{title: "Changed by B", note: "Stored"} = Repo.reload!(entry)
    await(fn -> assigns(a).entry.title == "Changed by B" end)
    assert shown(a, "note") == "Private note"
    save_category(a, params(a))
    assert Repo.reload!(entry).note == "Private note"
    refute Map.has_key?(operations(entry), :note)
  end

  for transition <- [:none, :restart, :recheck] do
    @tag transition: transition
    test "saving a private literal retires only the earlier public edit, transition #{transition}", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "no-blocks")
      b = open(editor(), entry, "no-blocks")
      literal = ~s(<p onclick="example">Sample markup</p>)
      type(a, "subtitle", "Public")
      shows(b, "subtitle", "Public")
      assert unsaved(a) == Map.new([field("subtitle", "Public")])
      type(a, "subtitle", literal)
      assert shown(b, "subtitle") == "Public"

      case c.transition do
        :restart ->
          kill_session(entry)
          assert await_joined(a.view, entry) == await_joined(b.view, entry)

        :recheck ->
          pid = session(entry)
          Phoenix.LiveView.send_update(a.view.pid, Form, id: "article_form", event: "recheck_reads")
          settle(a.view)
          assert session(entry) == pid
          assert Changeset.get_field(assigns(a).form.source, :subtitle) == literal

        :none ->
          :ok
      end

      save(a, put_in(params(a), ~w(article subtitle), literal))
      assert Repo.reload!(entry).subtitle == literal
      refute Map.has_key?(operations(entry), :subtitle)
      refute Map.has_key?(saved(entry), :subtitle)
      assert unsaved(a) == %{}
      assert Changeset.get_field(assigns(a).form.source, :subtitle) == literal
      save(a, put_in(params(a), ~w(article subtitle), literal))
      assert Repo.reload!(entry).subtitle == literal
    end
  end

  for first <- [:retry, :older, :newer] do
    @tag first: first
    test "a saved private literal survives a retry and an older projection, first #{first}", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "no-blocks")
      b = open(editor(), entry, "no-blocks")
      literal = ~s(<p onclick="example">Sample markup</p>)
      stream = Ecto.UUID.generate()
      first = Map.put(params(a), "__entry_operation", stream <> ":1")
      type(a, "subtitle", "Public", first)
      shows(b, "subtitle", "Public")
      type(a, "subtitle", literal, Map.put(params(a), "__entry_operation", stream <> ":2"))
      if c.first != :retry, do: hold(b.view)
      save(a, put_in(params(a), ~w(article subtitle), literal))
      assert Repo.reload!(entry).subtitle == literal
      refute Map.has_key?(operations(entry), :subtitle)

      if c.first != :retry do
        hold(a.view)
        kill_session(entry)
        [one, two] = if c.first == :older, do: [b, a], else: [a, b]
        release(one.view)
        pid = await_joined(one.view, entry)
        release(two.view)
        assert await_joined(two.view, entry) == pid
        refute Map.has_key?(operations(entry), :subtitle)
      end

      type(a, "subtitle", "Public", first)
      refute Map.has_key?(operations(entry), :subtitle)
      assert Changeset.get_field(assigns(a).form.source, :subtitle) == literal
      refute inspect(:sys.get_state(session(entry)).text) =~ "Sample markup"
      type(a, "subtitle", "Latest", Map.put(params(a), "__entry_operation", stream <> ":3"))
      shows(b, "subtitle", "Latest")
      save(b)
      assert Repo.reload!(entry).subtitle == "Latest"
    end
  end

  for event <- [:sibling, :retry] do
    @tag event: event
    test "a delayed #{event} validation preserves the current private literal", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "no-blocks")
      literal = ~s(<p onclick="example">Sample markup</p>)
      stream = Ecto.UUID.generate()
      first = Map.put(params(a), "__entry_operation", stream <> ":1")
      type(a, "subtitle", "Public", first)
      stale = params(a)
      type(a, "subtitle", literal, Map.put(stale, "__entry_operation", stream <> ":2"))
      save(a, put_in(params(a), ~w(article subtitle), literal))
      assert Repo.reload!(entry).subtitle == literal

      expected =
        case c.event do
          :sibling ->
            type(a, "title", "Edited", Map.put(stale, "__entry_operation", stream <> ":3"))
            literal

          :retry ->
            newer = ~s(<p onclick="example">Corrected</p>)
            type(a, "subtitle", newer, Map.put(params(a), "__entry_operation", stream <> ":3"))
            type(a, "subtitle", "Public", first)
            newer
        end

      value = Changeset.get_field(assigns(a).form.source, :subtitle)
      save(a, put_in(params(a), ~w(article subtitle), value))
      assert Repo.reload!(entry).subtitle == expected
      if c.event == :sibling, do: assert(Repo.reload!(entry).title == "Edited")
    end
  end

  echoes = [
    collecting: "Public",
    collecting: "",
    patched: "Public",
    queued: "Public",
    validated: "Public",
    edited: "Public",
    untargeted: "Public",
    custom: "Public",
    submit: nil,
    untargeted: nil
  ]

  for {[form, {event, public}], more?} <- combinations([["no-blocks", "notes"], echoes]) do
    @tag event: event, public: public, form: form, every_combination: more?
    test "#{form} preserves a private save on an echo of #{inspect(public)} but accepts an edit, #{event}", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "no-blocks")
      b = open(editor(), entry, c.form)
      literal = ~s(<p onclick="example">Sample markup</p>)

      if c.public do
        type(a, "subtitle", c.public)
        shows(b, "subtitle", c.public)
      end

      type(b, "title", "Another title")
      posted = params(b)
      token = if c.event in [:collecting, :patched, :edited], do: collect(b, posted)
      for n <- 1..7, do: type(a, "subtitle", "More #{n}")
      shows(b, "subtitle", "More 7")
      token = if c.event == :queued, do: collect(b, posted), else: token
      next = params(b)
      type(a, "subtitle", literal)
      refute params(a)["__entry_observed"]["subtitle"]
      save(a, put_in(params(a), ~w(article subtitle), literal))
      assert Repo.reload!(entry).subtitle == literal

      case c.event do
        event when event in [:queued, :collecting] ->
          commit(b, Map.delete(posted, "__entry_observed"), token)

        :patched ->
          commit(b, next, token)

        :validated ->
          await(fn -> assigns(b).entry.subtitle == literal end)
          type(b, "title", "Changed", posted)
          save(b, put_in(posted, ~w(article title), "Changed"))
          assert Repo.reload!(entry).title == "Changed"

        :edited ->
          commit(b, put_in(posted, ~w(article subtitle), "Last keystroke"), token)

        event ->
          await(fn -> assigns(b).entry.subtitle == literal end)
          next = if event == :custom, do: put_in(posted, ~w(article subtitle), "Last keystroke"), else: posted
          if event != :submit, do: b.view |> element(b.selector) |> render_change(next)
          save(b, next)
      end

      expected = if c.event in [:edited, :custom], do: "Last keystroke", else: literal
      assert Repo.reload!(entry).subtitle == expected
    end
  end

  for saved <- [false, true] do
    @tag saved: saved
    test "delayed inputs cannot roll back a private correction across a restart, saved #{saved}", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "no-blocks")
      b = open(editor(), entry, "no-blocks")
      literal = ~s(<p onclick="example">Sample markup</p>)
      corrected = ~s(<p onclick="example">Correction</p>)
      stream = Ecto.UUID.generate()
      type(a, "subtitle", "Public", Map.put(params(a), "__entry_operation", stream <> ":1"))
      shows(b, "subtitle", "Public")
      old = Map.put(params(a), "__entry_operation", stream <> ":2")
      type(a, "subtitle", literal, old)
      if c.saved, do: save(a, put_in(params(a), ~w(article subtitle), literal))
      type(a, "subtitle", corrected, Map.put(params(a), "__entry_operation", stream <> ":4"))
      kill_session(entry)
      assert await_joined(b.view, entry) == await_joined(a.view, entry)
      type(a, "subtitle", literal, old)
      assert Changeset.get_field(assigns(a).form.source, :subtitle) == corrected
      type(a, "subtitle", "Late ordinary input", Map.put(old, "__entry_operation", stream <> ":3"))
      assert Changeset.get_field(assigns(a).form.source, :subtitle) == corrected
      refute inspect(:sys.get_state(session(entry)).text) =~ "Correction"
      save(a, put_in(params(a), ~w(article subtitle), corrected))
      assert Repo.reload!(entry).subtitle == corrected
    end
  end

  for saved <- [false, true] do
    @tag saved: saved
    test "a final echo of a public input cannot roll back a private correction, saved #{saved}", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "no-blocks")
      literal = ~s(<p onclick="example">Sample markup</p>)
      corrected = ~s(<p onclick="example">Correction</p>)
      type(a, "subtitle", "Public")
      stale = params(a)
      type(a, "subtitle", literal)
      if c.saved, do: save(a, put_in(params(a), ~w(article subtitle), literal))
      type(a, "subtitle", corrected)
      type(a, "title", "Editing", stale)
      assert Changeset.get_field(assigns(a).form.source, :subtitle) == corrected
      save(a, put_in(stale, ~w(article title), "Editing"))
      assert Repo.reload!(entry).subtitle == corrected
    end
  end

  test "the last submit cannot replay an older private input over the correction", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "no-blocks")
    literal = ~s(<p onclick="example">Sample markup</p>)
    corrected = ~s(<p onclick="example">Correction</p>)
    stream = Ecto.UUID.generate()
    type(a, "subtitle", "Public", Map.put(params(a), "__entry_operation", stream <> ":1"))
    old = Map.put(params(a), "__entry_operation", stream <> ":2")
    type(a, "subtitle", literal, old)
    posted = put_in(old, ~w(article subtitle), literal)
    token = collect(a, posted)
    type(a, "subtitle", corrected, Map.put(params(a), "__entry_operation", stream <> ":3"))
    commit(a, posted, token)
    assert Repo.reload!(entry).subtitle == corrected
  end

  for predecessor <- [:none, :retired, :undo] do
    @tag predecessor: predecessor
    test "a custom control can correct a private field without a target, public predecessor #{predecessor}", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "no-blocks")
      b = open(editor(), entry, "no-blocks")
      literal = ~s(<p onclick="example">Sample markup</p>)
      stream = Ecto.UUID.generate()
      first = Map.put(params(a), "__entry_operation", stream <> ":1")

      if c.predecessor != :none do
        type(a, "subtitle", "Public", first)
        shows(b, "subtitle", "Public")
      end

      type(a, "subtitle", literal, Map.put(params(a), "__entry_operation", stream <> ":2"))

      if c.predecessor == :retired do
        save(a, put_in(params(a), ~w(article subtitle), literal))
        a.view |> element(a.selector) |> render_change(put_in(first, ~w(article subtitle), "Public"))
      end

      if c.predecessor != :undo, do: refute(Map.has_key?(operations(entry), :subtitle))
      value = if c.predecessor == :undo, do: "Public", else: "Custom edit"
      next = params(a) |> put_in(~w(article subtitle), value) |> Map.put("__entry_operation", stream <> ":3")
      a.view |> element(a.selector) |> render_change(next)
      assert %{subtitle: %{value: ^value, pending?: true, operation: %{id: %{sequence: 3}}}} = operations(entry)
      shows(b, "subtitle", value)
      save(b)
      assert Repo.reload!(entry).subtitle == value
    end
  end

  for observer <- [:first, :late] do
    @tag observer: observer
    test "a private save to listing retires the old edit when the observer rejoins #{observer}", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "no-blocks")
      b = open(editor(), entry, "no-blocks")
      literal = ~s(<p onclick="example">Sample markup</p>)
      type(a, "subtitle", "Public")
      shows(b, "subtitle", "Public")
      stale = params(b)
      type(a, "subtitle", literal)

      after_save(a, fn _, _ ->
        kill_session(entry)
        if c.observer == :first, do: await_joined(b.view, entry)
      end)

      form = put_in(params(a), ~w(article subtitle), literal)
      token = collect(a, form, false)
      if c.observer == :late, do: hold(b.view)

      try do
        render_hook(a.target, "save_form", %{"form" => Plug.Conn.Query.encode(form), "token" => token})
        assert_redirect(a.view)
      after
        if c.observer == :late, do: release(b.view)
      end

      await_joined(b.view, entry)
      await(fn -> assigns(b).entry.subtitle == literal end)
      refute Map.has_key?(operations(entry), :subtitle)
      refute inspect(:sys.get_state(session(entry)).text) =~ "Sample markup"
      save(b, stale)
      assert Repo.reload!(entry).subtitle == literal
    end
  end

  test "an observer retains a private save when the writer leaves and the session exits", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "no-blocks")
    b = open(editor(), entry, "no-blocks")
    literal = ~s(<p onclick="example">Sample markup</p>)
    type(a, "subtitle", "Public")
    shows(b, "subtitle", "Public")
    hold(b.view)

    try do
      type(a, "subtitle", literal)
      form = put_in(params(a), ~w(article subtitle), literal)
      token = collect(a, form, false)
      render_hook(a.target, "save_form", %{"form" => Plug.Conn.Query.encode(form), "token" => token})
      assert_redirect(a.view)
      assert Repo.reload!(entry).subtitle == literal
      refute Map.has_key?(operations(entry), :subtitle)
      kill_session(entry)
    after
      release(b.view)
    end

    await_joined(b.view, entry)
    refute Map.has_key?(operations(entry), :subtitle)
    assert Changeset.get_field(assigns(b).form.source, :subtitle) == literal
    type(b, "subtitle", "Later")
    save(b)
    assert Repo.reload!(entry).subtitle == "Later"
  end

  test "a literal cannot retire a newer peer edit or an edit the context left unwritten", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "no-blocks")
    b = open(editor(), entry, "no-blocks")
    literal = ~s(<p onclick="example">Sample markup</p>)
    type(a, "subtitle", "Public")
    shows(b, "subtitle", "Public")
    type(a, "subtitle", literal)
    drop_subtitle(a, :prepare_update)
    save(a, put_in(params(a), ~w(article subtitle), literal))
    assert Repo.reload!(entry).subtitle == "Stored"
    assert %{subtitle: %{value: "Public", pending?: true}} = operations(entry)

    type(a, "subtitle", literal)
    type(b, "subtitle", "Newer")
    settle(a.view)
    later = operations(entry).subtitle.operation
    save(a, put_in(params(a), ~w(article subtitle), literal))
    assert Repo.reload!(entry).subtitle == literal
    assert %{subtitle: %{operation: ^later, pending?: true}} = operations(entry)
    shows(a, "subtitle", "Newer")
    save(b)
    assert Repo.reload!(entry).subtitle == "Newer"
  end

  test "a private literal stays on its form even after an earlier shared edit is saved", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "no-blocks")
    b = open(editor(), entry, "no-blocks")
    literal = ~s(<p onclick="example">Sample markup</p>)
    type(a, "subtitle", "Public")
    shows(b, "subtitle", "Public")
    type(a, "subtitle", literal)
    type(b, "title", "Changed by B")
    save(b)
    assert %{title: "Changed by B", subtitle: "Public"} = Repo.reload!(entry)
    await(fn -> assigns(a).entry.title == "Changed by B" end)
    assert Changeset.get_field(assigns(a).form.source, :subtitle) == literal
    save(a, put_in(params(a), ~w(article subtitle), literal))
    assert Repo.reload!(entry).subtitle == literal
  end

  test "a literal only a rich form refuses survives a peer save without entering recovery", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "no-blocks")
    b = open(editor(), entry, "no-blocks")
    literal = ~s(<p onclick="example">Sample markup</p>)
    type(a, "title", "Authored")
    type(a, "subtitle", literal)
    render_hook(a.target, "blur", %{"field" => "article[subtitle]"})
    assert unsaved(a) == Map.new([field("title", "Authored")])
    refute Map.has_key?(operations(entry), :subtitle)
    assert shown(b, "subtitle") == "Stored"
    type(b, "title", "Changed by B")
    save(b)
    assert %{title: "Changed by B", subtitle: "Stored"} = Repo.reload!(entry)
    await(fn -> assigns(a).entry.title == "Changed by B" end)
    assert Changeset.get_field(assigns(a).form.source, :subtitle) == literal
    save(a, put_in(params(a), ~w(article subtitle), literal))
    assert Repo.reload!(entry).subtitle == literal
    refute Map.has_key?(operations(entry), :subtitle)
  end

  defp preview_copy(c) do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "no-blocks")
    b = open(editor(), entry, "no-blocks")
    replace(b, "title", "Replaced", c.shared)
    replace(b, "subtitle", "Earlier", c.shared)
    shows(a, "subtitle", "Earlier")

    Phoenix.LiveView.send_update(a.view.pid, Form,
      id: "article_form",
      action: :load_working_copy,
      revision: 1,
      revision_entry: %{entry | title: "From revision", subtitle: "Restored"}
    )

    shows(a, "title", "From revision")
    {entry, a, b}
  end

  for shared <- [false, true] do
    @tag shared: shared
    test "a working copy replaces prior typing and keeps edits made after detaching, Yjs #{shared}", c do
      {entry, a, b} = preview_copy(c)
      replace(b, "subtitle", "After preview", c.shared)
      shows(b, "subtitle", "After preview")
      later = operations(entry).subtitle.operation
      save(a)
      assert %{title: "From revision", subtitle: "Restored"} = Repo.reload!(entry)
      refute operations(entry).title.pending?
      assert %{subtitle: %{operation: ^later, pending?: true}} = operations(entry)

      for e <- [a, b] do
        shows(e, "title", "From revision")
        shows(e, "subtitle", "After preview")
      end

      before = saved(entry)
      save(b)
      assert Repo.reload!(entry).subtitle == "After preview"
      assert saved(entry) == Map.put(before, :subtitle, later)
    end
  end

  for {[shared, via], more?} <- combinations([[false, true], [:handover, :reload, :legacy]]) do
    @tag shared: shared, via: via, every_combination: more?
    test "a working copy via #{via} replaces only the edits seen before detaching, Yjs #{shared}", c do
      {entry, a, b} = preview_copy(c)
      replace(b, "title", "After preview", c.shared)
      shows(b, "title", "After preview")
      later = operations(entry).title.operation
      again = resume_copy(a, entry, c)
      assert assigns(again).working_copy == 1
      assert shown(again, "title") == "From revision"
      save(again)
      assert %{title: "From revision", subtitle: "Restored"} = Repo.reload!(entry)
      assert operations(entry).subtitle.pending? == (c.via == :legacy)
      assert %{title: %{operation: ^later, pending?: true}} = operations(entry)
      shows(b, "title", "After preview")
      save(b)
      assert Repo.reload!(entry).title == "After preview"
    end
  end

  test "a working copy with the same content as an ordinary draft still detaches on restore", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "no-blocks")
    b = open(editor(), entry, "no-blocks")
    type(a, "title", "From revision")
    type(a, "subtitle", "Restored")
    shows(b, "subtitle", "Restored")
    assert [%{payload: payload}] = drafts(c.current_user)
    refute payload["working_copy"]

    Phoenix.LiveView.send_update(a.view.pid, Form,
      id: "article_form",
      action: :load_working_copy,
      revision: 1,
      revision_entry: %{entry | title: "From revision", subtitle: "Restored"}
    )

    await(fn -> assigns(a).working_copy == 1 end)
    type(b, "title", "After preview")
    later = operations(entry).title.operation
    again = resume_copy(a, entry, Map.put(c, :via, :reload))
    assert assigns(again).working_copy == 1
    assert %{title: %{operation: ^later, pending?: true}} = operations(entry)
    save(again)
    assert %{title: "From revision", subtitle: "Restored"} = Repo.reload!(entry)
    refute operations(entry).subtitle.pending?
    assert %{title: %{operation: ^later, pending?: true}} = operations(entry)
    save(b)
    assert Repo.reload!(entry).title == "After preview"
  end

  defp resume_copy(a, entry, %{via: :reload, current_user: user}) do
    draft = Enum.find(drafts(user), & &1.payload["working_copy"])
    refute Jason.encode!(draft.payload["working_copy"]) =~ "author_id"
    reopen_copy(a, entry, user, draft.id)
  end

  # A whole copy, from a release that didn't say what the working copy replaced
  defp resume_copy(a, entry, %{via: :legacy, current_user: user}) do
    %{form: form, form_blueprint: blueprint, draft: _} = assigns(a)
    main = Form.Drafts.main_params(Article, blueprint, form.source)
    payload = %{"main" => main, "blocks" => %{}, "transformers" => %{}, "modules" => %{}}
    payload = Map.put(payload, "working_copy", %{"revision" => 1})
    identity = Drafts.identity(Article, entry.id, user.id, blueprint.name)
    fingerprint = Drafts.fingerprint(form.source.data)
    version = Brando.Blueprint.Snapshot.get_current_version(Article)
    {:ok, copy} = Drafts.write(identity, Ecto.UUID.generate(), 1, payload, fingerprint, version)
    reopen_copy(a, entry, user, copy.id)
  end

  defp resume_copy(a, entry, %{via: :handover, current_user: user}) do
    again = open(user, entry, "no-blocks")
    shows(again, "title", "After preview")
    again.view |> element("[data-testid=tab-notice] button[phx-click=brando_tab_claim]") |> render_click()
    assert_push_event(a.view, "b:recovery", %{release: true}, 5_000)
    hand_typing(a.view, "article_form", [])
    await(fn -> assigns(again).working_copy == 1 end)
    again
  end

  defp reopen_copy(a, entry, user, id) do
    kill_live(a.view)
    again = open(user, entry, "no-blocks")
    shows(again, "title", "After preview")
    render_click(again.target, "draft_restore", %{"id" => id})
    again
  end

  @tag shared: true
  test "both Yjs contributors can recover their shared title until it is replaced or saved", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "no-blocks")
    b = open(editor(), entry, "no-blocks")
    edit_text(a, "title", " A", false)
    shows(b, "title", "Original A")
    edit_text(b, "title", " B", false)
    type(b, "subtitle", "Only B")
    shows(a, "title", "Original A B")
    shows(a, "subtitle", "Only B")
    kill_session(entry)
    assert await_joined(a.view, entry) == await_joined(b.view, entry)

    assert unsaved(a) == Map.new([field("title", "Original A B")])
    assert unsaved(b) == Map.new([field("title", "Original A B"), field("subtitle", "Only B")])

    replacement = Changeset.put_change(assigns(b).form.source, :title, "From a control")
    Phoenix.LiveView.send_update(b.view.pid, Form, id: "article_form", action: :update_changeset, changeset: replacement)
    shows(a, "title", "From a control")
    assert unsaved(a) == %{}

    edit_text(a, "title", " A", false)
    shows(b, "title", "From a control A")
    save(b)
    await(fn -> assigns(a).entry.title == "From a control A" end)
    edit_text(b, "title", " B", false)
    shows(a, "title", "From a control A B")
    assert unsaved(a) == %{}
  end

  for {[mode, shared, form], more?} <- combinations([[:legacy, :groups], [false, true], ["entries", "no-blocks"]]) do
    @tag shared: shared, mode: mode, form_name: form, every_combination: more?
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
      assert Map.keys(saved(entry)) == [:title]
      assert operations(entry).subtitle.pending?
      shows(a, "subtitle", "Pending")
      third = open(editor(), entry, "no-blocks")
      assert shown(third, "title") == "Reviewed"
      assert shown(third, "subtitle") == "Pending"
      if c.shared, do: assert(text(third, "subtitle", %{bind: true}).value == "Pending")
      before = saved(entry)
      save(a)
      assert %{title: "Reviewed", subtitle: "Pending"} = Repo.reload!(entry)
      assert saved(entry) == Map.put(before, :subtitle, pending)
      refute operations(entry).subtitle.pending?
    end
  end

  for {[mode, shared], more?} <- combinations([[:legacy, :groups], [false, true]]) do
    @tag shared: shared, mode: mode, every_combination: more?
    test "#{mode} / Yjs #{shared}: a title saved for its author, and changed since, stays when the rest is restored", c do
      owner = editor()
      entry = article(owner)
      a = open(owner, entry, "no-blocks")
      replace(a, "title", "By A", c.shared)
      replace(a, "subtitle", "Mine", c.shared)
      b = open(restricted(c.mode), entry, "entries")
      save(b)
      assert %{title: "By A", subtitle: "Stored"} = Repo.reload!(entry)
      for e <- [a, b], do: kill_live(e.view)
      entry |> Repo.reload!() |> Changeset.change(title: "Newer") |> Repo.update!()

      a = open(owner, entry, "no-blocks")
      assert unsaved(a) == Map.new([field("subtitle", "Mine")])
      [draft] = drafts(owner)
      render_hook(a.target, "draft_restore", %{"id" => draft.id})
      shows(a, "subtitle", "Mine")
      assert shown(a, "title") == "Newer"
      save(a)
      assert %{title: "Newer", subtitle: "Mine"} = Repo.reload!(entry)
    end
  end

  for {[shared, form], more?} <- combinations([[false, true], ["no-blocks", "entries"]]) do
    @tag shared: shared, form_name: form, every_combination: more?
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
        assert saved(entry) == %{}
      else
        assert Repo.reload!(entry).subtitle == "From A"
        assert saved(entry) == %{subtitle: pending}
      end

      third = open(editor(), entry, "no-blocks")
      assert shown(third, "subtitle") == "From A"
      assert Map.has_key?(saved(entry), :subtitle) == (c.form_name != "entries")
      save(third)
      assert Repo.reload!(entry).subtitle == "From A"
      assert saved(entry).subtitle == pending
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
      ignore_authority_news(b.view)

      submit = %{"form" => Plug.Conn.Query.encode(form), "token" => token}

      if c.mode == :groups do
        # B's view sends B away with the first message it gets from then on, which
        # can be another than the submit
        Process.flag(:trap_exit, true)
        gone = Process.monitor(b.view.pid)
        cid = cid_of(b.view, "#article_form-el")

        queue_last_events(b.view, fn push ->
          Repo.delete!(Repo.get_by!(Membership, group_id: group.id, user_id: reviewer.id))
          push.(cid, "hook", "save_form", submit)
        end)

        assert_receive {:DOWN, ^gone, _, _, {:shutdown, {:redirect, _}}}, 5_000
      else
        reviewer |> Changeset.change(role: :user) |> Repo.update!()
        render_hook(b.target, "save_form", submit)
      end

      refute Brando.Authorization.can?(reviewer, :update, entry)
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
      assert saved(entry) == %{title: latest}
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

  for peer <- [false, true] do
    @tag peer: peer
    test "an omitted action survives expiry without displacing a newer edit, peer #{peer}", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "entries")
      refute has_element?(a.view, "[name='article[subtitle]']")
      changeset = Changeset.change(assigns(a).form.source, subtitle: "Set by a control")
      Phoenix.LiveView.send_update(a.view.pid, Form, id: "article_form", action: :update_changeset, changeset: changeset)
      settle(a.view)
      drop_subtitle(a, :prepare_update)
      save(a)
      assert Repo.reload!(entry).subtitle == "Stored"
      assert operations(entry).subtitle.pending?
      assert [draft] = drafts(c.current_user)
      assert edits(draft) == Map.new([field("subtitle", "Set by a control")])
      kill_live(a.view)
      await(fn -> is_nil(session(entry)) end)
      if c.peer, do: type(open(editor(), entry, "no-blocks"), "subtitle", "Newer")
      again = open(c.current_user, entry, "entries")
      render_click(again.target, "draft_restore", %{"id" => draft.id})
      save(again)

      if c.peer do
        assert Repo.reload!(entry).subtitle == "Stored"
        assert %{subtitle: %{pending?: true, value: "Newer"}} = operations(entry)
      else
        assert Repo.reload!(entry).subtitle == "Set by a control"
        assert unsaved(again) == %{}
      end
    end
  end

  @tag mode: :groups
  test "restoring a draft rechecks an omitted action's grants", c do
    entry = article(c.current_user)
    publish = "brando.synctest_articles.publish"
    user = Users.insert_user(role: :editor, permissions: [@edit | @access] -- [publish])
    group = Users.grant_permissions(user, [publish])
    a = open(user, entry, "entries")
    type(a, "title", "Edited")
    changeset = Changeset.put_change(assigns(a).form.source, :status, :published)
    Phoenix.LiveView.send_update(a.view.pid, Form, id: "article_form", action: :update_changeset, changeset: changeset)
    settle(a.view)
    assert [draft] = drafts(user)
    assert edits(draft) == Map.new([field("title", "Edited"), field("status", "published")])
    kill_live(a.view)
    await(fn -> is_nil(session(entry)) end)

    Repo.delete!(Repo.get_by!(Membership, group_id: group.id, user_id: user.id))
    refute Brando.Authorization.can?(user, :publish, Article)
    again = open(user, entry, "entries")
    render_click(again.target, "draft_restore", %{"id" => draft.id})
    refute Map.has_key?(operations(entry), :status)
    save(again)
    assert %{title: "Edited", status: :draft} = Repo.reload!(entry)
  end

  for phase <- [:callback, :verified] do
    @tag phase: phase
    test "a waiting submit cannot revive an action on an omitted input, #{phase}", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "entries")
      b = open(editor(), entry, "no-blocks")
      changeset = Changeset.change(assigns(a).form.source, subtitle: "From a control")
      Phoenix.LiveView.send_update(a.view.pid, Form, id: "article_form", action: :update_changeset, changeset: changeset)
      shows(b, "subtitle", "From a control")
      posted = params(a)
      token = collect(a, posted)
      save_with_paused_observer(b, a, entry, c.phase)
      refute operations(entry)[:subtitle] && operations(entry).subtitle.pending?
      before = operations(entry)
      commit(a, posted, token)
      assert operations(entry) == before
      assert Repo.reload!(entry).subtitle == "From a control"
    end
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
    assert %{subtitle: %{source: :action}} = saved(entry)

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

  test "a page returning with typing in a field that is hidden by now leaves the peer edit in it", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "no-blocks")
    reviewer = editor()
    b = open(reviewer, entry, "partial")
    other = open(editor(), entry, "partial")
    type(a, "subtitle", "Not mine")
    type(b, "featured", "true")
    shows(b, "subtitle", "Not mine")
    html = render(b.view)
    kill_live(b.view)
    type(other, "featured", "false")

    b = open(reviewer, entry, "partial")
    returns(b, html, [{"article[subtitle]", "Mine"}, {"article[title]", "My own"}])
    assert %{title: %{value: "My own"}, subtitle: %{value: "Not mine"}} = operations(entry)
    # The editor is offered it, for the day the field is there again
    refute Map.has_key?(unsaved(a), ["title"])
    # The form and the session store one each, in either order
    assert {[apart], [own]} = Enum.split_with(drafts(reviewer), &is_map_key(edits(&1), ["subtitle"]))
    assert edits(apart) == Map.new([field("subtitle", "Mine")])
    assert edits(own)[["title"]] == %{"title" => "My own"}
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
    assert Map.keys(saved(entry)) == [:title]
    assert operations(entry).subtitle.pending?
    shows(a, "subtitle", "Still pending")
  end

  for {[shared, carried], more?} <- combinations([[false, true], [false, true]]) do
    @tag shared: shared, carried: carried, every_combination: more?
    test "a delayed picker keeps its author's newer title, carried #{carried}, Yjs #{shared}", c do
      entry = article(c.current_user)
      a = open(c.current_user, entry, "entries")
      b = open(editor(), entry, "no-blocks")

      if c.carried do
        replace(a, "title", "Earlier", c.shared)
        shows(a, "title", "Earlier")
      end

      stale = Changeset.change(assigns(a).form.source, subtitle: "From the control")
      replace(a, "title", "Newest", c.shared)
      shows(b, "title", "Newest")
      title = operations(entry).title.operation
      Phoenix.LiveView.send_update(a.view.pid, Form, id: "article_form", action: :update_changeset, changeset: stale)
      shows(b, "subtitle", "From the control")
      save(a)
      assert %{title: "Newest", subtitle: "From the control"} = Repo.reload!(entry)
      assert saved(entry).title == title
    end
  end

  test "a control correcting a required blank replaces its raw input and validation error", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "entries")
    type(a, "title", "")
    source = assigns(a).form.source
    assert Keyword.has_key?(source.errors, :title)
    corrected = Changeset.put_change(source, :title, "Chosen title")
    Phoenix.LiveView.send_update(a.view.pid, Form, id: "article_form", action: :update_changeset, changeset: corrected)
    settle(a.view)
    assert operations(entry).title.value == "Chosen title"
    refute Keyword.has_key?(assigns(a).form.source.errors, :title)
    assert shown(a, "title") == "Chosen title"
    save(a)
    assert Repo.reload!(entry).title == "Chosen title"
  end

  test "a validated blank the picker carries does not erase a later edit", c do
    entry = c.current_user |> article() |> Changeset.change(subtitle: nil) |> Repo.update!()
    a = open(c.current_user, entry, "no-blocks")
    type(a, "title", "Previous")
    stale = Changeset.put_change(assigns(a).form.source, :title, "Selected")
    type(a, "subtitle", "Fresh")
    assert shown(a, "subtitle") == "Fresh"
    Phoenix.LiveView.send_update(a.view.pid, Form, id: "article_form", action: :update_changeset, changeset: stale)
    settle(a.view)
    save(a)
    assert %{title: "Selected", subtitle: "Fresh"} = Repo.reload!(entry)
  end

  test "a control can deliberately put its author's title back to the saved value", c do
    entry = article(c.current_user)
    a = open(c.current_user, entry, "entries")
    type(a, "title", "Temporary")
    reset = Changeset.put_change(assigns(a).form.source, :title, entry.title)
    Phoenix.LiveView.send_update(a.view.pid, Form, id: "article_form", action: :update_changeset, changeset: reset)
    settle(a.view)
    assert operations(entry).title.value == entry.title
    assert shown(a, "title") == entry.title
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
    assert saved(entry).title == title.operation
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
    test "restoring an editor's draft leaves the peer's input beside it alone, Yjs #{shared}", c do
      entry = article(c.current_user)
      author = open(c.current_user, entry, "no-blocks")
      peer = open(editor(), entry, "no-blocks")
      replace(peer, "subtitle", "Not mine", c.shared)
      shows(author, "subtitle", "Not mine")
      replace(author, "title", "My title", c.shared)
      shows(author, "title", "My title")
      assert [draft] = drafts(c.current_user)
      assert edits(draft) == Map.new([field("title", "My title")])

      for e <- [author, peer], do: kill_live(e.view)
      await(fn -> is_nil(session(entry)) end)
      author = open(c.current_user, entry, "no-blocks")
      peer = open(editor(), entry, "no-blocks")
      replace(peer, "subtitle", "Even later", c.shared)
      shows(author, "subtitle", "Even later")
      pending = operations(entry).subtitle
      render_click(author.target, "draft_restore", %{"id" => draft.id})

      for e <- [author, peer] do
        shows(e, "title", "My title")
        shows(e, "subtitle", "Even later")
      end

      assert operations(entry).subtitle == pending
      save(author)
      assert %{title: "My title", subtitle: "Even later"} = Repo.reload!(entry)
      assert saved(entry).subtitle == pending.operation
    end
  end

  for manual <- [:never, :before, :offline] do
    @tag manual: manual
    test "recovering an offline title updates only a generated URI, manual #{manual}", c do
      a = open_form(c.current_user, "/admin/pages/create", "page")
      type(a, "title", "New page", put_in(params(a), ~w(page uri), "new-page"))
      pid = EditSession.whereis(EditSession.ref(Brando.Pages.Page, "new-#{assigns(a).creation_id}"))
      assert EditSession.text(pid, :operations).uri.operation.source == :derived
      if c.manual == :before, do: type(a, "uri", "chosen")
      # Keep this creation alive during the reconnect, as in production.
      :sys.replace_state(pid, &%{&1 | grace_ms: 30_000})
      offline = [{"page[title]", "Offline page"}] ++ if(c.manual == :offline, do: [{"page[uri]", "chosen"}], else: [])
      uri = if c.manual == :never, do: "offline-page", else: "chosen"
      html = render(a.view)
      kill_live(a.view)
      again = open_form(c.current_user, "/admin/pages/create", "page")
      follows = if c.manual == :never, do: %{"page[uri]" => "offline-page"}, else: %{}
      returns(again, html, offline, follows: follows)
      assert shown(again, "title") == "Offline page"
      :sys.replace_state(pid, &%{&1 | grace_ms: 0})
      assert shown(again, "uri") == uri
      assert EditSession.text(pid, :operations).uri.operation.source == if(c.manual == :never, do: :derived, else: :input)
      save(again, put_in(params(again), ~w(page status), "draft"))
      assert %{title: "Offline page", uri: ^uri} = Repo.reload!(assigns(again).entry)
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
    assert assigns(again).entry.id
    assert [%{creation_id: ^second}] = drafts(c.current_user)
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
      assert saved(entry) == %{title: undo}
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
    type(a, "unpublish_at", "not a date")
    assert [draft] = drafts(c.current_user)
    assert edits(draft) == Map.new([field("unpublish_at", "not a date")])
    kill_live(a.view)
    await(fn -> is_nil(session(entry)) end)

    a = page(c.current_user, entry)
    b = page(editor(), entry)
    render_click(a.target, "draft_restore", %{"id" => draft.id})
    assert %{unpublish_at: %{value: "not a date"}} = operations(entry)
    await(fn -> assigns(b).form.source.params["unpublish_at"] == "not a date" end)
    save(b)
    assert Keyword.has_key?(assigns(b).form.source.errors, :unpublish_at)
    assert Repo.reload!(entry).unpublish_at == expiry
  end

  for shared <- [false, true] do
    @tag shared: shared
    test "one translation typed offline keeps the other language, Yjs #{shared}", c do
      credits = %{"en" => "Garden", "no" => "Hagen", "other" => "Untouched"}
      image = Factory.insert(:image, path: "images/credits/a.jpg", status: :processed, credits: credits)
      url = "/admin/assets/images/update/#{image.id}"
      a = open_form(c.current_user, url, "image")
      b = open_form(editor(), url, "image")
      html = render(a.view)
      kill_live(a.view)
      type(b, ["credits", "en"], "Updated live")
      english = operations(image)[{:credits, "en"}].operation
      a = open_form(c.current_user, url, "image")
      await(fn -> shown(a, "credits")["en"] == "Updated live" end)

      returns(a, html, [{"image[credits][no]", "Typed offline"}])
      render_hook(a.target, "save_form", %{"form" => Plug.Conn.Query.encode(params(a)), "stay" => true})
      settle(a.view)
      assert Repo.reload!(image).credits == %{"en" => "Updated live", "no" => "Typed offline", "other" => "Untouched"}
      assert saved(image)[{:credits, "en"}] == english
    end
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
    assert saved(image) == %{{:credits, "en"} => en.operation, {:credits, "no"} => no.operation}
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
    assert saved(entry) == %{uri: operation}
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
      assert saved(entry) == %{title: title}
      assert operations(entry).subtitle.pending?

      for e <- [a, b] do
        shows(e, "title", "EDIT")
        shows(e, "subtitle", "Awaiting approval")
      end

      save(a)
      assert Repo.reload!(entry).subtitle == "Awaiting approval"
      assert saved(entry) == %{title: title, subtitle: subtitle}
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
    assert Map.keys(saved(entry)) == [:title]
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
    ignore_authority_news(a.view)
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
      ignore_authority_news(b.view)
      writer |> Changeset.change(role: :editor) |> Repo.update!()
      commit(b, posted, token)
      assert %{title: "Edited", subtitle: "Stored"} = Repo.reload!(entry)
      assert Map.keys(saved(entry)) == [:title]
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
