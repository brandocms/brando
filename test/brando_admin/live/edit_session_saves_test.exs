defmodule BrandoAdmin.EditSessionSavesTest do
  # Saves, outside writes and recovery copies with two editors in one entry's
  # edit session, through real LiveViews. Each test is a way work could be lost
  # or corrupted (#2992).
  # Grouped, one at a time: Proposals.apply takes the content proposal
  # advisory lock, which a test's sandbox transaction holds until the test ends
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors
  import Brando.EditSessionRejoin
  import Brando.Test.EditSessionFlushes, only: [stored: 2]
  import Ecto.Query, only: [from: 2, where: 3]

  alias Brando.Content.Proposals
  alias Brando.Content.Proposals.DeleteBlock
  alias Brando.Content.Proposals.InsertBlock
  alias Brando.EditSession
  alias Brando.Pages.Page
  alias BrandoAdmin.Components.Form.BlockField
  alias BrandoAdmin.Components.Form.BlockField.Ops

  @block_field "page_form-blocks-blocks"

  setup :two_editors

  # Also the setup of the synchronous module below
  def two_editors(%{current_user: me}) do
    c = Brando.ProposalFixtures.context()
    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    other_conn = log_in_user(Phoenix.ConnTest.build_conn(), other)
    uids = c.identity |> rows() |> Enum.map(& &1.block.uid)
    Map.merge(c, %{me: me, other: other, other_conn: other_conn, uids: uids})
  end

  def texts(page), do: Enum.map(rows(page), &{&1.block.uid, hd(&1.block.refs).data.data.text})

  def open(conn, page) do
    {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
    await_selector(view, "[data-block-uid]")
    view
  end

  # A save is two submits: the first collects the blocks (the session's
  # state is read here), the second writes.
  def save_read(view) do
    view |> form("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
  end

  def save_write(view), do: view |> form("#page_form_form") |> render_submit()

  # "Save and continue editing": the editor stays open after the save.
  def stay(view), do: view |> with_target(form_cid(view)) |> render_hook("save_redirect_target", %{})

  # The Form component's id, to send it the events its buttons send.
  def form_cid(view), do: cid_of(view, "#page_form-el")

  defp insert_block(view, c, sequence) do
    Phoenix.LiveView.send_update(view.pid, BlockField,
      id: @block_field,
      event: "insert_block",
      sequence: sequence,
      module_id: c.text_module.id
    )
  end

  defp new_uid(view, known) do
    ~r/data-block-uid="([^"]+)"/
    |> Regex.scan(render(view))
    |> Enum.map(&List.last/1)
    |> Enum.uniq()
    |> Kernel.--(known)
    |> List.first()
  end

  defp added_block(a, b, c) do
    insert_block(a, c, 0)
    await(fn -> new_uid(a, c.uids) != nil end)
    uid = new_uid(a, c.uids)
    await(fn -> render(b) =~ ~s(data-block-uid="#{uid}") end)
    uid
  end

  defp block_count(uid), do: Repo.one(from(b in Brando.Content.Block, where: b.uid == ^uid, select: count(b.id)))

  # The view has handled what it was sent and the chains of updates that
  # sent itself (a save's goes Form → block field → Form), and the client
  # has its pushes: what a fixed sleep or a long refute would otherwise wait for.
  def idle(view) do
    settle(view)
    settle(view)
  end

  defp session_pid(page), do: EditSession.whereis(EditSession.ref(Page, page.id, page.language))

  def revisions(page),
    do: Repo.one(from(r in Brando.Revisions.Revision, where: r.entry_id == ^page.id, select: max(r.revision)))

  # A form that comes back to a new session joins it with its text, and then
  # with its blocks
  def session_state(page) do
    await(fn -> match?({:ok, _}, EditSession.fetch(session_pid(page), :blocks)) end)
    {:ok, %{state: state}} = EditSession.fetch(session_pid(page), :blocks)
    state
  end

  # The accounts whose unsaved work a block holds
  def authors(page, uid),
    do: page |> session_state() |> Ops.marks(uid) |> BlockField.Authors.accounts() |> Enum.sort()

  # Save and close rebases the session too. Without it the other editor's
  # session would keep the new block as unsaved and every later save of theirs
  # would fail with "uid has already been taken".
  # With the navigation and the other views of the admin beside the form, as editors have it
  @tag admin_views: true
  test "after a save that closes the editor, the other editor can still save", c do
    [first | _] = c.uids
    a = open(c.conn, c.identity)
    b = open(c.other_conn, c.identity)
    new = added_block(a, b, c)

    save_read(a)
    save_write(a)
    assert_redirect(a)

    await(fn -> shows_saved?(b, new) end)
    assert session_state(c.identity).statuses[new] == :persisted
    type(b, first, "<p>B, after A closed</p>")
    stay(b)
    save_read(b)
    save_write(b)

    await(fn -> Map.new(texts(c.identity))[first] == "<p>B, after A closed</p>" end)
    assert block_count(new) == 1
    assert length(rows(c.identity)) == 4
  end

  # Two saves at once with a new block. The second write inserts the
  # block again and is refused; once the first save's rebase has arrived, a
  # retry goes through.
  @tag :capture_log
  test "of two overlapping saves the second can be retried, without a duplicate block", c do
    a = open(c.conn, c.identity)
    b = open(c.other_conn, c.identity)
    new = added_block(a, b, c)
    stay(a)
    stay(b)

    save_read(a)
    save_read(b)
    # Hold just the rebase. Both writers must still be able to collect
    # their entry fields from the session before writing.
    topic = EditSession.ref_for(c.identity).topic
    Phoenix.PubSub.subscribe(Brando.pubsub(), topic)

    :sys.replace_state(b.pid, fn state ->
      Phoenix.PubSub.unsubscribe(Brando.pubsub(), topic)
      state
    end)

    save_write(a)
    assert_receive {:edit_session, :blocks, %{kind: :rebase}} = rebase, 5_000
    save_write(b)

    :sys.replace_state(b.pid, fn state ->
      Phoenix.PubSub.subscribe(Brando.pubsub(), topic)
      state
    end)

    send(b.pid, rebase)

    assert block_count(new) == 1

    await(fn -> shows_saved?(b, new) end)
    type(b, new, "<p>B retries</p>")
    save_read(b)
    save_write(b)

    await(fn -> Map.new(texts(c.identity))[new] == "<p>B retries</p>" end)
    assert block_count(new) == 1
    assert length(rows(c.identity)) == 4
  end

  # The other order: A's rebase reaches B between its collect and its write.
  # The write the first submit asked for collects the blocks again, from the
  # saved rows, instead of inserting the new block a second time.
  test "of two overlapping saves the second collects again when the first's rebase arrives before it writes", c do
    a = open(c.conn, c.identity)
    b = open(c.other_conn, c.identity)
    new = added_block(a, b, c)
    stay(a)
    stay(b)

    save_read(a)
    type(b, new, "<p>B, after A read</p>")
    save_read(b)
    save_write(a)
    await(fn -> shows_saved?(b, new) end)
    save_read(b)
    save_write(b)

    await(fn -> Map.new(texts(c.identity))[new] == "<p>B, after A read</p>" end)
    assert block_count(new) == 1
    assert length(rows(c.identity)) == 4
  end

  # The save button and ⌘S push the form's fields (`save_form`) instead of
  # submitting the form, so the focused input keeps typing during a save.
  test "a save pushed as form fields saves like a submit", c do
    [first | _] = c.uids
    a = open(c.conn, c.identity)
    stay(a)
    type(a, first, "<p>Saved by a pushed save</p>")
    form = a |> render() |> form_params("#page_form_form") |> put_in(["page", "title"], "Pushed")
    cid = form_cid(a)

    a |> with_target(cid) |> render_hook("save_form", %{"form" => Plug.Conn.Query.encode(form)})
    assert_push_event(a, "b:submit", %{token: token})
    a |> with_target(cid) |> render_hook("save_form", %{"form" => Plug.Conn.Query.encode(form), "token" => token})

    await(fn -> Repo.get!(Page, c.identity.id).title == "Pushed" end)
    assert Map.new(texts(c.identity))[first] == "<p>Saved by a pushed save</p>"
  end

  for request <- [:close, :continue, :submit] do
    @tag request: request
    test "a second save (#{request}) after collection keeps the next edit on the form", c do
      [first | _] = c.uids
      view = open(c.conn, c.identity)
      type(view, first, "<p>First save</p>")
      before = revisions(c.identity)
      push_save(view, "page_form", %{"stay" => c.request != :continue})
      assert_push_event(view, "b:submit", %{token: token})

      type(view, first, "<p>Edited while saving</p>")

      case c.request do
        :close -> push_save(view, "page_form", %{})
        :continue -> push_save(view, "page_form", %{"stay" => true})
        :submit -> view |> form("#page_form_form") |> render_submit()
      end

      assert revisions(c.identity) == before

      push_save(view, "page_form", %{"token" => token})
      idle(view)
      assert revisions(c.identity) == (before || -1) + 1
      assert Map.new(texts(c.identity))[first] == "<p>First save</p>"
      assert shown_text(view, first) == "<p>Edited while saving</p>"
      push_save(view, "page_form", %{})
      assert_push_event(view, "b:submit", %{token: next})
      push_save(view, "page_form", %{"token" => next})
      assert_redirect(view, "/admin/pages")
      assert Map.new(texts(c.identity))[first] == "<p>Edited while saving</p>"
    end
  end

  test "a second shortcut without another edit still closes as requested", c do
    [first | _] = c.uids
    view = open(c.conn, c.identity)
    type(view, first, "<p>First save</p>")
    push_save(view, "page_form", %{})
    assert_push_event(view, "b:submit", %{token: token})
    push_save(view, "page_form", %{"stay" => true})
    push_save(view, "page_form", %{"token" => token})
    assert_redirect(view, "/admin/pages")
    assert Map.new(texts(c.identity))[first] == "<p>First save</p>"
  end

  # A save whose new URL opens the redirect prompt must not leave the edit
  # session on the old rows, its mark pinning the op log, until the prompt is
  # answered.
  test "a save that asks about a redirect moves the session on at once", c do
    [first | _] = c.uids
    a = open(c.conn, c.identity)
    b = open(c.other_conn, c.identity)
    stay(a)
    type(a, first, "<p>Saved with a new URL</p>")
    a |> form("#page_form_form") |> render_change(%{"page" => %{"uri" => "moved-on"}, "_target" => ["page", "uri"]})
    save_read(a)
    save_write(a)
    assert render(a) =~ "moved-on"

    session = EditSession.whereis(EditSession.ref(Page, c.identity.id, c.identity.language))
    await(fn -> :sys.get_state(session).data.fields[:blocks].marks == %{} end)
    assert session_state(c.identity).diffs[first] in [nil, %{}]
    assert shown_text(b, first) == "<p>Saved with a new URL</p>"
  end

  # The save button and then ⌘S (or ⌘S twice) before the first answers must
  # not write the entry twice.
  test "two quick saves write once", c do
    [first | _] = c.uids
    a = open(c.conn, c.identity)
    stay(a)
    type(a, first, "<p>Saved once</p>")
    cid = form_cid(a)
    form = a |> render() |> form_params("#page_form_form") |> Plug.Conn.Query.encode()

    revisions = fn ->
      Repo.one(from(r in Brando.Revisions.Revision, where: r.entry_id == ^c.identity.id, select: count()))
    end

    before = revisions.()
    a |> with_target(cid) |> render_hook("save_form", %{"form" => form})
    a |> with_target(cid) |> render_hook("save_form", %{"form" => form})

    # the b:submit is answered, as the browser does, with its token
    assert_receive {ref, {:push_event, "b:submit", %{token: token}}} when is_reference(ref)
    a |> with_target(cid) |> render_hook("save_form", %{"form" => form, "token" => token})
    await(fn -> revisions.() - before == 1 end)

    # no second one: the view has handled everything both saves started
    idle(a)
    refute_received {_, {:push_event, "b:submit", _}}
    assert revisions.() - before == 1
    assert Map.new(texts(c.identity))[first] == "<p>Saved once</p>"

    # a b:submit answered after its save wrote is ignored
    a |> with_target(cid) |> render_hook("save_form", %{"form" => form, "token" => 12_345})
    idle(a)
    refute_received {_, {:push_event, "b:submit", _}}
    assert revisions.() - before == 1
  end

  # A save's mark is cleared when the save is done, not after a
  # fixed time. A save that fails lets go of it at once.
  @tag :capture_log
  test "a save that fails lets the session forget what it read", c do
    a = open(c.conn, c.identity)
    stay(a)
    session = EditSession.whereis(EditSession.ref(Page, c.identity.id, c.identity.language))
    marked? = fn -> Map.has_key?(:sys.get_state(session).data.fields[:blocks].marks, a.pid) end

    a |> form("#page_form_form") |> render_change(%{"page" => %{"title" => ""}, "_target" => ["page", "title"]})
    save_read(a)
    assert marked?.()
    save_write(a)
    await(fn -> not marked?.() end)
  end

  # A keystroke on a block that was new when a save read the state, landing
  # before the save's rebase: it is replayed onto the saved rows, and later
  # saves keep working.
  test "typing in a new block while another editor's save runs is kept, and saves after it work", c do
    a = open(c.conn, c.identity)
    b = open(c.other_conn, c.identity)
    new = added_block(a, b, c)
    stay(a)

    type(b, new, "<p>B first</p>")
    await(fn -> shown_text(a, new) == "<p>B first</p>" end)

    save_read(a)
    type(b, new, "<p>B typed during A's save</p>")
    save_write(a)
    await(fn -> shows_saved?(b, new) end)

    assert session_state(c.identity).statuses[new] == :persisted
    assert session_state(c.identity).diffs[new] != nil
    type(b, new, "<p>B after the save</p>")
    stay(b)
    save_read(b)
    save_write(b)

    await(fn -> Map.new(texts(c.identity))[new] == "<p>B after the save</p>" end)
    assert block_count(new) == 1
    [row] = Enum.filter(rows(c.identity), &(&1.block.uid == new))
    assert length(row.block.refs) == 1
  end

  # The same with a save that closes the editor (field ops). B's ops on the
  # new block, replayed onto the saved rows, name its ref by uid; the next
  # keystroke names it by id, and B's save must not insert a second, nameless
  # ref.
  test "typing in a new block while another editor saves and closes, then saving, keeps one ref", c do
    a = open(c.conn, c.identity)
    b = open(c.other_conn, c.identity)
    new = added_block(a, b, c)

    type(b, new, "<p>B first</p>")
    await(fn -> shown_text(a, new) == "<p>B first</p>" end)

    save_read(a)
    type(b, new, "<p>B typed during A's save</p>")
    # the keystroke reaches the session before A's save writes
    await(fn -> inspect(session_state(c.identity).diffs[new]) =~ "during A's save" end)
    save_write(a)

    # B's form has the saved rows' ids: its next keystroke names the ref by
    # id, where the replayed one named it by uid
    await(fn ->
      ref_id =
        b |> render() |> form_params("#entry_block_form-#{new}") |> get_in(["entry_block", "block", "refs", "0", "id"])

      ref_id not in [nil, ""]
    end)

    type(b, new, "<p>B after the save</p>")
    save_read(b)
    save_write(b)
    await(fn -> Map.new(texts(c.identity))[new] == "<p>B after the save</p>" end)

    [row] = Enum.filter(rows(c.identity), &(&1.block.uid == new))
    assert length(row.block.refs) == 1
  end

  test "an editor who types in a new block during their own save, then saves again, keeps it all", c do
    a = open(c.conn, c.identity)
    stay(a)
    insert_block(a, c, 0)
    await(fn -> new_uid(a, c.uids) != nil end)
    new = new_uid(a, c.uids)

    type(a, new, "<p>first</p>")
    save_read(a)
    type(a, new, "<p>typed while saving</p>")
    save_write(a)
    await(fn -> session_state(c.identity).statuses[new] == :persisted end)

    stay(a)
    save_read(a)
    save_write(a)
    await(fn -> Map.new(texts(c.identity))[new] == "<p>typed while saving</p>" end)
    assert Process.alive?(a.pid)
    assert block_count(new) == 1
  end

  # The deleted block's snapshot predates the save that gave it its rows. Put
  # back as it was then, the next save would insert it again, and be refused.
  test "undoing a delete made while a save ran brings the saved block back, not a new one", c do
    a = open(c.conn, c.identity)
    insert_block(a, c, 0)
    await(fn -> new_uid(a, c.uids) != nil end)
    new = new_uid(a, c.uids)
    type(a, new, "<p>saved</p>")
    stay(a)
    save_read(a)

    Phoenix.LiveView.send_update(a.pid, BlockField, id: @block_field, event: "delete_block", uid: new)
    a |> element("[data-testid=block-bin] .block-bin-undo") |> render_click()
    await_selector(a, "#entry_block_form-#{new}")
    save_write(a)
    await(fn -> shows_saved?(a, new) end)
    assert session_state(c.identity).statuses[new] == :persisted

    type(a, new, "<p>after the undo</p>")
    stay(a)
    save_read(a)
    save_write(a)
    await(fn -> Map.new(texts(c.identity))[new] == "<p>after the undo</p>" end)
    assert block_count(new) == 1
  end

  # Applying a recovery copy must not replace the whole field and wipe the
  # other editor's unsaved work.
  test "applying a recovery copy keeps another editor's unsaved work", c do
    [first, second | _] = c.uids
    a = open(c.conn, c.identity)
    b = open(c.other_conn, c.identity)
    type(b, second, "<p>B, unsaved</p>")
    await(fn -> shown_text(a, second) == "<p>B, unsaved</p>" end)

    # A's recovery copy changes the first block.
    originals = rows(c.identity)

    changesets =
      Enum.map(originals, fn row ->
        params =
          if row.block.uid == first do
            %{
              "block" => %{
                "id" => row.block.id,
                "refs" => [
                  %{
                    "id" => hd(row.block.refs).id,
                    "data" => %{"type" => "text", "data" => %{"text" => "<p>From the copy</p>"}}
                  }
                ]
              }
            }
          else
            %{}
          end

        Page.Blocks.changeset(row, params, c.user.id, true)
      end)

    Phoenix.LiveView.send_update(a.pid, BlockField,
      id: @block_field,
      event: "restore_draft",
      changesets: changesets,
      entry_blocks: originals
    )

    await(fn -> shown_text(a, first) == "<p>From the copy</p>" end)
    await(fn -> shown_text(b, first) == "<p>From the copy</p>" end)
    assert shown_text(a, second) == "<p>B, unsaved</p>"
    assert shown_text(b, second) == "<p>B, unsaved</p>"
    state = session_state(c.identity)
    assert state.diffs[second] != nil and state.diffs[first] != nil
  end

  # Unsaved work on a block another writer deleted comes back as a new block,
  # rather than being announced as "kept in your recovery copy", which it
  # would not be.
  test "a block someone else deletes comes back, as new, for the editor with unsaved work in it", c do
    [_first, second | _] = c.uids
    b = open(c.other_conn, c.identity)
    type(b, second, "<p>B's unsaved work</p>")

    {:ok, proposal} = Proposals.propose([%DeleteBlock{target: {Page, c.identity.id}, block_uid: second}], c.user)
    {:ok, _} = Proposals.approve(proposal.id, proposal.version, c.user)
    {:ok, _} = Proposals.apply(proposal.id, proposal.version, c.user)

    kept = second <> "-kept"
    await(fn -> session_state(c.identity).statuses[kept] == :inserted end)
    await(fn -> shown_text(b, kept) == "<p>B's unsaved work</p>" end)

    stay(b)
    save_read(b)
    save_write(b)
    await(fn -> Map.new(texts(c.identity))[kept] == "<p>B's unsaved work</p>" end)
    refute Map.has_key?(Map.new(texts(c.identity)), second)
    assert length(rows(c.identity)) == 3
  end

  # An editor coming back to a session that moved onto other rows reads its
  # rows again before it builds the copy of a removed block it worked in.
  # Built over the new rows, which lack the block, the copy would lose what
  # the editor had not changed in it (its ref's name).
  test "a block removed while the session was away comes back whole for the editor with unsaved work in it", c do
    [_first, second | _] = c.uids
    [ref] = c.identity |> rows() |> Enum.find(&(&1.block.uid == second)) |> then(& &1.block.refs)
    b = open(c.other_conn, c.identity)
    type(b, second, "<p>B's unsaved work</p>")
    await(fn -> session_state(c.identity).diffs[second] not in [nil, %{}] end)

    # B handles the session's exit late: the block goes, and a fresh editor
    # seeds the new session from the rows without it, first.
    :sys.suspend(b.pid)
    old = session_pid(c.identity)
    Process.exit(old, :kill)
    await(fn -> session_pid(c.identity) != old end)

    {:ok, proposal} = Proposals.propose([%DeleteBlock{target: {Page, c.identity.id}, block_uid: second}], c.user)
    {:ok, _} = Proposals.approve(proposal.id, proposal.version, c.user)
    {:ok, _} = Proposals.apply(proposal.id, proposal.version, c.user)

    _a = open(c.conn, c.identity)
    :sys.resume(b.pid)

    kept = second <> "-kept"
    await(fn -> session_state(c.identity).statuses[kept] == :inserted end)
    await(fn -> shown_text(b, kept) == "<p>B's unsaved work</p>" end)
    assert [%{"name" => name}] = session_state(c.identity).diffs[kept]["block"]["refs"]
    assert name == ref.name
  end

  # A ref added to a block in the database, as a save the session never
  # heard of would: the block's rows change, its structure does not.
  defp add_ref_row(page, uid) do
    row = page |> rows() |> Enum.find(&(&1.block.uid == uid))

    Repo.insert!(%Brando.Content.Ref{
      block_id: row.block.id,
      name: "extra",
      uid: Brando.Utils.generate_uid(),
      sequence: 1,
      data: %Brando.Villain.Blocks.TextBlock{data: %Brando.Villain.Blocks.TextBlock.Data{text: "<p>Extra</p>"}}
    })
  end

  defp shown_refs(view, uid) do
    view
    |> render()
    |> Brando.LiveCase.form_params("#entry_block_form-#{uid}")
    |> get_in(["entry_block", "block", "refs"])
    |> Map.new()
    |> map_size()
  end

  # A joiner with newer rows moves the session onto them. Taken as a plain
  # join, comparing blocks alone, the others would keep showing (and later
  # seed and save) the rows without the new one.
  test "editors read the rows again when a joiner moves the session onto newer rows", c do
    [first | _] = c.uids
    a = open(c.conn, c.identity)
    assert shown_refs(a, first) == 1

    add_ref_row(c.identity, first)
    _c = open(c.other_conn, c.identity)

    await(fn -> shown_refs(a, first) == 2 end)
  end

  # An editor that comes back with older rows reads them again, and shows its
  # blocks' forms from those, not from the rows it had first.
  test "an editor that rejoins with older rows shows the rows it read again", c do
    [first | _] = c.uids
    a = open(c.conn, c.identity)
    b = open(c.other_conn, c.identity)
    assert shown_refs(b, first) == 1

    hold(b)
    kill_session(c.identity)
    # A comes back first and seeds the new session with the rows it has
    await_joined(a, c.identity)

    add_ref_row(c.identity, first)
    _c = open(c.conn, c.identity)
    await(fn -> shown_refs(a, first) == 2 end)

    release(b)
    await_joined(b, c.identity)
    await(fn -> shown_refs(b, first) == 2 end)
  end

  # A row saved while a late rejoiner was away must not be deleted, nor may
  # the rejoiner keep showing (and seed the next session with) the rows it
  # had loaded. Through two editors' block fields, as production rejoins.
  test "a late rejoiner keeps its row change and shows the row saved while it was away", c do
    %{page: page, uid: uid} = rows_page!(c.me)
    a = open(c.conn, page)
    b = open(c.other_conn, page)
    [first, second] = shown_rows(b, uid, "table_rows")
    cell = ["entry_block", "block", "table_rows", "0", "vars", "0", "value"]

    # B changes a cell; the session dies before it confirms the change
    hold_session(page)
    set(b, uid, cell, "B's cell")
    hold(b)
    kill_session(page)
    await_joined(a, page)

    # A, back first, adds a row and saves while B is away
    a |> element("#block-#{uid} [data-testid=add-table-row]") |> render_click()
    stay(a)
    save_read(a)
    save_write(a)
    await(fn -> page |> rows() |> hd() |> Map.get(:block) |> Map.get(:table_rows) |> length() == 3 end)

    release(b)
    await_joined(b, page)
    await(fn -> length(shown_rows(b, uid, "table_rows")) == 3 end)
    assert [^first, ^second, _added] = shown_rows(b, uid, "table_rows")

    stay(a)
    save_read(a)
    save_write(a)

    await(fn ->
      cells = page |> rows() |> hd() |> Map.get(:block) |> Map.get(:table_rows) |> Enum.map(&hd(&1.vars).value)
      length(cells) == 3 and hd(cells) == "B's cell"
    end)
  end

  # The session that saw the save has the names of the block's rows. One that
  # an editor without unsaved work started after it does not.
  test "a late rejoiner keeps the row saved while it was away in a session started since", c do
    %{page: page, uid: uid} = rows_page!(c.me)
    a = open(c.conn, page)
    b = open(c.other_conn, page)

    hold_session(page)
    set(b, uid, ["entry_block", "block", "table_rows", "0", "vars", "0", "value"], "B's cell")
    hold(b)
    kill_session(page)
    await_joined(a, page)

    a |> element("#block-#{uid} [data-testid=add-table-row]") |> render_click()
    stay(a)
    save_read(a)
    save_write(a)
    idle(a)
    assert [first, second, added] = saved = shown_rows(a, uid, "table_rows")
    refute added == ""
    kill_session(page)
    await_joined(a, page)

    release(b)
    await_joined(b, page)
    await(fn -> shown_rows(b, uid, "table_rows") == saved end)

    stay(b)
    save_read(b)
    save_write(b)
    [%{block: %{table_rows: rows}}] = rows(page)

    assert for(row <- Enum.sort_by(rows, & &1.sequence), do: {to_string(row.id), hd(row.vars).value}) ==
             [{first, "B's cell"}, {second, "Second"}, {added, nil}]
  end

  # Two editors held the same new block when the session died. The one who
  # came back second had changed it (its op never reached the session):
  # the session keeps the first's version, and the second's comes back as
  # a copy beside it.
  test "a new block both editors held comes back as a copy for the one whose version the session did not keep", c do
    a = open(c.conn, c.identity)
    b = open(c.other_conn, c.identity)
    uid = added_block(a, b, c)

    hold_session(c.identity)
    # a footnote marker in the text names a block of the copied subtree
    type(b, uid, ~s(<p>B's version<sup data-footnote-uid="#{uid}">1</sup></p>))
    hold(b)
    kill_session(c.identity)
    # A comes back first and seeds the new session with its version
    await_joined(a, c.identity)
    refute session_state(c.identity).statuses[uid <> "-kept"]
    release(b)
    await_joined(b, c.identity)

    kept = uid <> "-kept"
    await(fn -> session_state(c.identity).statuses[kept] == :inserted end)
    state = session_state(c.identity)
    assert Enum.find_index(state.order, &(&1 == kept)) == Enum.find_index(state.order, &(&1 == uid)) + 1
    copied? = fn view -> (shown_text(view, kept) || "") =~ ~r/version<sup data-footnote-uid="#{kept}">/ end
    await(fn -> copied?.(b) end)
    await(fn -> copied?.(a) end)
    refute shown_text(a, uid) =~ "B's version"
    refute state.diffs[kept]["block"]["sync_uid"] == uid
  end

  # Copies placed by positions read before any went in would land before the
  # second original.
  test "copies of two new blocks each come right after their own", c do
    a = open(c.conn, c.identity)
    b = open(c.other_conn, c.identity)
    first = added_block(a, b, c)
    second = added_block(a, b, %{c | uids: [first | c.uids]})

    old = session_pid(c.identity)
    :sys.suspend(old)
    type(b, first, "<p>B's first</p>")
    type(b, second, "<p>B's second</p>")
    :sys.suspend(b.pid)
    Process.exit(old, :kill)
    # A comes back first and seeds the new session with its versions
    await(fn -> session_pid(c.identity) not in [nil, old] end)
    refute session_state(c.identity).statuses[first <> "-kept"]
    :sys.resume(b.pid)

    await(fn -> Enum.all?([first, second], &(session_state(c.identity).statuses[&1 <> "-kept"] == :inserted)) end)
    order = session_state(c.identity).order

    for uid <- [first, second] do
      assert Enum.find_index(order, &(&1 == uid <> "-kept")) == Enum.find_index(order, &(&1 == uid)) + 1
    end
  end

  # The editor who never changed the block, coming back after the one who
  # did, is not given a copy of the older version.
  test "a new block is not copied for the editor who did not change it", c do
    a = open(c.conn, c.identity)
    b = open(c.other_conn, c.identity)
    uid = added_block(a, b, c)

    old = session_pid(c.identity)
    :sys.suspend(old)
    type(b, uid, "<p>B's version</p>")
    :sys.suspend(a.pid)
    Process.exit(old, :kill)
    # B comes back first, with its change
    await(fn -> session_pid(c.identity) not in [nil, old] end)
    await(fn -> shown_text(b, uid) == "<p>B's version</p>" end)
    :sys.resume(a.pid)

    await(fn -> shown_text(a, uid) == "<p>B's version</p>" end)
    refute Map.has_key?(session_state(c.identity).statuses, uid <> "-kept")
  end

  # The same, when the editor finds itself behind and the session gone at
  # once: it asks for the session's state, gets no answer, and joins again.
  test "a new block is not copied for the editor who did not change it, after a failed resync", c do
    a = open(c.conn, c.identity)
    b = open(c.other_conn, c.identity)
    uid = added_block(a, b, c)
    {:ok, %{epoch: epoch, rev: rev}} = EditSession.fetch(session_pid(c.identity), :blocks)

    old = session_pid(c.identity)
    :sys.suspend(old)
    type(b, uid, "<p>B's version</p>")
    :sys.suspend(a.pid)
    # an op A missed: it will ask the session for its state
    gap = %{kind: :op, epoch: epoch, rev: rev + 2, op: {:delete, "nothing"}, origin: {self(), 1}}
    send(a.pid, {:edit_session, :blocks, gap})
    Process.exit(old, :kill)
    await(fn -> session_pid(c.identity) not in [nil, old] end)
    await(fn -> shown_text(b, uid) == "<p>B's version</p>" end)
    :sys.resume(a.pid)

    await(fn -> shown_text(a, uid) == "<p>B's version</p>" end)
    refute Map.has_key?(session_state(c.identity).statuses, uid <> "-kept")
  end

  test "a new block both editors held in the same version is not copied when one rejoins", c do
    a = open(c.conn, c.identity)
    b = open(c.other_conn, c.identity)
    uid = added_block(a, b, c)
    type(b, uid, "<p>Seen by both</p>")
    await(fn -> shown_text(a, uid) == "<p>Seen by both</p>" end)

    old = session_pid(c.identity)
    :sys.suspend(b.pid)
    Process.exit(old, :kill)
    await(fn -> session_pid(c.identity) not in [nil, old] end)
    :sys.resume(b.pid)

    await(fn ->
      MapSet.size(
        EditSession.whereis(EditSession.ref(Page, c.identity.id, c.identity.language))
        |> :sys.get_state()
        |> Map.get(:clients)
        |> Map.keys()
        |> MapSet.new()
      ) == 2
    end)

    refute Map.has_key?(session_state(c.identity).statuses, uid <> "-kept")
    assert shown_text(b, uid) == "<p>Seen by both</p>"
  end

  # The block comes back after its rescue (the proposal is undone) while the
  # first copy stays, and work in it is then removed again (#3055). The first
  # copy must not settle the second rescue, or nothing is inserted and the new
  # work is lost.
  test "a block removed again while its first copy is still there comes back as a second copy", c do
    [_first, second | _] = c.uids
    b = open(c.other_conn, c.identity)
    type(b, second, "<p>First work</p>")

    {:ok, proposal} = Proposals.propose([%DeleteBlock{target: {Page, c.identity.id}, block_uid: second}], c.user)
    {:ok, _} = Proposals.approve(proposal.id, proposal.version, c.user)
    {:ok, _} = Proposals.apply(proposal.id, proposal.version, c.user)
    await(fn -> shown_text(b, second <> "-kept") == "<p>First work</p>" end)

    {:ok, _} = Proposals.undo(proposal.id, c.user)
    await(fn -> Ops.known?(session_state(c.identity), second) end)
    # The session has the block back before B's replica renders it.
    await(fn -> render(b) =~ ~s(id="entry_block_form-#{second}") end)
    type(b, second, "<p>Second work</p>")

    {:ok, again} = Proposals.propose([%DeleteBlock{target: {Page, c.identity.id}, block_uid: second}], c.user)
    {:ok, _} = Proposals.approve(again.id, again.version, c.user)
    {:ok, _} = Proposals.apply(again.id, again.version, c.user)

    await(fn -> shown_text(b, second <> "-kept-2") == "<p>Second work</p>" end)
    assert shown_text(b, second <> "-kept") == "<p>First work</p>"
  end

  # A change to a block another editor has just deleted is rejected by the
  # session, and the editor who made it is told.
  test "a change to a block another editor just deleted is reported to its author", c do
    [_first, second | _] = c.uids
    a = open(c.conn, c.identity)
    b = open(c.other_conn, c.identity)
    Brando.endpoint().subscribe("user:#{c.other.id}")
    session = EditSession.whereis(EditSession.ref(Page, c.identity.id, c.identity.language))

    # Both changes reach the session before it applies either: A's delete
    # first, then B's typing in the block B still shows.
    :sys.suspend(session)
    Phoenix.LiveView.send_update(a.pid, BlockField, id: @block_field, event: "delete_block", uid: second)
    render(a)
    type(b, second, "<p>Too late</p>")
    :sys.resume(session)

    assert_receive %Phoenix.Socket.Broadcast{event: "toast"}
    await(fn -> not (render(b) =~ ~s(data-block-uid="#{second}")) end)
  end

  # A container with a child added in it, removed by an outside write. The
  # child must not be brought back on its own first, then registered as the
  # existing child of the container brought back after it, which would
  # overwrite its content and leave the container without it. Renaming the
  # `"uid"`s in the params leaves those inside ref data alone.
  test "a removed container with a new child comes back whole, its refs' data untouched", c do
    c = Brando.ProposalFixtures.multi_context(c)
    b = open(c.other_conn, c.work)

    Phoenix.LiveView.send_update(b.pid, BrandoAdmin.Components.Form.BlockField,
      id: "page_form-blocks-blocks",
      event: "insert_block",
      parent_uid: c.multi_uid,
      sequence: 3,
      module_id: c.project_module.id,
      type: :module_entry
    )

    await(fn -> length(session_state(c.work).child_order[c.multi_uid] || []) == 4 end)
    [child] = session_state(c.work).child_order[c.multi_uid] -- c.child_uids
    refs = session_state(c.work).diffs[child]["refs"]

    {:ok, proposal} = Proposals.propose([%DeleteBlock{target: {Page, c.work.id}, block_uid: c.multi_uid}], c.user)
    {:ok, _} = Proposals.approve(proposal.id, proposal.version, c.user)
    {:ok, _} = Proposals.apply(proposal.id, proposal.version, c.user)

    kept = c.multi_uid <> "-kept"
    await(fn -> session_state(c.work).statuses[kept] == :inserted end)
    state = session_state(c.work)

    # one block back, the container, holding its children and the new one
    assert state.order -- [c.intro_uid] == [kept]
    assert state.child_order[kept] == Enum.map(c.child_uids ++ [child], &(&1 <> "-kept"))
    kept_child = state.diffs[child <> "-kept"]
    assert kept_child["module_id"] == c.project_module.id
    # the refs are new rows (their uids are unique), with the same data
    texts = &Enum.map(&1, fn ref -> {ref["name"], get_in(ref, ["data", "data", "text"])} end)
    assert texts.(kept_child["refs"]) == texts.(refs)
    assert Enum.all?(kept_child["refs"], &(&1["uid"] not in Enum.map(refs, fn ref -> ref["uid"] end)))
  end

  # Activating a revision from one's own drawer, with unsaved work in a block
  # the revision lacks. The write comes from the editor's own process, which
  # must still be asked to bring the work back, or it is lost without a word.
  test "work in a block an activated revision lacks comes back for the editor who activated it", c do
    entry = Page |> Repo.get!(c.identity.id) |> Repo.preload(Brando.Blueprint.preloads_for(Page))
    {:ok, _} = Brando.Revisions.create_revision(entry, c.user)
    revision = revisions(c.identity)

    # a block the revision does not have, saved, then changed and not saved
    a = open(c.conn, c.identity)
    stay(a)
    insert_block(a, c, 0)
    await(fn -> new_uid(a, c.uids) != nil end)
    new = new_uid(a, c.uids)
    save_read(a)
    save_write(a)
    await(fn -> block_count(new) == 1 and session_state(c.identity).statuses[new] == :persisted end)
    type(a, new, "<p>Unsaved, in a block the revision lacks</p>")
    await(fn -> session_state(c.identity).diffs[new] not in [nil, %{}] end)

    Brando.endpoint().subscribe("user:#{c.me.id}")
    drawer = cid_of(a, "#page_form-revisions-drawer-tab-activity")
    a |> with_target(drawer) |> render_hook("activate_revision", %{"value" => revision})

    kept = new <> "-kept"
    await(fn -> session_state(c.identity).statuses[kept] == :inserted end, 300)
    assert_receive %Phoenix.Socket.Broadcast{event: "toast"}
  end

  # Two editors' work in two children of one removed container. Were each to
  # bring back its own copy of the container under one uid, the session would
  # turn the second away and one editor's work would be lost.
  test "work two editors had in two children of a removed container comes back in one copy", c do
    c = Brando.ProposalFixtures.multi_context(c)
    [x, y | _] = c.child_uids
    a = open(c.conn, c.work)
    b = open(c.other_conn, c.work)
    Brando.endpoint().subscribe("user:#{c.me.id}")
    Brando.endpoint().subscribe("user:#{c.other.id}")

    set_child(a, x, ["child_block", "refs", "0", "data", "data", "text"], "<p>A's child work</p>")
    set_child(b, y, ["child_block", "refs", "0", "data", "data", "text"], "<p>B's child work</p>")
    await(fn -> session_state(c.work).diffs[x] != nil and session_state(c.work).diffs[y] != nil end)
    delete_outside(c, c.multi_uid)

    shell = c.multi_uid <> "-kept"
    await(fn -> session_state(c.work).statuses[shell] == :inserted end)
    state = session_state(c.work)
    assert state.order == [c.intro_uid, shell]
    assert state.child_order[shell] == [x <> "-kept", y <> "-kept"]
    assert kept_text(state, x <> "-kept") == "<p>A's child work</p>"
    assert kept_text(state, y <> "-kept") == "<p>B's child work</p>"

    # each of them is told their work is back
    assert_receive %Phoenix.Socket.Broadcast{topic: "user:" <> a_id, event: "toast"}
    assert_receive %Phoenix.Socket.Broadcast{topic: "user:" <> b_id, event: "toast"}
    assert Enum.sort([a_id, b_id]) == Enum.sort([to_string(c.me.id), to_string(c.other.id)])
  end

  # The editor whose unsaved work a removed block held has left. An editor
  # still here brings it back, and every editor still here is told.
  test "work an editor who has left had in a removed block comes back, and the others hear of it", c do
    [_first, second | _] = c.uids
    a = open(c.conn, c.identity)
    b = open(c.other_conn, c.identity)
    type(b, second, "<p>B's work, B gone</p>")
    await(fn -> shown_text(a, second) == "<p>B's work, B gone</p>" end)
    kill_live(b)

    Brando.endpoint().subscribe("user:#{c.me.id}")
    {:ok, proposal} = Proposals.propose([%DeleteBlock{target: {Page, c.identity.id}, block_uid: second}], c.user)
    {:ok, _} = Proposals.approve(proposal.id, proposal.version, c.user)
    {:ok, _} = Proposals.apply(proposal.id, proposal.version, c.user)

    kept = second <> "-kept"
    await(fn -> session_state(c.identity).statuses[kept] == :inserted end)
    await(fn -> shown_text(a, kept) == "<p>B's work, B gone</p>" end)
    assert_receive %Phoenix.Socket.Broadcast{event: "toast"}

    # A's page put it back, and it is still B's work alone, offered to B
    assert authors(c.identity, kept) == [c.other.id]
    ref = EditSession.ref_for(c.identity)
    assert %{["blocks", "blocks", ^kept] => %{"inserted" => _}} = stored(ref, c.other)
    assert stored(ref, c.me) == %{}
  end

  # Two editors in one block that another write removes: one of them brings
  # it back, not both.
  test "a removed block two editors worked in comes back once", c do
    [_first, second | _] = c.uids
    a = open(c.conn, c.identity)
    b = open(c.other_conn, c.identity)
    type(a, second, "<p>A</p>")
    await(fn -> shown_text(b, second) == "<p>A</p>" end)
    type(b, second, "<p>A and B</p>")
    await(fn -> shown_text(a, second) == "<p>A and B</p>" end)

    {:ok, proposal} = Proposals.propose([%DeleteBlock{target: {Page, c.identity.id}, block_uid: second}], c.user)
    {:ok, _} = Proposals.approve(proposal.id, proposal.version, c.user)
    {:ok, _} = Proposals.apply(proposal.id, proposal.version, c.user)

    await(fn -> session_state(c.identity).statuses[second <> "-kept"] == :inserted end)
    # both editors have handled the removal, and the session their inserts
    idle(a)
    idle(b)
    :sys.get_state(session_pid(c.identity))
    assert length(session_state(c.identity).order) == 3
  end

  # A child with unsaved work, removed by another write, goes back where it
  # was, not as a root block of its own: that would be a multi module's entry
  # outside its module.
  describe "a removed child with unsaved work" do
    setup c do
      c = Brando.ProposalFixtures.multi_context(c)
      [alpha | _] = c.child_uids
      b = open(c.other_conn, c.work)
      set_child(b, alpha, ["child_block", "refs", "0", "data", "data", "text"], "<p>Alpha, by B</p>")
      await(fn -> inspect(session_state(c.work).diffs[alpha]) =~ "Alpha, by B" end)
      Map.merge(c, %{alpha: alpha, b: b})
    end

    defp delete_outside(c, uid) do
      {:ok, proposal} = Proposals.propose([%DeleteBlock{target: {Page, c.work.id}, block_uid: uid}], c.user)
      {:ok, _} = Proposals.approve(proposal.id, proposal.version, c.user)
      {:ok, _} = Proposals.apply(proposal.id, proposal.version, c.user)
    end

    defp kept_text(state, uid),
      do: get_in(state.diffs, [uid, "refs"]) |> Enum.find(&(&1["name"] == "info")) |> get_in(["data", "data", "text"])

    test "comes back under its parent, when the parent is still there", c do
      delete_outside(c, c.alpha)
      kept = c.alpha <> "-kept"
      await(fn -> session_state(c.work).statuses[kept] == :inserted end)

      state = session_state(c.work)
      assert state.parents[kept] == c.multi_uid
      assert state.child_order[c.multi_uid] == tl(c.child_uids) ++ [kept]
      refute kept in state.order
      assert kept_text(state, kept) == "<p>Alpha, by B</p>"

      stay(c.b)
      save_read(c.b)
      save_write(c.b)

      # a container with its children: give a loaded test run time
      await(
        fn ->
          c.work |> rows() |> Enum.find(&(&1.block.uid == c.multi_uid)) |> then(&(length(&1.block.children) == 3))
        end,
        500
      )
    end

    test "comes back inside its removed parent, kept around it alone, when the parent went too", c do
      delete_outside(c, c.multi_uid)
      kept = c.alpha <> "-kept"
      shell = c.multi_uid <> "-kept"
      await(fn -> session_state(c.work).statuses[kept] == :inserted end)

      state = session_state(c.work)
      assert state.order == [c.intro_uid, shell]
      assert state.child_order[shell] == [kept]
      assert kept_text(state, kept) == "<p>Alpha, by B</p>"
    end
  end

  # An Assistant proposal applied between a save collecting its blocks and
  # writing them. The rebase gives the form the new rows and the save's blocks
  # lack the new one; the write must not delete it.
  test "an outside write between a save's collect and its write keeps its new block", c do
    [first | _] = c.uids
    a = open(c.conn, c.identity)
    stay(a)
    type(a, first, "<p>A's edit</p>")
    save_read(a)

    op = %InsertBlock{
      target: {Page, c.identity.id},
      module: c.case_module.id,
      placement: {:after, first},
      values: %{heading: "From the assistant"}
    }

    {:ok, proposal} = Proposals.propose([op], c.user)
    {:ok, _} = Proposals.approve(proposal.id, proposal.version, c.user)
    {:ok, _} = Proposals.apply(proposal.id, proposal.version, c.user)
    inserted = c.identity |> rows() |> Enum.at(1)
    await(fn -> render(a) =~ ~s(data-block-uid="#{inserted.block.uid}") end)

    # the write the first submit asked for collects the blocks again first
    save_read(a)
    save_write(a)

    await(fn ->
      row = c.identity |> rows() |> Enum.find(&(&1.block.uid == first))
      hd(row.block.refs).data.data.text == "<p>A's edit</p>"
    end)

    assert Enum.any?(rows(c.identity), &(&1.block.uid == inserted.block.uid))
    assert length(rows(c.identity)) == 4
  end

  for timing <- [:before, :during] do
    test "a ref and a variable an outside write adds to a block stay when an edit in it was made #{timing} it", c do
      module =
        Brando.ProposalFixtures.module!(c.me, "Quote", "{% ref refs.body %}{{ name }}",
          refs: [Brando.ProposalFixtures.ref("body", %{type: "text", data: %{text: "Body"}})],
          vars: [%{type: "string", key: "name", label: "Name", value: "Name"}]
        )

      page = Factory.insert(:page, creator: c.me, title: "Quoted", uri: "quoted")
      block = Brando.Test.insert_block(page, module, user: c.me)
      a = open(c.conn, page)
      name = ~w(entry_block block vars 0 value)

      write = fn ->
        [%{block: %{refs: [ref], vars: [var]}}] = rows(page)
        extra = [id: nil, uid: Brando.Utils.generate_uid(), name: "extra", sequence: 1]
        Repo.insert!(ref |> struct!(extra) |> Ecto.put_meta(state: :built))
        Repo.insert!(var |> struct!(id: nil, key: "extra", sequence: 1) |> Ecto.put_meta(state: :built))
        EditSession.sync_saved(page)
      end

      if unquote(timing) == :before do
        type(a, block.uid, "<p>A's body</p>")
        set(a, block.uid, name, "A's name")
        write.()
      else
        params = a |> render() |> form_params("#entry_block_form-#{block.uid}")
        cid = cid_of(a, "#entry_block_form-#{block.uid}")

        queue_events(a, fn push ->
          Enum.reduce([{text_path(), "<p>A's body</p>"}, {name, "A's name"}], params, fn {path, value}, params ->
            params = put_in(params, path, value)
            push.(cid, "form", "validate_block", Plug.Conn.Query.encode(Map.put(params, "_target", path)))
            params
          end)

          write.()
        end)
      end

      await(fn -> a |> shown_rows(block.uid, "refs") |> length() == 2 end)
      stay(a)
      save_read(a)
      save_write(a)

      assert [%{block: %{refs: refs, vars: vars}}] = rows(page)
      assert Enum.map(refs, &{&1.name, &1.data.data.text}) == [{"body", "<p>A's body</p>"}, {"extra", "Body"}]
      assert Enum.map(vars, &{&1.key, &1.value}) == [{"name", "A's name"}, {"extra", "Name"}]
    end
  end

  # Undoing a proposal restores a revision inside a transaction. Syncing the
  # open editors at once would send them rows that were not committed and,
  # rolled back, never existed.
  test "an outside write reaches open editors only once its transaction commits", c do
    _b = open(c.other_conn, c.identity)
    ref = EditSession.ref_for(c.identity)
    Phoenix.PubSub.subscribe(Brando.pubsub(), ref.topic)
    page = Repo.get!(Page, c.identity.id)

    {:error, :rolled_back} =
      Brando.Repo.transaction(fn ->
        EditSession.sync_saved(page)
        Brando.Repo.rollback(:rolled_back)
      end)

    # the session has handled everything sent to it, and broadcast what it would
    :sys.get_state(EditSession.whereis(ref))
    refute_received {:edit_session, _, %{kind: :rebase}}

    {:ok, :committed} =
      Brando.Repo.transaction(fn ->
        EditSession.sync_saved(page)
        :sys.get_state(EditSession.whereis(ref))
        refute_received {:edit_session, _, %{kind: :rebase}}
        :committed
      end)

    assert_receive {:edit_session, _, %{kind: :rebase}}
  end

  # Field ops: A backspaces in one field while B types in another field of
  # the same block. A's edit must not be taken for an echo of the form before
  # B's change, and dropped.
  test "a backspace right after another editor typed elsewhere in the block is kept", c do
    [first | _] = c.uids
    desc = ["entry_block", "block", "description"]
    a = open(c.conn, c.identity)
    b = open(c.other_conn, c.identity)

    set = fn view, path, value ->
      selector = "#entry_block_form-#{first}"
      params = view |> render() |> form_params(selector) |> put_in(path, value) |> Map.put("_target", path)
      view |> element(selector) |> render_change(params)
    end

    shown = fn view, path -> view |> render() |> form_params("#entry_block_form-#{first}") |> get_in(path) end

    set.(a, desc, "abc")
    await(fn -> shown.(b, desc) == "abc" end)
    set.(b, text_path(), "<p>B typing</p>")
    await(fn -> shown.(a, text_path()) == "<p>B typing</p>" end)
    set.(a, desc, "abcd")
    set.(a, desc, "abc")

    await(fn -> get_in(session_state(c.identity).diffs, [first, "block", "description"]) == "abc" end)
    await(fn -> shown.(b, desc) == "abc" end)
    assert shown.(a, text_path()) == "<p>B typing</p>"
  end

  # A sets the field B has just changed back to A's old value; it must not be
  # taken for an echo of the form before B's change.
  test "setting a field back right after another editor changed it is kept", c do
    [first | _] = c.uids
    desc = ["entry_block", "block", "description"]
    a = open(c.conn, c.identity)
    b = open(c.other_conn, c.identity)

    set = fn view, value ->
      selector = "#entry_block_form-#{first}"
      params = view |> render() |> form_params(selector) |> put_in(desc, value) |> Map.put("_target", desc)
      view |> element(selector) |> render_change(params)
    end

    shown = fn view -> view |> render() |> form_params("#entry_block_form-#{first}") |> get_in(desc) end

    set.(a, "abc")
    await(fn -> shown.(b) == "abc" end)
    set.(b, "abcB")
    # A's form shows B's change: setting it back is a change, not a no-op
    await(fn -> shown.(a) == "abcB" end)
    set.(a, "abc")

    await(fn -> get_in(session_state(c.identity).diffs, [first, "block", "description"]) == "abc" end)
    await(fn -> shown.(b) == "abc" end)
  end

  # A toggle set back, or a backspace to the text from
  # before, within a second of another editor's change to the same field.
  for {name, path, theirs, mine} <- [
        {"a toggle set back", ["entry_block", "block", "active"], "false", "true"},
        {"a backspace to the text before", ["entry_block", "block", "refs", "0", "data", "data", "text"], "<p>B's</p>",
         "<p>Identity 0</p>"}
      ] do
    test "#{name} right after another editor changed the field is kept", c do
      [first | _] = c.uids
      path = unquote(path)
      a = open(c.conn, c.identity)
      b = open(c.other_conn, c.identity)
      selector = "#entry_block_form-#{first}"

      set = fn view, value ->
        params = view |> render() |> form_params(selector) |> put_in(path, value) |> Map.put("_target", path)
        view |> element(selector) |> render_change(params)
      end

      shown = fn view -> view |> render() |> form_params(selector) |> get_in(path) end
      before = shown.(a)

      set.(b, unquote(theirs))
      await(fn -> shown.(a) == unquote(theirs) end)
      set.(a, unquote(mine))
      assert unquote(mine) == before

      await(fn -> shown.(b) == unquote(mine) end)
    end
  end

  # Activating a revision outside the drawer (a scheduled activation) writes
  # the entry, and the open editors are told.
  test "activating a revision moves open editors onto it, keeping their unsaved work", c do
    [first, second | _] = c.uids
    entry = Page |> Repo.get!(c.identity.id) |> Repo.preload(Brando.Blueprint.preloads_for(Page))
    {:ok, _} = Brando.Revisions.create_revision(entry, c.user)

    # The entry is changed and saved after the revision was taken…
    a = open(c.conn, c.identity)
    stay(a)
    type(a, first, "<p>Saved by A</p>")
    save_read(a)
    save_write(a)
    await(fn -> Map.new(texts(c.identity))[first] == "<p>Saved by A</p>" end)

    # …B has unsaved work in another block when the revision comes back.
    b = open(c.other_conn, c.identity)
    assert shown_text(b, first) == "<p>Saved by A</p>"
    type(b, second, "<p>B, unsaved</p>")

    {:ok, _} = Brando.Revisions.set_entry_to_revision(Page, c.identity.id, 0, c.user)

    await(fn -> shown_text(b, first) == "<p>Identity 0</p>" end)
    assert shown_text(b, second) == "<p>B, unsaved</p>"
  end

  # Were loading a revision as a working copy to make the revision's rows the
  # form's data, the form would hold no changes and Save would write nothing:
  # the editor would show the revision restored while the database kept what
  # it had.
  describe "saving a revision loaded as a working copy" do
    defp work_rows(page) do
      Page
      |> Repo.get!(page.id)
      |> Repo.preload([entry_blocks: [block: [:refs, :vars, children: [:refs, :vars]]]], force: true)
      |> Map.get(:entry_blocks)
      |> Enum.sort_by(& &1.sequence)
    end

    defp content(page) do
      page = Repo.get!(Page, page.id)

      blocks =
        Enum.map(work_rows(page), fn %{block: block} ->
          %{
            module_id: block.module_id,
            refs: block.refs |> Enum.map(&{&1.name, get_in(&1.data.data, [Access.key(:text)])}) |> Enum.sort(),
            children:
              Enum.map(block.children, fn child ->
                {child.refs |> Enum.map(&{&1.name, get_in(&1.data.data, [Access.key(:text)])}) |> Enum.sort(),
                 Enum.map(child.vars, &{&1.key, &1.value})}
              end)
          }
        end)

      vars = Brando.Content.Var |> where([v], v.page_id == ^page.id) |> Repo.all() |> Enum.map(&{&1.key, &1.value})
      {page.title, vars, blocks}
    end

    defp set_child(view, uid, path, value) do
      selector = "#child_block_form-#{uid}"
      params = view |> render() |> form_params(selector) |> put_in(path, value) |> Map.put("_target", path)
      view |> element(selector) |> render_change(params)
    end

    test "writes the revision's fields, blocks and nested refs and vars", c do
      c = Brando.ProposalFixtures.multi_context(c)
      [alpha | _] = c.child_uids

      var =
        Repo.insert!(%Brando.Content.Var{
          type: :string,
          key: "subtitle",
          label: "Subtitle",
          value: "As in the revision",
          page_id: c.work.id,
          sequence: 0
        })

      entry = Page |> Repo.get!(c.work.id) |> Repo.preload(Brando.Blueprint.preloads_for(Page))
      {:ok, _} = Brando.Revisions.create_revision(entry, c.user)
      revision = revisions(c.work)
      before = content(c.work)

      # the entry moves on: fields (one an entry var), a nested ref and var,
      # a block removed and one added
      var |> Ecto.Changeset.change(value: "Moved on") |> Repo.update!()
      a = open(c.conn, c.work)
      stay(a)

      a
      |> form("#page_form_form")
      |> render_change(%{"page" => %{"title" => "Moved on"}, "_target" => ["page", "title"]})

      set_child(a, alpha, ["child_block", "refs", "0", "data", "data", "text"], "<p>Alpha, moved on</p>")
      set_child(a, alpha, ["child_block", "vars", "0", "value"], "50")
      Phoenix.LiveView.send_update(a.pid, BlockField, id: @block_field, event: "delete_block", uid: c.intro_uid)
      insert_block(a, c, 1)
      await(fn -> length(session_state(c.work).order) == 2 and c.intro_uid not in session_state(c.work).order end)
      save_read(a)
      save_write(a)
      await(fn -> content(c.work) != before and elem(content(c.work), 0) == "Moved on" end)
      moved_on = content(c.work)
      assert moved_on != before

      # the revision, loaded and saved
      drawer = cid_of(a, "#page_form-revisions-drawer-tab-activity")
      a |> with_target(drawer) |> render_hook("select_revision", %{"revision" => revision})
      title = fn -> a |> render() |> form_params("#page_form_form") |> get_in(["page", "title"]) end
      await(fn -> title.() == "Work" end)
      # the editor says it has unsaved changes
      assert render(a) =~ ~r/draft-save-state" data-state="dirty"/

      stay(a)
      save_read(a)
      save_write(a)

      await(fn -> content(c.work) == before end)
      assert Process.alive?(a.pid)
    end
  end
end

defmodule BrandoAdmin.EditSessionSavesTest.GracePeriodTest do
  # Not async: it sets the edit session's grace period in the application
  # environment, which every session reads. It also holds the test that counts
  # a view's Block updates: every module save broadcasts on the node's
  # "brando:modules" topic, and each open form updates its blocks for it, so a
  # test saving a module beside it would add to the count.
  use Brando.LiveCase, async: false

  import Brando.EditSessionEditors
  import Brando.EditSessionRejoin

  import BrandoAdmin.EditSessionSavesTest,
    only: [form_cid: 1, idle: 1, open: 2, revisions: 1, save_read: 1, save_write: 1, session_state: 1, stay: 1, texts: 1]

  alias Brando.EditSession
  alias Brando.Pages.Page

  setup {BrandoAdmin.EditSessionSavesTest, :two_editors}

  # Refreshing a root for another editor's change leaves its seed form alone;
  # rewriting it would re-render the field and update the block a second time.
  test "another editor's change updates only the block it changed", c do
    [first | _] = c.uids
    a = open(c.conn, c.identity)
    b = open(c.other_conn, c.identity)
    test = self()
    handler = "block-updates-#{System.unique_integer()}"
    a_pid = a.pid

    :telemetry.attach(
      handler,
      [:phoenix, :live_component, :update, :stop],
      fn _event, _measurements, %{component: component, assigns_sockets: assigns_sockets}, _ ->
        if self() == a_pid and component == BrandoAdmin.Components.Form.Block,
          do: send(test, {:block_updates, Enum.map(assigns_sockets, fn {_, socket} -> socket.assigns[:uid] end)})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    type(b, first, "<p>One block changes</p>")
    await(fn -> shown_text(a, first) == "<p>One block changes</p>" end)
    idle(a)

    updated = collect_block_updates([])
    # Once: the replaced form. Writing the root's seed form as well re-rendered
    # the block a second time, through the field.
    assert updated == [first]
  end

  defp collect_block_updates(acc) do
    receive do
      {:block_updates, uids} -> collect_block_updates(acc ++ uids)
    after
      0 -> acc
    end
  end

  # The revisions drawer's preview loads a revision as an unsaved working
  # copy, replacing the editor's unsaved changes. Those must not stay in the
  # edit session as unsaved work, or a replica would rejoin with them when the
  # session stopped, or the session, still running for others, would carry
  # them back over the revision when it was activated or saved.
  describe "a revision loaded as a working copy" do
    setup c do
      previous = Application.get_env(:brando, EditSession, [])
      on_exit(fn -> Application.put_env(:brando, EditSession, previous) end)

      [first, second | _] = c.uids
      Map.merge(c, %{first: first, second: second})
    end

    # Revision: the working copy, stored from the editor's unsaved state.
    # Then an edit the preview discards, and the preview.
    defp load_working_copy(a, c) do
      drawer = cid_of(a, "#page_form-revisions-drawer-tab-activity")
      type(a, c.first, "<p>Working-copy block</p>")
      a |> with_target(form_cid(a)) |> render_hook("store_revision", %{})
      await(fn -> revisions(c.identity) != nil end)
      revision = revisions(c.identity)

      type(a, c.first, "<p>Discard this block</p>")
      a |> with_target(drawer) |> render_hook("select_revision", %{"revision" => revision})
      await(fn -> shown_text(a, c.first) == "<p>Working-copy block</p>" end)
      {drawer, revision}
    end

    # the block fields mount again from the written entry, and join the
    # entry's edit session
    defp await_remount(a, c) do
      await_joined(a, c.identity)
      await(fn -> shown_text(a, c.first) == "<p>Working-copy block</p>" end)
    end

    for grace <- [0, 30_000] do
      test "activating it keeps the working copy, not the edits it replaced (grace #{grace} ms)", c do
        Application.put_env(:brando, EditSession, grace_period: unquote(grace))
        a = open(c.conn, c.identity)
        # The session's server, which no test owns, took the grace period set here
        session = EditSession.whereis(EditSession.ref(Page, c.identity.id, c.identity.language))
        assert :sys.get_state(session).grace_ms == unquote(grace)
        {drawer, revision} = load_working_copy(a, c)

        a |> with_target(drawer) |> render_hook("activate_revision", %{"value" => revision})
        await(fn -> Map.new(texts(c.identity))[c.first] == "<p>Working-copy block</p>" end)
        await_remount(a, c)

        assert shown_text(a, c.first) == "<p>Working-copy block</p>"
        refute inspect(session_state(c.identity).diffs) =~ "Discard this block"
      end
    end

    # Page obfuscates `uri` in the trash; a revision from before has the real one.
    test "of an entry in the trash, it keeps the address the trash gave it", c do
      {:ok, revision} = Brando.Revisions.create_revision(Repo.get!(Page, c.identity.id), c.me, false)
      {:ok, trashed} = Brando.Repo.soft_delete(Repo.get!(Page, c.identity.id))
      assert trashed.uri =~ "$$$"

      a = open(c.conn, trashed)
      drawer = cid_of(a, "#page_form-revisions-drawer-tab-activity")
      a |> with_target(drawer) |> render_hook("select_revision", %{"revision" => revision.revision})
      settle(a)

      [uri] = a |> render() |> Floki.parse_document!() |> Floki.attribute(~s(#page_form_form [name$="[uri]"]), "value")
      assert uri == trashed.uri
    end

    # Saving a revision loaded as a working copy writes it (5ff186252): the
    # revision is unsaved changes to the entry as it is now. Were it to become
    # the form's data, the save would write nothing. This was a browser test
    # in e2e/playwright/tests/pages/revisions.spec.js.
    test "saving it after the entry moved on writes the revision's title and block", c do
      a = open(c.conn, c.identity)
      title = fn text -> a |> form("#page_form_form", %{"page" => %{"title" => text}}) |> render_change() end
      saved_title = fn -> Repo.get!(Page, c.identity.id).title end

      title.("Revision kept")
      type(a, c.first, "<p>Revision block</p>")
      a |> with_target(form_cid(a)) |> render_hook("store_revision", %{})
      await(fn -> revisions(c.identity) != nil end)
      revision = revisions(c.identity)

      title.("Moved on")
      type(a, c.first, "<p>Moved-on block</p>")
      stay(a)
      save_read(a)
      save_write(a)
      await(fn -> saved_title.() == "Moved on" end)
      await(fn -> Map.new(texts(c.identity))[c.first] == "<p>Moved-on block</p>" end)
      await(fn -> shows_saved?(a, c.first) end)

      drawer = cid_of(a, "#page_form-revisions-drawer-tab-activity")
      a |> with_target(drawer) |> render_hook("select_revision", %{"revision" => revision})
      await(fn -> shown_text(a, c.first) == "<p>Revision block</p>" end)
      assert render(a) =~ ~r/draft-save-state" data-state="dirty"/

      stay(a)
      save_read(a)
      save_write(a)
      await(fn -> saved_title.() == "Revision kept" end)
      await(fn -> Map.new(texts(c.identity))[c.first] == "<p>Revision block</p>" end)
    end

    test "saving it writes the working copy, and another editor's later work stays", c do
      Application.put_env(:brando, EditSession, grace_period: 30_000)
      a = open(c.conn, c.identity)
      b = open(c.other_conn, c.identity)
      load_working_copy(a, c)
      assert render(a) =~ ~r/draft-save-state" data-state="dirty"/

      type(b, c.second, "<p>B, after the preview</p>")
      await(fn -> inspect(session_state(c.identity).diffs) =~ "B, after the preview" end)

      stay(a)
      save_read(a)
      save_write(a)
      await(fn -> Map.new(texts(c.identity))[c.first] == "<p>Working-copy block</p>" end)
      await_remount(a, c)

      await(fn -> shown_text(b, c.first) == "<p>Working-copy block</p>" end)
      assert shown_text(b, c.second) == "<p>B, after the preview</p>"
      assert shown_text(a, c.first) == "<p>Working-copy block</p>"
      refute inspect(session_state(c.identity).diffs) =~ "Discard this block"
    end

    test "another editor's work after the preview loaded is kept when it is activated", c do
      Application.put_env(:brando, EditSession, grace_period: 30_000)
      a = open(c.conn, c.identity)
      b = open(c.other_conn, c.identity)
      {drawer, revision} = load_working_copy(a, c)

      type(b, c.second, "<p>B, after the preview</p>")
      await(fn -> inspect(session_state(c.identity).diffs) =~ "B, after the preview" end)

      a |> with_target(drawer) |> render_hook("activate_revision", %{"value" => revision})
      await(fn -> Map.new(texts(c.identity))[c.first] == "<p>Working-copy block</p>" end)
      await_remount(a, c)

      await(fn -> shown_text(b, c.first) == "<p>Working-copy block</p>" end)
      assert shown_text(b, c.second) == "<p>B, after the preview</p>"
      assert shown_text(a, c.first) == "<p>Working-copy block</p>"
      await(fn -> shown_text(a, c.second) == "<p>B, after the preview</p>" end)
    end

    # Activating takes the block field out of the form and renders it again
    # a moment later. LiveView keeps a component rendered again before the
    # client has confirmed it gone, with its state. Here the client (the
    # test's proxy) is held from the moment the form resets until the block
    # field has been rendered again, so it comes back as it was.
    test "activating it rejoins the session when the block field comes back before it was gone", c do
      Application.put_env(:brando, EditSession, grace_period: 30_000)
      a = open(c.conn, c.identity)
      b = open(c.other_conn, c.identity)
      {drawer, revision} = load_working_copy(a, c)
      type(b, c.second, "<p>B, after the preview</p>")
      await(fn -> inspect(session_state(c.identity).diffs) =~ "B, after the preview" end)

      {_ref, _topic, proxy} = a.proxy
      hold_client_at_reset(a, proxy)

      activation =
        Task.async(fn -> a |> with_target(drawer) |> render_hook("activate_revision", %{"value" => revision}) end)

      try do
        await(fn ->
          form = form_assigns(a)
          form.working_copy == nil and form.block_map != []
        end)
      after
        :sys.resume(proxy)
      end

      Task.await(activation)
      await_remount(a, c)
      await(fn -> shown_text(b, c.first) == "<p>Working-copy block</p>" end)
      await(fn -> shown_text(a, c.second) == "<p>B, after the preview</p>" end)

      # The working copy's module versions went with it: a save from here
      # writes the rows' own
      assert Enum.all?(block_field_assigns(a), &(Map.get(&1, :restored_blocks, %{}) == %{}))
    end

    # Suspend `proxy` in the LiveView as its form takes the hard reset, so
    # the client sees nothing of the reset until it is resumed.
    defp hold_client_at_reset(view, proxy) do
      id = {__MODULE__, :hold_client, make_ref()}
      lv = view.pid

      :telemetry.attach(
        id,
        [:phoenix, :live_component, :update, :start],
        fn _event, _measure, meta, _config ->
          reset? =
            self() == lv and meta.component == BrandoAdmin.Components.Form and
              Enum.any?(meta.assigns_sockets, fn {assigns, _} -> assigns[:action] == :update_entry_hard_reset end)

          if reset? do
            :telemetry.detach(id)
            :sys.suspend(proxy)
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
    end

    defp block_field_assigns(view) do
      {components, _, _} = :sys.get_state(view.pid).components

      for {_cid, {BrandoAdmin.Components.Form.BlockField, _id, assigns, _private, _prints}} <- components,
          do: assigns
    end

    defp form_assigns(view) do
      {components, _, _} = :sys.get_state(view.pid).components

      Enum.find_value(components, fn
        {_cid, {BrandoAdmin.Components.Form, _id, assigns, _private, _prints}} -> assigns
        _ -> nil
      end)
    end
  end
end
