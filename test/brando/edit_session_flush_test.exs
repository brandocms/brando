defmodule Brando.EditSession.FlushTest do
  # The session writing its editors' work, with the real store: when it writes,
  # what it says about it, and what happens when it, its node or the database
  # goes away. What an edit is stored as has tests of its own
  # (Brando.EditSession.RecoveryTest, BlockField.RecoveryTest).
  use Brando.ConnCase, async: true

  @moduletag :capture_log

  import Brando.Test.EditSessionFlushes, only: [stored: 2, stored_edits: 1]

  alias Brando.Content.Block
  alias Brando.Drafts
  alias Brando.Drafts.RecoveryDraft
  alias Brando.EditSession
  alias Brando.Factory
  alias Brando.Pages.Page
  alias Brando.Test.QueryPause
  alias BrandoAdmin.Components.Form.BlockField
  alias BrandoAdmin.Components.Form.BlockField.Ops

  setup do
    alice = Factory.insert(:random_user)
    page = Factory.insert(:page, creator: alice)
    %{alice: alice, bob: Factory.insert(:random_user), page: page, ref: EditSession.ref_for(page)}
  end

  defp header(page),
    do: %{scope: "public", entry_type: to_string(Page), entry_id: page.id, creation_id: nil, content_id: nil}

  defp join(page, user, opts) do
    opts = [user_id: user.id, form: :default, recovery: Map.merge(%{header: header(page)}, Map.new(opts))]
    {:ok, pid, _epoch, _values} = EditSession.join_text(EditSession.ref_for(page), opts)
    pid
  end

  # An editor in a process of their own, who does what they are told
  defp editor(page, user, opts \\ []) do
    test = self()

    editor =
      spawn_link(fn ->
        Process.put(:"$callers", [test])
        send(test, {:joined, self(), join(page, user, opts)})
        obey(test)
      end)

    assert_receive {:joined, ^editor, session}
    {editor, session}
  end

  defp obey(test) do
    receive do
      {:run, fun} ->
        send(test, {:ran, self(), fun.()})
        obey(test)

      {:edit_text, _, {:recovery, event}} ->
        send(test, {:told, self(), event})
        obey(test)

      {:edit_text, _, _} ->
        obey(test)

      :leave ->
        :ok
    end
  end

  defp run(editor, fun) do
    send(editor, {:run, fun})
    assert_receive {:ran, ^editor, result}
    result
  end

  defp type(session, key, value, opts \\ []) do
    edit = %{key: key, value: value, initial: opts[:initial], source: :input, identity: opts[:identity]}
    {:ok, changes} = EditSession.text(session, {:fields, [edit]})
    changes
  end

  defp drafts(user), do: Repo.all(from d in RecoveryDraft, where: d.owner_id == ^user.id, order_by: d.id)

  test "each account's work is stored in a draft of its own", %{page: page, ref: ref, alice: alice, bob: bob} do
    {ann, session} = editor(page, alice)
    {ben, ^session} = editor(page, bob)
    run(ann, fn -> type(session, :title, "Alice") end)
    run(ben, fn -> type(session, :uri, "bob") end)

    assert stored(ref, alice) == %{["title"] => %{"title" => "Alice"}}
    assert stored(ref, bob) == %{["uri"] => %{"uri" => "bob"}}
    assert [%{entry_id: id, form_name: "default", status: :open}] = drafts(alice)
    assert id == page.id
  end

  test "a page hears that its push is stored after the write has committed, and not before", ctx do
    %{page: page, alice: alice} = ctx
    {ann, session} = editor(page, alice)
    pause = QueryPause.pause(Repo, "entry_recovery_edits")

    run(ann, fn ->
      type(session, :title, "New")
      EditSession.received(session, 1)
    end)

    writer = QueryPause.await(pause)
    refute_receive {:told, ^ann, _}
    QueryPause.resume(pause, writer)
    assert_receive {:told, ^ann, %{status: :stored, number: 1}}
    assert stored_edits(alice) == %{["title"] => %{"title" => "New"}}
  end

  test "a write has with it what it writes, and not the session's entry", %{page: page, ref: ref, alice: alice} do
    {ann, session} = editor(page, alice)
    base = Ops.new(for n <- 1..5_000, do: "block-#{n}")
    run(ann, fn -> EditSession.join(ref, :blocks, {base, base}, user_id: alice.id, form: :default) end)
    pause = QueryPause.pause(Repo, "entry_recovery_edits")
    run(ann, fn -> type(session, :title, "New") end)
    writer = QueryPause.await(pause)
    {:memory, memory} = Process.info(writer, :memory)
    assert memory < :erlang.external_size(base)
    QueryPause.resume(pause, writer)
    assert stored(ref, alice) == %{["title"] => %{"title" => "New"}}
  end

  test "a push that changed nothing is stored at once", %{page: page, alice: alice} do
    {ann, session} = editor(page, alice)
    run(ann, fn -> EditSession.received(session, 4) end)
    assert_receive {:told, ^ann, %{status: :stored, number: 4}}
    assert drafts(alice) == []
  end

  # A push to a component is told of a message later
  test "a push that is told of after the next one takes nothing back", %{page: page, alice: alice} do
    {ann, session} = editor(page, alice)

    run(ann, fn ->
      EditSession.received(session, 6)
      EditSession.received(session, 5)
    end)

    assert_receive {:told, ^ann, %{status: :stored, number: 6}}
  end

  test "what is typed while a write is under way is written next, and the page hears of each by its number", ctx do
    %{page: page, ref: ref, alice: alice} = ctx
    {ann, session} = editor(page, alice)
    pause = QueryPause.pause(Repo, "entry_recovery_edits")

    push = fn number, title ->
      run(ann, fn ->
        type(session, :title, title)
        EditSession.received(session, number)
      end)
    end

    # Held up by this write, the session has all of a push when it comes to it
    run(ann, fn -> type(session, :uri, "a") end)
    writer = QueryPause.await(pause)
    push.(1, "A")
    writer = QueryPause.next(pause, writer)
    push.(2, "AB")
    push.(3, "ABC")
    QueryPause.resume(pause, writer)

    assert_receive {:told, ^ann, %{number: 1}}
    assert_receive {:told, ^ann, %{number: 3}}
    refute_received {:told, ^ann, %{number: 2}}
    assert stored(ref, alice) == %{["title"] => %{"title" => "ABC"}, ["uri"] => %{"uri" => "a"}}
  end

  test "nobody hears that all is stored while more of theirs has come, which the database may not hold", ctx do
    %{page: page, alice: alice} = ctx
    {ann, session} = editor(page, alice)
    pause = QueryPause.pause(Repo, "entry_recovery_edits")
    run(ann, fn -> type(session, :title, "Alice") end)
    writer = QueryPause.await(pause)
    run(ann, fn -> type(session, :uri, "Bad" <> <<0>>) end)
    QueryPause.resume(pause, writer)

    assert_receive {:told, ^ann, %{status: :failed}}
    refute_received {:told, ^ann, %{status: :stored}}
    assert stored_edits(alice) == %{["title"] => %{"title" => "Alice"}}
  end

  test "a saved edit is emptied, its draft closed, and the next edit starts another", ctx do
    %{page: page, ref: ref, alice: alice} = ctx
    {ann, session} = editor(page, alice)
    run(ann, fn -> type(session, :title, "New", initial: page.title) end)
    assert %{["title"] => _} = stored(ref, alice)

    saved = Repo.update!(Ecto.Changeset.change(page, title: "New"))
    run(ann, fn -> EditSession.sync_saved(saved) end)
    assert stored(ref, alice) == %{}
    assert [%{status: :settled}] = drafts(alice)

    run(ann, fn -> type(session, :title, "Newer", initial: "New") end)
    assert stored(ref, alice) == %{["title"] => %{"title" => "Newer"}}
    assert [closed, open] = alice |> drafts() |> Enum.sort_by(& &1.status, :desc)
    assert closed.next_id == open.id
  end

  # Whoever has clicked in the block goes on in what it has now. In the text from before,
  # one keystroke of theirs would put that back.
  for {entry, over?} <- [{"an entry", false}, {"a translation", true}],
      {write, copy?} <- [{"a write", false}, {"a copy", true}] do
    @tag over?: over?, copy?: copy?
    test "#{write} over #{entry} replaces the text that is shared in a block", ctx do
      %{page: page, ref: ref, alice: alice} = ctx
      {ann, session} = editor(page, alice)
      block = Repo.insert!(%Block{uid: "b", type: :module, description: "Before"})
      Repo.insert!(struct!(Page.Blocks, entry_id: page.id, block_id: block.id, sequence: 0))
      base = Ops.from_entry_blocks(EditSession.saved_rows(Page, page.id).blocks)
      over = if ctx.over?, do: {nil, base}
      run(ann, fn -> EditSession.join(ref, :blocks, {base, base}, user_id: alice.id, form: :default, over: over) end)
      key = {:block, :blocks, "b", ["description"]}
      bind = fn value -> run(ann, fn -> EditSession.text(session, {:bind, key, :plain, value}) end) end
      assert {:ok, %{value: "Before", name: name}} = bind.("Before")

      Repo.update!(Ecto.Changeset.change(block, description: "After"))
      copy = if ctx.copy?, do: {EditSession.copy_ref(page, alice.id, Ecto.UUID.generate()), &Function.identity/1}
      run(ann, fn -> EditSession.sync_saved(page, copy) end)
      assert {:ok, %{value: "After", name: other}} = bind.("After")
      refute other == name
    end
  end

  test "typing goes on into another draft when somebody closed or took the one it went to", ctx do
    %{page: page, alice: alice} = ctx

    for close <- [&Drafts.discard/1, &Drafts.take(&1, Ecto.UUID.generate())] do
      {ann, session} = editor(page, alice)
      run(ann, fn -> for {key, value} <- [title: "Before", uri: "before"], do: type(session, key, value) end)
      :ok = EditSession.flush(session)
      id = run(ann, fn -> EditSession.draft(session) end).id
      [draft] = Enum.filter(Drafts.offers(Drafts.identity(Page, page.id, alice.id)).drafts, &(&1.id == id))
      close.(draft)

      run(ann, fn ->
        type(session, :title, "After")
        EditSession.received(session, 2)
      end)

      assert_receive {:told, ^ann, %{status: :stored, number: 2}}
      %{id: next} = run(ann, fn -> EditSession.draft(session) end)
      assert next != id
      now = for edit <- Repo.preload(Repo.get(RecoveryDraft, next), :edits).edits, do: {edit.address, edit.value}
      assert now == [{["title"], %{"title" => "After"}}]

      monitor = Process.monitor(session)
      send(ann, :leave)
      assert_receive {:DOWN, ^monitor, _, _, :normal}
    end
  end

  test "a node that stops stores what is unwritten also when the draft was closed elsewhere", ctx do
    %{page: page, ref: ref, alice: alice} = ctx
    {ann, session} = editor(page, alice)
    run(ann, fn -> type(session, :title, "Before") end)
    stored(ref, alice)
    [draft] = Drafts.offers(Drafts.identity(Page, page.id, alice.id)).drafts
    Drafts.discard(draft)

    :sys.replace_state(session, &put_in(&1.recovery.started_at, System.monotonic_time(:millisecond) + 60_000))
    run(ann, fn -> type(session, :title, "After") end)
    :ok = DynamicSupervisor.terminate_child(EditSession.Supervisor, session)
    assert stored_edits(alice) == %{["title"] => %{"title" => "After"}}
  end

  test "the last editor's work is stored before the session stops", %{page: page, alice: alice} do
    {ann, session} = editor(page, alice)
    monitor = Process.monitor(session)
    pause = QueryPause.pause(Repo, "entry_recovery_edits")
    run(ann, fn -> type(session, :title, "New") end)
    writer = QueryPause.await(pause)
    run(ann, fn -> type(session, :title, "Newest") end)
    send(ann, :leave)
    refute_receive {:DOWN, ^monitor, _, _, _}

    QueryPause.resume(pause, writer)
    assert_receive {:DOWN, ^monitor, _, _, :normal}
    assert stored_edits(alice) == %{["title"] => %{"title" => "Newest"}}
  end

  test "a node that stops waits for the write under way, and stores the rest", %{page: page, alice: alice} do
    {ann, session} = editor(page, alice)
    pause = QueryPause.pause(Repo, "entry_recovery_edits")
    run(ann, fn -> type(session, :title, "New") end)
    writer = QueryPause.await(pause)
    run(ann, fn -> type(session, :uri, "later") end)

    stopping = Task.async(fn -> DynamicSupervisor.terminate_child(EditSession.Supervisor, session) end)
    refute Task.yield(stopping, 50)
    QueryPause.resume(pause, writer)
    assert :ok = Task.await(stopping)
    assert stored_edits(alice) == %{["title"] => %{"title" => "New"}, ["uri"] => %{"uri" => "later"}}
  end

  test "a write the database refuses is told, and made again", %{page: page, ref: ref, alice: alice} do
    {ann, session} = editor(page, alice)
    # PostgreSQL can't keep a null character in a jsonb value
    run(ann, fn -> type(session, :title, "Bad" <> <<0>>) end)
    assert_receive {:told, ^ann, %{status: :failed}}
    assert EditSession.flush(session) == :error
    assert stored_edits(alice) == %{}

    run(ann, fn -> type(session, :title, "Good") end)
    assert stored(ref, alice) == %{["title"] => %{"title" => "Good"}}
  end

  test "what one account can't store leaves another's stored", %{page: page, alice: alice, bob: bob} do
    {ann, session} = editor(page, alice)
    {ben, ^session} = editor(page, bob)

    run(ben, fn ->
      type(session, :uri, "bob")
      EditSession.received(session, 1)
    end)

    run(ann, fn ->
      type(session, :title, "Bad" <> <<0>>)
      EditSession.received(session, 1)
    end)

    assert_receive {:told, ^ann, %{status: :failed}}
    assert_receive {:told, ^ben, %{status: :stored}}
    refute_receive {:told, ^ann, %{status: :stored}}
    assert stored_edits(bob) == %{["uri"] => %{"uri" => "bob"}}
  end

  test "a value the database can't hold leaves the rest of its editor's work stored, and the session stops", ctx do
    %{page: page, alice: alice} = ctx
    {ann, session} = editor(page, alice)
    monitor = Process.monitor(session)

    run(ann, fn ->
      type(session, :uri, "fine")
      type(session, :title, "Bad" <> <<0>>)
    end)

    assert_receive {:told, ^ann, %{status: :failed}}
    assert EditSession.flush(session) == :error
    assert stored_edits(alice) == %{["uri"] => %{"uri" => "fine"}}

    # Nobody is there to change it
    send(ann, :leave)
    assert_receive {:DOWN, ^monitor, _, _, :normal}
  end

  test "an account whose write failed waits by itself, and others are stored meanwhile", ctx do
    %{page: page, ref: ref, alice: alice, bob: bob} = ctx
    {ann, session} = editor(page, alice)
    {ben, ^session} = editor(page, bob)
    pause = QueryPause.pause(Repo, "entry_recovery_edits")

    run(ann, fn ->
      type(session, :title, "Alice")
      EditSession.received(session, 1)
    end)

    writer = QueryPause.await(pause)

    # As when the database goes away under the write
    %{recovery: %{job: %{task: %{ref: write}}}} = :sys.get_state(session)
    send(session, {write, :failed})
    assert_receive {:told, ^ann, %{status: :failed}}
    QueryPause.resume(pause, writer)
    later = &Map.new(&1, fn {whose, delay} -> {whose, %{delay | until: delay.until + 60_000}} end)
    :sys.replace_state(session, &update_in(&1.recovery.delays, later))

    run(ben, fn ->
      type(session, :uri, "bob")
      EditSession.received(session, 1)
    end)

    assert_receive {:told, ^ben, %{status: :stored, number: 1}}
    refute_received {:told, ^ann, %{status: :stored}}
    assert stored_edits(bob) == %{["uri"] => %{"uri" => "bob"}}

    # What is asked for is tried at once
    assert stored(ref, alice) == %{["title"] => %{"title" => "Alice"}}
    assert_receive {:told, ^ann, %{status: :stored, number: 1}}
  end

  test "a session whose account has nothing left to write after a failure rests", ctx do
    %{page: page, ref: ref, alice: alice} = ctx
    {ann, session} = editor(page, alice)

    run(ann, fn ->
      base = Ops.new([])
      {:ok, _} = EditSession.join(ref, :blocks, {base, base}, user_id: alice.id, form: :default)
    end)

    pause = QueryPause.pause(Repo, "entry_recovery_edits")
    insert = &{:insert, "n", 0, %{"block" => %{"uid" => "n", "type" => "module", "refs" => &1}}}
    run(ann, fn -> EditSession.submit(session, :blocks, insert.([]), 1) end)
    writer = QueryPause.await(pause)
    %{recovery: %{job: %{task: %{ref: write}}}} = :sys.get_state(session)
    :sys.suspend(session)
    send(session, {write, :failed})
    # By the time it is tried again its copy can't be made
    run(ann, fn ->
      EditSession.submit(session, :blocks, {:delete, "n"}, 2)
      EditSession.submit(session, :blocks, insert.([%{"name" => "body"} | "not a row"]), 3)
    end)

    :sys.resume(session)
    assert EditSession.flush(session) == :error
    monitor = Process.monitor(writer)
    QueryPause.resume(pause, writer)
    assert_receive {:DOWN, ^monitor, _, _, _}
    assert %{recovery: %{timer: nil, delays: delays}} = :sys.get_state(session)
    assert delays == %{}
  end

  test "work on an entry that is gone is refused for good, and the session stops", %{page: page, alice: alice} do
    {ann, session} = editor(page, alice)
    monitor = Process.monitor(session)
    Repo.delete!(page)

    run(ann, fn ->
      type(session, :title, "New")
      EditSession.received(session, 1)
    end)

    assert_receive {:told, ^ann, %{status: :refused, reason: :entry_deleted}}
    refute_receive {:told, ^ann, %{status: :stored}}
    assert EditSession.flush(session) == :error
    assert drafts(alice) == []
    send(ann, :leave)
    assert_receive {:DOWN, ^monitor, _, _, :normal}
  end

  test "a session that replaces one that died goes on from its drafts, everyone's", ctx do
    %{page: page, ref: ref, alice: alice, bob: bob} = ctx
    {ann, session} = editor(page, alice)
    {ben, ^session} = editor(page, bob)
    run(ann, fn -> type(session, :title, "Alice") end)
    run(ben, fn -> type(session, :uri, "bob") end)
    assert %{["title"] => _} = stored(ref, alice)
    %{writer: writer, id: first} = run(ann, fn -> EditSession.draft(session) end)
    held = EditSession.text(session, :operations)

    monitor = Process.monitor(session)
    Process.exit(session, :kill)
    assert_receive {:DOWN, ^monitor, _, _, _}

    # Alice's form is back first, and holds what Bob had typed too
    opts = [user_id: alice.id, form: :default, held: held, recovery: %{header: header(page), before: writer}]
    {:ok, pid, _, _} = EditSession.join_text(ref, opts)
    assert stored(ref, alice) == %{["title"] => %{"title" => "Alice"}}
    assert stored(ref, bob) == %{["uri"] => %{"uri" => "bob"}}

    assert %{status: :moved, next_id: next} = Repo.get(RecoveryDraft, first)
    assert %{id: ^next} = EditSession.draft(pid)
    assert Enum.count(drafts(bob), &(&1.status == :open)) == 1
  end

  test "a form that only shows the entry leaves the drafts of a session that died to who has their work", ctx do
    %{page: page, ref: ref, alice: alice, bob: bob} = ctx
    {ben, session} = editor(page, bob)
    run(ben, fn -> type(session, :uri, "bob") end)
    stored(ref, bob)
    %{writer: writer, id: id} = run(ben, fn -> EditSession.draft(session) end)
    held = EditSession.text(session, :operations)
    monitor = Process.monitor(session)
    Process.exit(session, :kill)
    assert_receive {:DOWN, ^monitor, _, _, _}

    {ann, _session} = editor(page, alice)
    opts = [form: :default, recovery: %{header: header(page), before: writer}]

    run(ann, fn ->
      {:ok, pid, _, _} = EditSession.join_text(ref, [user_id: alice.id, read_only: true] ++ opts)
      :ok = EditSession.flush(pid)
    end)

    assert [%{id: ^id, status: :open, writer: ^writer}] = drafts(bob)

    # Bob's own form has it
    {:ok, _, _, _} = EditSession.join_text(ref, [user_id: bob.id, held: held] ++ opts)
    assert stored(ref, bob) == %{["uri"] => %{"uri" => "bob"}}
    assert %{status: :moved} = Repo.get(RecoveryDraft, id)
  end

  # The entry's session goes on from a new entry's while that one still has
  # something to write, which the form took along
  test "a session whose work another went on with starts no draft of its own for it", ctx do
    %{page: page, ref: ref, alice: alice} = ctx
    {ann, session} = editor(page, alice)
    run(ann, fn -> type(session, :title, "Alice") end)
    stored(ref, alice)
    %{writer: writer} = run(ann, fn -> EditSession.draft(session) end)
    held = EditSession.text(session, :operations)

    opts = [user_id: alice.id, form: :default, held: held, recovery: %{header: header(page), before: writer}]
    {:ok, next, _, _} = EditSession.join_text(EditSession.ref(Page, "next-#{page.id}"), opts)
    :ok = EditSession.flush(next)
    run(ann, fn -> type(session, :uri, "taken along") end)
    EditSession.flush(session)

    assert [%{id: id}] = alice |> drafts() |> Enum.filter(&(&1.status == :open))
    assert id == EditSession.draft(next).id
    assert stored_edits(alice) == %{["title"] => %{"title" => "Alice"}}
  end

  test "work the new session doesn't have stays on offer in the old draft", ctx do
    %{page: page, ref: ref, alice: alice} = ctx
    {ann, session} = editor(page, alice)

    run(ann, fn ->
      type(session, :title, "Alice")
      type(session, :uri, "lost")
    end)

    assert %{["title"] => _, ["uri"] => _} = stored(ref, alice)
    %{writer: writer, id: first} = run(ann, fn -> EditSession.draft(session) end)
    held = session |> EditSession.text(:operations) |> Map.take([:title])
    monitor = Process.monitor(session)
    Process.exit(session, :kill)
    assert_receive {:DOWN, ^monitor, _, _, _}

    opts = [user_id: alice.id, form: :default, held: held, recovery: %{header: header(page), before: writer}]
    {:ok, pid, _, _} = EditSession.join_text(ref, opts)
    :ok = EditSession.flush(pid)
    held = EditSession.draft(pid).id

    assert [%{id: ^first, edits: [%{address: ["uri"], value: %{"uri" => "lost"}}]}] =
             Drafts.offers(Drafts.identity(Page, page.id, alice.id), held: held).drafts
  end

  test "what a save went through with as the session died is let go when its editor's form is back", ctx do
    %{page: page, ref: ref, alice: alice, bob: bob} = ctx
    {ann, session} = editor(page, alice)
    {ben, ^session} = editor(page, bob)
    run(ann, fn -> type(session, :title, "Alice") end)
    run(ben, fn -> type(session, :uri, "bob") end)
    stored(ref, alice)
    writer = run(ann, fn -> EditSession.draft(session) end).writer
    flushes = run(ann, fn -> EditSession.collected(session, [:title, :uri], []) end)
    changeset = page |> Ecto.Changeset.change(title: "Alice", uri: "bob") |> Drafts.collect(flushes)
    page = Repo.update!(changeset)

    monitor = Process.monitor(session)
    Process.exit(session, :kill)
    assert_receive {:DOWN, ^monitor, _, _, _}

    # Alice's form has nothing left. Bob's isn't back, and might have
    {:ok, pid, _, _} =
      EditSession.join_text(ref, user_id: alice.id, form: :default, recovery: %{header: header(page), before: writer})

    :ok = EditSession.flush(pid)
    assert stored(ref, alice) == %{}
    assert stored(ref, bob) == %{["uri"] => %{"uri" => "bob"}}
  end

  test "a form hears when the edits it restored have left the draft they came from", ctx do
    %{page: page, ref: ref, alice: alice} = ctx
    {ann, session} = editor(page, alice)
    run(ann, fn -> for {key, value} <- [title: "Alice", uri: "alice"], do: type(session, key, value) end)
    stored(ref, alice)
    monitor = Process.monitor(session)
    send(ann, :leave)
    assert_receive {:DOWN, ^monitor, _, _, _}

    [draft] = Drafts.offers(Drafts.identity(Page, page.id, alice.id)).drafts
    {again, session} = editor(page, alice)
    run(again, fn -> {:ok, _} = Drafts.take(draft, EditSession.draft(session).writer) end)

    # The write under way began before the session heard of it
    pause = QueryPause.pause(Repo, "entry_recovery_edits")
    run(again, fn -> type(session, :title, "Alice") end)
    writing = QueryPause.await(pause)
    run(again, fn -> EditSession.restored(session, draft.id, [["title"]]) end)
    source = draft.id
    assert_receive {:told, ^again, %{status: :restored, source: ^source, moving: [^source]}}
    QueryPause.resume(pause, writing)
    assert_receive {:told, ^again, %{status: :stored, moving: []}}, 5_000
    held = run(again, fn -> EditSession.draft(session).id end)
    offers = Drafts.offers(Drafts.identity(Page, page.id, alice.id), held: held)
    assert [%{edits: [%{address: ["uri"]}]}] = offers.drafts
  end

  test "a save marks what it collected, also what is not written yet", %{page: page, alice: alice, bob: bob} do
    {ann, session} = editor(page, alice)
    {ben, ^session} = editor(page, bob)
    run(ann, fn -> type(session, :title, "Alice") end)
    run(ben, fn -> type(session, :uri, "bob") end)

    [_, _] = flushes = run(ben, fn -> EditSession.collected(session, [:title], []) end)
    page |> Ecto.Changeset.change(title: "Alice") |> Drafts.collect(flushes) |> Repo.update!()
    :ok = EditSession.flush(session)

    offers = &Drafts.offers(Drafts.identity(Page, page.id, &1.id)).drafts
    assert [%{edits: [%{address: ["title"], possibly_saved: true}]}] = offers.(alice)
    assert [%{edits: [%{address: ["uri"], possibly_saved: false}]}] = offers.(bob)
  end

  describe "a block with a colleague's work in it" do
    setup %{page: page, alice: alice, bob: bob} do
      block = fn uid, id, active ->
        block = %Block{uid: uid, id: id, type: :module, module_id: 5, active: active, description: "Saved"}
        %{id: id, block: %{block | children: [], refs: [], vars: [], table_rows: [], block_identifiers: []}}
      end

      rows = [block.("x", 1, true), block.("y", 2, true)]
      base = Ops.from_entry_blocks(rows)
      {ann, session} = editor(page, alice)
      {ben, ^session} = editor(page, bob)

      for {editor, user} <- [{ann, alice}, {ben, bob}],
          do: run(editor, fn -> join_blocks(session, base, user) end)

      typed = %{["blocks", "blocks", "x"] => [%{"at" => ["description"], "value" => "Alice's"}]}
      %{ann: ann, ben: ben, session: session, rows: rows, typed: typed}
    end

    defp join_blocks(session, base, user) do
      {:ok, %{session: ^session}} =
        EditSession.join(ref_of(session), :blocks, {base, base}, user_id: user.id, form: :default)
    end

    defp ref_of(session), do: session |> :sys.get_state() |> Map.take([:key, :topic])

    defp describe_block(session, rows, uid, text) do
      op = {:set_field, uid, ["block", "description"], text, nil}
      {:ok, state} = rows |> Ops.from_entry_blocks() |> Ops.apply_op(op, %{author_id: 1, form: :default, id: 1})
      EditSession.saved_parts(session, :blocks, BlockField.Recovery.saved_parts(rows, state.authors))
      EditSession.submit(session, :blocks, op, System.unique_integer([:positive, :monotonic]))
    end

    defp delete_block(session, uid),
      do: EditSession.submit(session, :blocks, {:delete, uid}, System.unique_integer([:positive, :monotonic]))

    defp fields(edits) do
      for {address, %{"fields" => fields}} <- edits,
          into: %{},
          do: {address, Enum.map(fields, &Map.take(&1, ["at", "value"]))}
    end

    test "is theirs also when somebody takes it out, undoes that, takes it out again and leaves", ctx do
      %{ref: ref, alice: alice, bob: bob, ann: ann, ben: ben, session: session, rows: rows, typed: typed} = ctx
      run(ann, fn -> describe_block(session, rows, "x", "Alice's") end)
      assert ref |> stored(alice) |> fields() == typed
      before = stored(ref, alice)
      send(ann, :leave)

      run(ben, fn -> delete_block(session, "x") end)
      assert stored(ref, alice) == before

      run(ben, fn ->
        EditSession.submit(session, :blocks, {:restore, %{uids: ["x"], location: {:root, 0}}}, 90_000_000)
      end)

      assert stored(ref, alice) == before
      run(ben, fn -> EditSession.submit(session, :blocks, {:delete, "x"}, 90_000_001) end)
      assert stored(ref, alice) == before
      assert %{["blocks", "blocks", "x"] => %{"removed" => true}} = stored(ref, bob)

      monitor = Process.monitor(session)
      send(ben, :leave)
      assert_receive {:DOWN, ^monitor, _, _, :normal}
      assert stored_edits(alice) == before
    end

    test "is theirs when a save removes it, also what wasn't written by then", ctx do
      %{ref: ref, alice: alice, bob: bob, ann: ann, ben: ben, session: session, rows: rows, typed: typed} = ctx
      :sys.suspend(session)
      run(ann, fn -> describe_block(session, rows, "x", "Alice's") end)
      run(ben, fn -> delete_block(session, "x") end)

      left = tl(rows)

      send(ben, {
        :run,
        fn ->
          {:ok, _} = EditSession.fetch(session, :blocks, purpose: :save)
          {:ok, _} = EditSession.rebase(session, :blocks, Ops.from_entry_blocks(left), :own_save, rows: left)
          :saved
        end
      })

      :sys.resume(session)
      assert_receive {:ran, ^ben, :saved}
      assert ref |> stored(alice) |> fields() == typed
      assert stored(ref, bob) == %{}
    end

    test "is theirs when it is written without the block elsewhere, until that is put back", ctx do
      %{ref: ref, alice: alice, ann: ann, session: session, rows: rows, typed: typed} = ctx
      run(ann, fn -> describe_block(session, rows, "x", "Alice's") end)
      before = stored(ref, alice)
      assert fields(before) == typed
      {:ok, %{state: %{authors: %{"x" => marks}}}} = EditSession.fetch(session, :blocks)
      [%{id: id}] = marks[["block", "description"]]
      left = tl(rows)
      {:ok, _} = EditSession.rebase(session, :blocks, Ops.from_entry_blocks(left), :carry, rows: left)
      assert stored(ref, alice) == before

      # Put back, it is a new one that is known to be it. By somebody whose page hadn't heard
      # the last of it, it is there without that.
      put_back = fn uid, id, number ->
        block = %{"uid" => uid, "sync_uid" => "x", "type" => "module", "description" => "Alice's"}
        alices = [%{author_id: alice.id, form: :default, id: id}]
        authors = %{uid => %{:inserted => alices, ["block", "description"] => alices}}
        run(ann, fn -> EditSession.submit(session, :blocks, {:insert, uid, 0, %{"block" => block}, authors}, number) end)
        ref |> stored(alice) |> Map.keys() |> Enum.map(&List.last/1)
      end

      assert put_back.("older", "before", 90_000_000) == ["older", "x"]
      run(ann, fn -> EditSession.submit(session, :blocks, {:delete, "older"}, 90_000_001) end)
      assert put_back.("again", id, 90_000_002) == ["again"]
    end

    # A container that is saved, with two blocks of its own and one that isn't saved
    defp in_container(%{session: session, rows: [x, y], alice: alice, bob: bob} = ctx) do
      box = %{x | id: 3, block: %{x.block | uid: "box", id: 3, children: [x.block, y.block]}}
      base = Ops.from_entry_blocks([box])
      {:ok, _} = EditSession.rebase(session, :blocks, base, :carry, rows: [box])

      describe = fn uid, text ->
        EditSession.submit(
          session,
          :blocks,
          {:set_field, uid, ["description"], text, nil},
          System.unique_integer([:positive])
        )
      end

      run(ctx.ann, fn -> describe.("x", "Alice's") end)
      run(ctx.ben, fn -> describe.("y", "Bob's") end)
      new = %{"uid" => "new", "type" => "module", "description" => "Bob's own"}
      run(ctx.ben, fn -> EditSession.submit(session, :blocks, {:insert_child, "box", "new", 2, new}, 90_000_000) end)
      {alice, bob}
    end

    defp written_without(%{session: session}, rows) do
      {:ok, %{state: state}} =
        EditSession.rebase(session, :blocks, Ops.from_entry_blocks(rows), :carry, rows: rows)

      refute Ops.known?(state, "box")
    end

    defp at(edits), do: edits |> Map.keys() |> Enum.map(&List.last/1) |> Enum.sort()

    test "is each one's own when its container goes, also of one who has left, and in a new one in it", ctx do
      %{ref: ref, ben: ben} = ctx
      {alice, bob} = in_container(ctx)
      send(ben, :leave)
      written_without(ctx, [])

      assert at(stored(ref, alice)) == ["x"]
      assert at(stored(ref, bob)) == ["new", "y"]
      assert %{["blocks", "blocks", "new"] => %{"inserted" => %{"description" => "Bob's own"}}} = stored(ref, bob)
      assert [%{payload: %{"gone" => gone}}] = drafts(bob)
      assert gone == [["blocks", "new"], ["blocks", "y"]]
    end

    test "is stored later when the database refuses it as the block goes", ctx do
      %{ref: ref, ann: ann, session: session} = ctx
      # PostgreSQL can't keep a null character in a jsonb value
      run(ann, fn -> type(session, :title, "Bad" <> <<0>>) end)
      assert_receive {:told, ^ann, %{status: :failed}}
      {alice, bob} = in_container(ctx)
      written_without(ctx, [])
      run(ann, fn -> type(session, :title, "Good") end)

      assert at(stored(ref, alice)) == ["title", "x"]
      assert at(stored(ref, bob)) == ["new", "y"]
    end

    test "is each one's part of it when two have worked in the one that goes", ctx do
      %{ref: ref, alice: alice, bob: bob, ann: ann, ben: ben, session: session, rows: rows} = ctx
      run(ann, fn -> describe_block(session, rows, "x", "Alice's") end)
      active = {:set_field, "x", ["block", "active"], false, nil}
      run(ben, fn -> EditSession.submit(session, :blocks, active, 90_000_000) end)
      left = tl(rows)
      {:ok, _} = EditSession.rebase(session, :blocks, Ops.from_entry_blocks(left), :carry, rows: left)

      assert %{["blocks", "blocks", "x"] => %{"fields" => [%{"at" => ["description"]}]}} = stored(ref, alice)
      assert %{["blocks", "blocks", "x"] => %{"fields" => [%{"at" => ["active"]}]}} = stored(ref, bob)
    end

    test "is saved when a save has it, whoever's", ctx do
      %{ref: ref, alice: alice, ann: ann, ben: ben, session: session, rows: rows} = ctx
      run(ann, fn -> describe_block(session, rows, "x", "Alice's") end)
      assert stored(ref, alice) != %{}

      run(ben, fn ->
        {:ok, _} = EditSession.fetch(session, :blocks, purpose: :save)
        saved = List.update_at(rows, 0, &put_in(&1.block.description, "Alice's"))
        {:ok, _} = EditSession.rebase(session, :blocks, Ops.from_entry_blocks(saved), :own_save, rows: saved)
      end)

      assert stored(ref, alice) == %{}
    end
  end

  test "blocks are stored with the entry's fields, and with what was saved of them", ctx do
    %{page: page, ref: ref, alice: alice} = ctx
    {ann, session} = editor(page, alice)

    run(ann, fn ->
      base = Ops.new([])
      {:ok, %{state: _}} = EditSession.join(ref, :blocks, {base, base}, user_id: alice.id, form: :default)
      op = {:insert, "n", 0, %{"block" => %{"uid" => "n", "type" => "module"}}}
      EditSession.submit(session, :blocks, op, 1, %{stream: "page", sequence: 3})
    end)

    assert %{["blocks", "blocks", "n"] => %{"inserted" => %{"uid" => "n"}, "parent" => nil}} = stored(ref, alice)
  end

  # Whatever is wrong with it: the title and the other block are stored
  test "a block whose copy can't be made leaves the rest stored, and its editor is told", ctx do
    %{page: page, ref: ref, alice: alice} = ctx
    {ann, session} = editor(page, alice)

    run(ann, fn ->
      base = Ops.new([])
      {:ok, _} = EditSession.join(ref, :blocks, {base, base}, user_id: alice.id, form: :default)
    end)

    insert = fn uid, seq, params ->
      block = Map.merge(%{"uid" => uid, "type" => "module"}, params)
      EditSession.submit(session, :blocks, {:insert, uid, :end, %{"block" => block}}, seq)
    end

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        run(ann, fn ->
          type(session, :title, "Alice")
          insert.("fine", 1, %{})
          insert.("broken", 2, %{"refs" => [%{"name" => "body"} | "private text"]})
          EditSession.received(session, 1)
        end)

        assert_receive {:told, ^ann, %{status: :failed}}
        assert EditSession.flush(session) == :error
      end)

    assert %{["title"] => _, ["blocks", "blocks", "fine"] => _} = stored = stored_edits(alice)
    assert map_size(stored) == 2
    refute_received {:told, ^ann, %{status: :stored}}
    assert log =~ "Unsaved work could not be stored: 1 edits"
    refute log =~ "private text"

    run(ann, fn -> EditSession.submit(session, :blocks, {:delete, "broken"}, 3) end)
    assert_receive {:told, ^ann, %{status: :stored, number: 1}}
  end
end
