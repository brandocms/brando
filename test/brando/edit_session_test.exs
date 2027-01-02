defmodule Brando.EditSessionTest do
  use ExUnit.Case, async: true

  import Brando.EditSessionEditors, only: [await: 1]
  import Brando.Test.Support, only: [put_test_env: 2]

  alias Brando.Content.Block
  alias Brando.EditSession
  alias Brando.EditSession.Data
  alias Brando.Tenant
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ground
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.Replica

  @field :blocks

  defp entry_block(uid, entry_block_id, block_id, children \\ []),
    do: %{id: entry_block_id, block: %{uid: uid, id: block_id, children: children}}

  defp child(uid, block_id), do: %{uid: uid, id: block_id, children: []}

  defp rows, do: Ops.from_entry_blocks([entry_block("a", 1, 10, [child("a1", 11)]), entry_block("b", 2, 20)])

  defp new_ref, do: EditSession.ref(Brando.Pages.Page, Ecto.UUID.generate())

  # An editor in its own process, with an account of its own: joins, applies its
  # own ops optimistically (`Replica`), casts them, and applies whatever the
  # session broadcasts.
  defp editor(ref, base \\ rows(), opts \\ []) do
    test = self()
    opts = Keyword.put_new_lazy(opts, :user_id, fn -> System.unique_integer([:positive]) end)

    pid =
      spawn_link(fn ->
        # The session it starts goes by the test's settings
        Process.put(:"$callers", [test])
        Phoenix.PubSub.subscribe(Brando.pubsub(), ref.topic)
        {:ok, info} = EditSession.join(ref, @field, {base, Keyword.get(opts, :held, base)}, opts)
        send(test, {:joined, self(), info})
        editor_loop(%Replica{} = Replica.new(ref, info, nil), test)
      end)

    assert_receive {:joined, ^pid, info}
    {pid, info}
  end

  defp editor_loop(replica, test) do
    receive do
      {:local, op} ->
        {replica, seq} = Replica.local(replica, op)
        EditSession.submit(replica.session, @field, op, seq)
        editor_loop(replica, test)

      {:edit_session, @field, %{kind: :op} = message} ->
        replica =
          case Replica.receive_op(replica, message) do
            {:own, replica} -> replica
            {:remote, replica, _displayed} -> replica
            :stale -> replica
          end

        editor_loop(replica, test)

      {:edit_session, @field, %{kind: :rebase} = message} ->
        {replica, _} = if Replica.newer?(replica, message), do: Replica.reset(replica, message), else: {replica, nil}
        editor_loop(replica, test)

      {:edit_session, @field, %{kind: :rejected} = message} ->
        {replica, _, _op} = Replica.receive_rejected(replica, message)
        editor_loop(replica, test)

      {:state, from} ->
        send(from, {:state, self(), replica})
        editor_loop(replica, test)
    end
  end

  defp replica_of(pid) do
    send(pid, {:state, self()})
    assert_receive {:state, ^pid, replica}
    replica
  end

  defp session_state(ref) do
    {:ok, %{state: state, rev: rev}} = EditSession.fetch(EditSession.whereis(ref), @field)
    {state, rev}
  end

  # Waits until the editor has cast all it holds and applied everything the
  # session has.
  defp settled(pid, ref) do
    Enum.reduce_while(1..200, nil, fn _, _ ->
      replica = replica_of(pid)
      {state, rev} = session_state(ref)

      if replica.rev == rev and replica.pending == [] do
        {:halt, {Replica.displayed(replica), state}}
      else
        Process.sleep(5)
        {:cont, nil}
      end
    end) || flunk("editor never caught up with the session")
  end

  describe "the turn to put a working copy in its session" do
    # Nobody has joined it yet
    setup do: put_test_env(EditSession, grace_period: 30_000)

    # Each has it until it is told how it went
    defp seeder(ref) do
      test = self()

      spawn(fn ->
        Process.put(:"$callers", [test])

        seeded =
          EditSession.seed(ref, :form, fn ->
            send(test, {:has_it, self()})
            receive do: (done -> {done, :mine})
          end)

        send(test, {:done, self(), seeded})
      end)
    end

    defp waiting(ref, seeders) do
      await(fn -> waiting(ref) == seeders end)
    end

    defp waiting(ref) do
      %{seeds: seeds} = ref |> EditSession.whereis() |> :sys.get_state()
      with %{form: {_pid, waiting}} <- seeds, do: Enum.map(waiting, &elem(&1, 0))
    end

    defp gone(pid) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, _, _, _}
    end

    test "goes on to one who is there" do
      ref = new_ref()
      first = seeder(ref)
      assert_receive {:has_it, ^first}

      [second, third, fourth] = for _ <- 1..3, reduce: [], do: (before -> tap(before ++ [seeder(ref)], &waiting(ref, &1)))

      # One gave up while it waited, and one goes as it gets it
      gone(second)
      gone(first)
      assert_receive {:has_it, ^third}
      gone(third)
      assert_receive {:has_it, ^fourth}
      send(fourth, :ok)
      assert_receive {:done, ^fourth, :mine}
      assert EditSession.seed(ref, :form, fn -> flunk("it is there") end) == :seeded
    end

    test "goes on from one who couldn't, and passes over one who no longer asks" do
      ref = new_ref()
      first = seeder(ref)
      assert_receive {:has_it, ^first}
      second = seeder(ref)
      waiting(ref, [second])
      third = seeder(ref)
      waiting(ref, [second, third])

      # As its call does when it has waited too long
      ref |> EditSession.whereis() |> GenServer.cast({:not_seeded, second, :form})
      send(first, :error)
      assert_receive {:has_it, ^third}
      refute_received {:has_it, ^second}
    end
  end

  describe "ordering" do
    test "ops get consecutive revisions and are broadcast in the order they arrive" do
      ref = new_ref()
      Phoenix.PubSub.subscribe(Brando.pubsub(), ref.topic)
      {:ok, info} = EditSession.join(ref, @field, {rows(), rows()})
      assert info.rev == 0

      EditSession.submit(info.session, @field, {:update, "a", %{"block" => %{"anchor" => "one"}}}, 1)
      EditSession.submit(info.session, @field, {:insert, "n", 1, %{"block" => %{"uid" => "n"}}}, 2)
      EditSession.submit(info.session, @field, {:move, "b", 0}, 3)

      me = self()

      for {rev, seq} <- [{1, 1}, {2, 2}, {3, 3}] do
        assert_receive {:edit_session, @field, %{kind: :op, rev: ^rev, origin: {^me, ^seq}}}
      end

      {state, 3} = session_state(ref)
      assert state.order == ["b", "a", "n"]
      assert state.diffs["a"] == %{"block" => %{"anchor" => "one"}}
    end

    @tag :capture_log
    test "a rejected op goes back to its sender alone and moves no revision" do
      ref = new_ref()
      {:ok, info} = EditSession.join(ref, @field, {rows(), rows()})
      epoch = info.epoch

      EditSession.submit(info.session, @field, {:delete, "ghost"}, 7)
      assert_receive {:edit_session, @field, %{kind: :rejected, seq: 7, epoch: ^epoch, reason: {:unknown_uid, "ghost"}}}
      assert {_state, 0} = session_state(ref)
    end

    @tag :capture_log
    test "an op that raises is rejected and the session lives on" do
      ref = new_ref()
      {:ok, info} = EditSession.join(ref, @field, {rows(), rows()})

      # params must be a map; a list reaches the reducer's map functions
      EditSession.submit(info.session, @field, {:update, "a", %{"block" => [:not, :params]}}, 1)
      assert_receive {:edit_session, @field, %{kind: :rejected, seq: 1}}
      assert Process.alive?(info.session)
    end
  end

  describe "ops that were compared with a revision (`submit_late/5`)" do
    setup do
      ref = new_ref()
      Phoenix.PubSub.subscribe(Brando.pubsub(), ref.topic)
      {:ok, info} = EditSession.join(ref, @field, {rows(), rows()})
      {:ok, ref: ref, session: info.session, at: &{info.epoch, &1}}
    end

    defp anchor(value), do: {:update, "a", %{"block" => %{"anchor" => value}}}

    # Bob's, which the session has by the time this returns
    defp bobs(c, op) do
      bob = Map.get_lazy(c, :bob, fn -> c.ref |> editor() |> elem(0) end)
      %{rev: rev} = EditSession.fetch(c.session, @field) |> elem(1)
      send(bob, {:local, op})
      assert_receive {:edit_session, @field, %{kind: :op, rev: next}} when next == rev + 1
      Map.put(c, :bob, bob)
    end

    test "are taken together when nobody else has touched their blocks since", c do
      c = Enum.reduce(1..12, c, &bobs(&2, {:update, "b", %{"block" => %{"anchor" => "Bob #{&1}"}}}))
      # Nor do the caller's own say anything
      EditSession.submit(c.session, @field, anchor("mine"), 1)
      ops = [{anchor("late"), 2}, {{:insert_child, "a", "new", :end, %{"uid" => "new"}}, 3}]
      assert EditSession.submit_late(c.session, @field, c.at.(0), ops) == :ok

      me = self()
      for n <- 1..3, do: assert_receive({:edit_session, @field, %{kind: :op, origin: {^me, ^n}}})
      assert {%{diffs: %{"a" => a, "b" => b}}, 15} = session_state(c.ref)
      assert {a, b} == {%{"block" => %{"anchor" => "late"}}, %{"block" => %{"anchor" => "Bob 12"}}}
    end

    test "are answered with what there is otherwise, and nothing of them is there", c do
      bobs(c, anchor("Bob"))
      ops = [{anchor("late"), 2}, {{:move, "b", 0}, 3}]
      assert {:stale, message} = EditSession.submit_late(c.session, @field, c.at.(0), ops)
      assert %{kind: :rebase, reason: :joined, rev: 1, state: %{order: ["a", "b"]} = state} = message
      assert state.diffs["a"] == %{"block" => %{"anchor" => "Bob"}}
      assert {^state, 1} = session_state(c.ref)

      # A save writes rows, which are to be read again
      {:ok, _} = EditSession.fetch(c.session, @field, purpose: :save)
      {:ok, %{rev: 2}} = EditSession.rebase(c.session, @field, rows(), :own_save)
      assert {:stale, %{reason: :saved, rev: 2}} = EditSession.submit_late(c.session, @field, c.at.(1), ops)
      assert EditSession.submit_late(c.session, @field, c.at.(2), ops) == :ok
    end

    for {what, bobs, late} <- [
          {"in a block that goes", {:update, "a1", %{"description" => "Bob"}}, {:delete, "a"}},
          {"put in a block that goes", {:insert_child, "a", "new", :end, %{"uid" => "new"}}, {:delete, "a"}},
          {"moved", {:move, "b", 0}, {:move, "b", 1}},
          {"taken out", {:delete, "a1"}, {:update, "a1", %{"description" => "late"}}},
          {"taken out around it", {:delete, "a"}, {:insert_child, "a", "new", :end, %{"uid" => "new"}}}
        ] do
      test "aren't taken when somebody has changed something since: #{what}", c do
        c = bobs(c, unquote(Macro.escape(bobs)))
        late = [{unquote(Macro.escape(late)), 2}]
        assert {:stale, %{rev: 1}} = EditSession.submit_late(c.session, @field, c.at.(0), late)
      end
    end

    # The one after it has another before it by then, and what is typed there says nothing
    for {what, typed_in, late} <- [
          {"taken out", "b", {:delete, "a"}},
          {"put in", "b", {:insert, "new", 1, %{"block" => %{"uid" => "new"}}}},
          {"moved", "a", {:move, "b", 0}}
        ] do
      test "are taken when somebody has typed in the block after one that is #{what}", c do
        c = bobs(c, {:update, unquote(typed_in), %{"block" => %{"anchor" => "Bob"}}})
        assert EditSession.submit_late(c.session, @field, c.at.(0), [{unquote(Macro.escape(late)), 2}]) == :ok
      end
    end

    test "aren't taken when the caller's own came after somebody else's", c do
      c = bobs(c, anchor("Bob"))
      EditSession.submit(c.session, @field, anchor("mine"), 1)
      assert {:stale, %{rev: 2}} = EditSession.submit_late(c.session, @field, c.at.(0), [{anchor("late"), 2}])
      assert EditSession.submit_late(c.session, @field, c.at.(1), [{anchor("late"), 2}]) == :ok
    end

    test "are not taken by another session, one that is gone, or for a field it doesn't have", c do
      ops = [{anchor("late"), 1}]
      assert {:stale, %{rev: 0}} = EditSession.submit_late(c.session, @field, {-1, 0}, ops)
      assert {:error, :unknown_field} = EditSession.submit_late(c.session, :other, c.at.(0), ops)
      Process.exit(c.session, :kill)
      await_gone(c.session)
      assert {:error, :no_session} = EditSession.submit_late(c.session, @field, c.at.(0), ops)
    end

    defp await_gone(pid) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, _, _, _}
    end
  end

  describe "two editors" do
    test "concurrent inserts at the same place converge on the session's order" do
      ref = new_ref()
      {a, _} = editor(ref)
      {b, _} = editor(ref)

      # Both put a block at index 1 before seeing the other's.
      send(a, {:local, {:insert, "from_a", 1, %{"block" => %{"uid" => "from_a"}}}})
      send(b, {:local, {:insert, "from_b", 1, %{"block" => %{"uid" => "from_b"}}}})
      send(a, {:local, {:update, "b", %{"block" => %{"anchor" => "a"}}}})
      send(b, {:local, {:update, "a1", %{"description" => "b"}}})

      {shown_a, state} = settled(a, ref)
      {shown_b, ^state} = settled(b, ref)

      assert shown_a == state
      assert shown_b == state
      assert Enum.sort(state.order) == ["a", "b", "from_a", "from_b"]
      assert state.diffs["b"] == %{"block" => %{"anchor" => "a"}}
      assert state.diffs["a1"] == %{"description" => "b"}
    end

    test "a pending op is replayed on top of another editor's op" do
      replica = Replica.new(%{}, %{session: self(), epoch: 1, rev: 0, state: rows()}, nil)

      # Our insert at 0 is still in flight when the other editor's arrives.
      {replica, 1} = Replica.local(replica, {:insert, "mine", 0, %{}})

      {:remote, replica, shown} =
        Replica.receive_op(replica, %{epoch: 1, rev: 1, op: {:insert, "theirs", 0, %{}}, origin: {:other, 1}})

      assert shown.order == ["mine", "theirs", "a", "b"]

      # The session applied it second, so that is where it ends up.
      {:own, replica} =
        Replica.receive_op(replica, %{epoch: 1, rev: 2, op: {:insert, "mine", 0, %{}}, origin: {self(), 1}})

      assert Replica.displayed(replica).order == ["mine", "theirs", "a", "b"]
      assert replica.pending == []
    end

    test "the session and every editor say the same about whose work it is" do
      ref = new_ref()
      {ann, _} = editor(ref, rows(), user_id: :ann, form: :default)
      {bob, _} = editor(ref, rows(), user_id: :bob, form: :short)

      send(ann, {:local, anchor("a", "ann")})
      send(ann, {:local, {:insert, "n", :end, %{}}})
      settled(ann, ref)
      settled(bob, ref)
      send(bob, {:local, {:set_field, "n", ["block", "anchor"], "bob", 0}})

      assert {shown, state} = settled(bob, ref)
      assert shown == state
      assert {^state, ^state} = settled(ann, ref)
      assert [%{author_id: :ann, form: :default, id: first}] = Ops.marks(state, "a")[["block", "anchor"]]
      assert [%{author_id: :ann, id: second}] = Ops.marks(state, "n").inserted
      assert [%{author_id: :bob, form: :short}] = Ops.marks(state, "n")[["block", "anchor"]]
      assert first != second
    end

    test "a field this editor set keeps its value until the session confirms it" do
      path = ["block", "anchor"]
      replica = Replica.new(%{}, %{session: self(), epoch: 1, rev: 0, state: rows()}, nil)
      shown = fn replica -> get_in(Replica.displayed(replica).diffs, ["b" | path]) end

      # Our keystroke is in flight when another editor's value for the same
      # field arrives first: we keep showing ours, no flicker back.
      {replica, 1} = Replica.local(replica, {:set_field, "b", path, "mine", 0})
      remote = {:set_field, "b", path, "theirs", 0}
      {:remote, replica, displayed} = Replica.receive_op(replica, %{epoch: 1, rev: 1, op: remote, origin: {:other, 1}})
      assert get_in(displayed.diffs, ["b" | path]) == "mine"

      # The session applied ours after theirs: ours is the last to arrive.
      {:own, replica} =
        Replica.receive_op(replica, %{epoch: 1, rev: 2, op: {:set_field, "b", path, "mine", 0}, origin: {self(), 1}})

      assert shown.(replica) == "mine"

      # A later value from the other editor wins.
      {:remote, replica, _} =
        Replica.receive_op(replica, %{epoch: 1, rev: 3, op: {:set_field, "b", path, "later", 2}, origin: {:other, 2}})

      assert shown.(replica) == "later"
    end

    test "two editors in different fields of one block both keep theirs, in the session" do
      ref = new_ref()
      {a, _} = editor(ref)
      {b, _} = editor(ref)

      send(a, {:local, {:set_field, "b", ["block", "anchor"], "by A", 0}})
      send(b, {:local, {:set_field, "b", ["block", "description"], "by B", 0}})
      send(a, {:local, {:set_field, "b", ["block", "description"], "A, later", 0}})

      {shown_a, state} = settled(a, ref)
      {shown_b, ^state} = settled(b, ref)
      assert shown_a == state and shown_b == state
      assert state.diffs["b"]["block"]["anchor"] == "by A"
      assert state.diffs["b"]["block"]["description"] in ["by B", "A, later"]
    end

    test "a gap in revisions asks for the session's state" do
      replica = Replica.new(%{}, %{session: self(), epoch: 1, rev: 0, state: rows()}, nil)
      assert Replica.receive_op(replica, %{epoch: 1, rev: 2, op: {:move, "a", 1}, origin: nil}) == :resync
      assert Replica.receive_op(replica, %{epoch: 1, rev: 0, op: {:move, "a", 1}, origin: nil}) == :stale
      assert Replica.receive_op(replica, %{epoch: 2, rev: 1, op: {:move, "a", 1}, origin: nil}) == :stale
    end
  end

  describe "joining" do
    test "a late joiner gets the session's unsaved state" do
      ref = new_ref()
      {a, _} = editor(ref)
      send(a, {:local, {:update, "b", %{"block" => %{"anchor" => "unsaved"}}}})
      send(a, {:local, {:insert, "n", :end, %{"block" => %{"uid" => "n"}}}})
      {_shown, state} = settled(a, ref)

      {:ok, info} = EditSession.join(ref, @field, {rows(), rows()})
      assert info.state == state
      assert info.state.diffs["b"] == %{"block" => %{"anchor" => "unsaved"}}
      assert info.rev == 2
    end

    test "a joiner with other rows is told, and can carry the session onto them" do
      ref = new_ref()
      {a, _} = editor(ref)
      send(a, {:local, {:update, "b", %{"block" => %{"anchor" => "unsaved"}}}})
      settled(a, ref)

      newer =
        Ops.from_entry_blocks([
          entry_block("a", 1, 10, [child("a1", 11)]),
          entry_block("b", 2, 20),
          entry_block("c", 3, 30)
        ])

      assert EditSession.join(ref, @field, {newer, newer}) == {:error, :base_mismatch}

      Phoenix.PubSub.subscribe(Brando.pubsub(), ref.topic)
      assert {:ok, info} = EditSession.join(ref, @field, {newer, newer}, rebase: true)
      assert info.state.order == ["a", "b", "c"]
      assert info.state.diffs["b"] == %{"block" => %{"anchor" => "unsaved"}}
      assert_receive {:edit_session, @field, %{kind: :rebase, reason: :rows_read}}

      {shown, state} = settled(a, ref)
      assert shown == state
    end

    # Its field shows the entry's own blocks, and nothing of what was taken out
    test "a page that begins a session anew brings what a colleague had in a block it took out" do
      [ann, bob] = for id <- [1, 2], do: Authors.operation(id, :default, "#{id}:1")
      insert = {:insert, "n", :end, %{"block" => %{"uid" => "n", "anchor" => "Ann's"}}}
      {:ok, state} = Ops.apply_op(rows(), insert, ann)
      {:ok, held} = Ops.apply_op(state, {:delete, "n"}, bob)

      # Also when somebody who has just opened the entry is there first
      for fresh <- [[], [{rows(), rows()}]] do
        ref = new_ref()
        for views <- fresh, do: {:ok, _info} = EditSession.join(ref, @field, views)
        assert {:ok, %{state: state}} = EditSession.join(ref, @field, {rows(), held})
        assert [{%Ops{diffs: %{"n" => %{"block" => %{"anchor" => "Ann's"}}}}, _authors, 2}] = Ops.taken_out(state)
      end
    end
  end

  describe "saves" do
    test "the rebase after a save replays only what arrived while it ran" do
      ref = new_ref()
      {other, _} = editor(ref)
      {:ok, info} = EditSession.join(ref, @field, {rows(), rows()})
      saver = info.session

      EditSession.submit(saver, @field, {:insert, "saved", :end, %{"block" => %{"uid" => "saved"}}}, 1)
      {:ok, %{state: read}} = EditSession.fetch(saver, @field, purpose: :save)
      assert "saved" in read.order

      # While the save runs, the other editor keeps typing.
      send(other, {:local, {:update, "a1", %{"description" => "during the save"}}})
      settled(other, ref)

      saved_rows =
        Ops.from_entry_blocks([
          entry_block("a", 1, 10, [child("a1", 11)]),
          entry_block("b", 2, 20),
          entry_block("saved", 9, 90)
        ])

      assert {:ok, after_save} = EditSession.rebase(saver, @field, saved_rows, :own_save)
      state = after_save.state

      # "saved" is a row now; the op from during the save is still unsaved.
      assert state.statuses["saved"] == :persisted
      assert state.db_ids["saved"] == {9, 90}
      assert state.diffs["a1"] == %{"description" => "during the save"}
      refute Map.has_key?(state.diffs, "saved")

      {shown, ^state} = settled(other, ref)
      assert shown == state
    end

    test "a copy of a translation that has nothing of its own is one when its session begins again" do
      {:seeded, data} = Data.join(Data.new(1), @field, rows(), %{rows() | synced?: true})
      assert Data.state(data, @field).synced?
    end

    test "without a save in flight the session keeps no log" do
      data = Data.new(1)
      {:seeded, data} = Data.join(data, @field, rows(), rows())
      {:ok, data} = Data.apply_op(data, @field, {:update, "b", %{"block" => %{"anchor" => "x"}}})
      assert data.fields[@field].log == []

      data = Data.mark_save(data, @field, :client, 0)
      {:ok, data} = Data.apply_op(data, @field, {:update, "b", %{"block" => %{"anchor" => "y"}}})
      assert [{2, _op, _by}] = data.fields[@field].log

      {:ok, data, []} = Data.rebase(data, @field, rows(), {:client, :client})
      assert data.fields[@field].log == []
      assert data.fields[@field].marks == %{}
    end
  end

  describe "lifecycle" do
    # The grace period leaves room for a loaded machine: with 80 ms, the
    # editor coming back sometimes joined after it had run out (a flake in
    # the hunt for another one).
    test "the session stops a grace period after its last editor leaves" do
      put_test_env(EditSession, grace_period: 600)
      ref = new_ref()
      {a, info} = editor(ref)
      session = info.session
      monitor = Process.monitor(session)

      unlink_and_kill(a)

      # Someone comes back within the grace period: the session stays, past
      # the end of the period it was in.
      {b, _} = editor(ref)
      refute_receive {:DOWN, ^monitor, _, _, _}, 800
      assert EditSession.whereis(ref) == session

      unlink_and_kill(b)
      assert_receive {:DOWN, ^monitor, :process, ^session, :normal}
      wait_until(fn -> EditSession.whereis(ref) == nil end)
    end

    test "a session goes by the settings of whoever starts it" do
      join = fn ref -> elem(EditSession.join(ref, @field, {rows(), rows()}), 1).session end
      put_test_env(EditSession, grace_period: 600)
      assert :sys.get_state(join.(new_ref())).grace_ms == 600

      # A process no test started has the node's
      ref = new_ref()
      spawn_link(fn -> join.(ref) && Process.sleep(:infinity) end)
      wait_until(fn -> EditSession.whereis(ref) != nil end)
      assert :sys.get_state(EditSession.whereis(ref)).grace_ms == 0
    end

    test "a crashed session is re-seeded by its replicas and loses nothing" do
      ref = new_ref()
      {a, _} = editor(ref)
      {b, _} = editor(ref)
      send(a, {:local, {:update, "a", %{"block" => %{"anchor" => "before the crash"}}}})
      {held, _} = settled(a, ref)
      settled(b, ref)

      session = EditSession.whereis(ref)
      Process.exit(session, :kill)
      wait_until(fn -> EditSession.whereis(ref) != session end)

      # A comes back first and seeds the new session with what it shows; B,
      # which had an op of its own in flight, joins that and casts it again.
      {:ok, a_info} = EditSession.join(ref, @field, {rows(), held})
      assert a_info.state.diffs["a"] == %{"block" => %{"anchor" => "before the crash"}}

      b_replica = replica_of(b)
      {:ok, b_info} = EditSession.join(ref, @field, {rows(), Replica.displayed(b_replica)})
      EditSession.submit(b_info.session, @field, {:update, "b", %{"block" => %{"anchor" => "recast"}}}, 1)

      wait_until(fn -> match?({%{diffs: %{"b" => _}}, _}, session_state(ref)) end)
      {state, _} = session_state(ref)
      assert state.diffs["a"] == %{"block" => %{"anchor" => "before the crash"}}
      assert state.diffs["b"] == %{"block" => %{"anchor" => "recast"}}
    end
  end

  describe "found in review" do
    defp anchor(uid, value), do: {:update, uid, %{"block" => %{"anchor" => value}}}

    # The rows with block "a" holding `relations` (`table_rows: [5, 6]`).
    defp rows_with(relations) do
      named = %{table_rows: :sync_uid, refs: :uid, vars: :key}

      block =
        Enum.reduce(relations, %{uid: "a", id: 10, children: []}, fn {key, ids}, block ->
          Map.put(block, key, Enum.map(ids, &Map.put(%{id: &1}, named[key], "r#{&1}")))
        end)

      Ops.from_entry_blocks([%{id: 1, block: block}, entry_block("b", 2, 20)])
    end

    # A table row of these, as an op has it
    defp row(id, changes \\ %{}), do: Map.merge(%{"id" => id, "sync_uid" => "r#{id}"}, changes)

    # The session applies A's op and then a save's rebase; A takes the
    # rebase reply before its own op's broadcast. Replaying the op over the
    # rebased state would put A's old value back over a later one.
    test "a reset drops the pending ops the session's state already holds" do
      base = rows()
      {:ok, with_a} = Ops.apply_op(base, anchor("b", "A typed"))
      replica = Replica.new(nil, %{session: nil, epoch: 1, rev: 0, state: base}, nil)
      {replica, 1} = Replica.local(replica, anchor("b", "A typed"))

      {replica, _} = Replica.reset(replica, %{epoch: 1, rev: 2, state: with_a, seq: 1})
      assert replica.pending == []
      assert :stale == Replica.receive_op(replica, %{epoch: 1, rev: 1, op: anchor("b", "A typed"), origin: {self(), 1}})

      {:remote, _replica, shown} =
        Replica.receive_op(replica, %{epoch: 1, rev: 3, op: anchor("b", "B typed later"), origin: {:other, 1}})

      assert shown.diffs["b"]["block"]["anchor"] == "B typed later"

      # A broadcast rebase names the handled op by this process
      replica = Replica.new(nil, %{session: nil, epoch: 1, rev: 0, state: base}, nil)
      {replica, 1} = Replica.local(replica, anchor("b", "A typed"))
      {replica, 2} = Replica.local(replica, anchor("a", "not yet"))
      {replica, _} = Replica.reset(replica, %{epoch: 1, rev: 2, state: with_a, seqs: %{self() => 1}})
      assert [{2, _}] = replica.pending
    end

    test "the session tells a replica which of its ops it has handled" do
      ref = new_ref()
      {:ok, info} = EditSession.join(ref, @field, {rows(), rows()})
      EditSession.submit(info.session, @field, anchor("b", "one"), 1)
      EditSession.submit(info.session, @field, {:delete, "ghost"}, 2)
      assert {:ok, %{seq: 2}} = EditSession.fetch(info.session, @field)
    end

    # After a crash, a fresh editor can reach the new session first and seed
    # it from the database; A's confirmed but unsaved work must not be lost.
    test "a replica coming back after a crash carries its work onto a session a fresh joiner seeded" do
      ref = new_ref()
      Phoenix.PubSub.subscribe(Brando.pubsub(), ref.topic)
      base = rows()
      {:ok, info} = EditSession.join(ref, @field, {base, base})
      EditSession.submit(info.session, @field, anchor("b", "unsaved by A"), 1)
      assert_receive {:edit_session, @field, %{kind: :op, rev: 1}}
      {:ok, held} = Ops.apply_op(base, anchor("b", "unsaved by A"))

      monitor = Process.monitor(info.session)
      Process.exit(info.session, :kill)
      assert_receive {:DOWN, ^monitor, _, _, _}
      wait_until(fn -> EditSession.whereis(ref) == nil end)

      # The fresh editor stays: with the test config's grace period of 0, a
      # joiner that left at once would stop the session before A comes back.
      test_pid = self()

      fresh =
        spawn_link(fn ->
          send(test_pid, {:fresh_joined, EditSession.join(ref, @field, {base, base})})

          receive do
            :leave -> :ok
          end
        end)

      assert_receive {:fresh_joined, {:ok, _}}

      assert {:ok, back} = EditSession.join(ref, @field, {base, held})
      send(fresh, :leave)
      assert back.state.diffs["b"]["block"]["anchor"] == "unsaved by A"
      # and the others hear about it
      assert_receive {:edit_session, @field, %{kind: :rebase, reason: :joined, state: state}}
      assert state.diffs["b"]["block"]["anchor"] == "unsaved by A"
    end

    test "a replica whose rows changed under it carries its work onto the newer rows" do
      ref = new_ref()
      base = rows()
      {:ok, _} = EditSession.join(ref, @field, {base, base})

      newer =
        Ops.from_entry_blocks([
          entry_block("a", 1, 10, [child("a1", 11)]),
          entry_block("b", 2, 20),
          entry_block("c", 3, 30)
        ])

      {:ok, held} = Ops.apply_op(base, anchor("a", "held"))

      assert {:ok, info} = EditSession.join(ref, @field, {newer, held}, rebase: true, held_base: base)
      assert info.state.order == ["a", "b", "c"]
      assert info.state.diffs["a"]["block"]["anchor"] == "held"
    end

    # An unsaved move of a persisted child to another parent must not be
    # dropped without a word when someone else writes the entry.
    test "carry keeps a child moved to another parent, and reports a move it cannot make" do
      old =
        Ops.from_entry_blocks([entry_block("a", 1, 10, [child("a1", 11)]), entry_block("b", 2, 20, [child("b1", 21)])])

      {:ok, moved} = Ops.apply_op(old, {:move_to_parent, "a1", "b", :end})

      assert {carried, []} = Ops.carry(moved, old, old)
      assert carried.child_order["b"] == ["b1", "a1"]
      assert carried.child_order["a"] == []

      # the new parent is gone in the new rows
      without_b = Ops.from_entry_blocks([entry_block("a", 1, 10, [child("a1", 11)])])
      assert {_carried, ["a1"]} = Ops.carry(moved, old, without_b)
    end

    test "a read-only editor follows the others but its ops are turned away" do
      ref = new_ref()
      {:ok, info} = EditSession.join(ref, @field, {rows(), rows()}, read_only: true)
      EditSession.submit(info.session, @field, anchor("b", "not allowed"), 1)
      assert_receive {:edit_session, @field, %{kind: :rejected, reason: :read_only}}
      assert {_state, 0} = session_state(ref)
    end

    # A rejoin carries what the editor holds onto the session's state.
    test "a read-only editor brings none of what it holds into the session, joining or rejoining" do
      ref = new_ref()
      {:ok, held} = Ops.apply_op(rows(), anchor("b", "held by a read-only editor"))

      # seeding a new session
      {:ok, _} = EditSession.join(ref, @field, {rows(), held}, read_only: true)
      assert {state, 0} = session_state(ref)
      assert state.diffs == %{}

      # rejoining a known one
      {:ok, _} = EditSession.join(ref, @field, {rows(), held}, read_only: true)
      assert {state, 0} = session_state(ref)
      assert state.diffs == %{}
    end

    # What a page brings back that holds the others' work too (`:late`)
    test "a rejoiner brings everybody's work until somebody has begun, and then none" do
      all =
        Enum.reduce(~w(anchor description), rows(), fn path, held ->
          {:ok, held} = Ops.apply_op(held, {:set_field, "b", ["block", path], path, nil})
          held
        end)

      rejoin = fn ref, saved? ->
        opts = [user_id: :ann, seen: [{1, 5}], confirmed: ["ann:1"], late: %{base: rows(), saved?: saved?}]
        {:ok, info} = EditSession.join(ref, @field, {rows(), all}, opts)
        {info[:late], info.state.diffs |> get_in(["b", "block"]) |> List.wrap() |> Enum.flat_map(&Map.keys/1)}
      end

      # a page that brings nothing has not begun, and what was brought is what it began with
      for joiner <- [[read_only: true], []] do
        ref = new_ref()
        {:ok, _} = EditSession.join(ref, @field, {rows(), rows()}, joiner)
        assert rejoin.(ref, false) == {nil, ~w(anchor description)}
        assert {%{seen: [_ | [{1, 5}]], began: %{seen: [{1, 5}], known: ["ann:1"]}}, _} = rejoin.(ref, false)
      end

      # nor is anything told apart once the entry has been saved
      assert {%{seen: [_], began: %{known: []}}, []} = rejoin.(new_ref(), true)

      # One that only shows the entry brings nothing of what it has seen, which the session
      # hasn't had then
      ref = new_ref()
      opts = [read_only: true, seen: [{1, 5}], confirmed: ["ann:1"], late: %{base: rows(), saved?: true}]
      {:ok, _} = EditSession.join(ref, @field, {rows(), all}, opts)
      assert {%{seen: [_], began: %{seen: [], known: []}}, []} = rejoin.(ref, true)

      ref = new_ref()
      {:ok, info} = EditSession.join(ref, @field, {rows(), rows()})
      EditSession.submit(info.session, @field, anchor("a", "begun"), 1)
      assert {%{}, []} = rejoin.(ref, false)
    end

    # The copy that somebody has brought back has his operation too, and is there
    test "what somebody did during a save in a block that another write took out is told of once" do
      without_b = Ops.from_entry_blocks([entry_block("a", 1, 10, [child("a1", 11)])])
      {:seeded, data} = Data.join(Data.new(1), @field, rows(), rows())
      data = Data.mark_save(data, @field, :saver, 0)
      bob = Authors.operation(:bob, :default, "bob:1")
      {:ok, data} = Data.apply_op(data, @field, anchor("b", "typed"), {:bob, 1}, bob)
      {:ok, data, ["b"]} = Data.rebase(data, @field, without_b, :carry)

      kept =
        {:insert, "b-kept", :end, %{"block" => %{"uid" => "b-kept", "anchor" => "typed"}},
         %{"b-kept" => %{inserted: [bob]}}}

      {:ok, data} = Data.apply_op(data, @field, kept, {:bob, 2}, Authors.operation(:bob, :default, "bob:2"))
      assert {:ok, data, []} = Data.rebase(data, @field, without_b, {:client, :saver})
      assert Data.state(data, @field).order == ["a", "b-kept"]
    end

    # A recovery copy that is restored is one operation
    test "what somebody restores during a save in a block that is gone after it is told" do
      without_b = Ops.from_entry_blocks([entry_block("a", 1, 10, [child("a1", 11)])])
      {:seeded, data} = Data.join(Data.new(1), @field, rows(), rows())
      data = Data.mark_save(data, @field, :saver, 0)
      bob = Authors.operation(:bob, :default, "bob:1")
      {:ok, copy} = Ops.apply_op(rows(), anchor("b", "restored"), bob)
      {:ok, data} = Data.apply_op(data, @field, {:carry, copy, rows()}, {:bob, 1}, bob)
      assert {:ok, _data, ["b"]} = Data.rebase(data, @field, without_b, {:client, :saver})
    end

    test "what a joiner has in a block that is gone is told, also when nobody was there" do
      without_b = Ops.from_entry_blocks([entry_block("a", 1, 10, [child("a1", 11)])])
      {:ok, held} = Ops.apply_op(rows(), anchor("b", "Ann's"), Authors.operation(:ann, :default, "ann:1"))

      assert {{:merged, ["b"]}, data} = Data.join(Data.new(1), @field, without_b, held, rows())
      assert Data.state(data, @field).order == ["a"]
    end

    # Work in a block another write has removed comes back, if this session hasn't had it
    test "a late rejoiner is asked for its work in a block that is gone, once" do
      without_b = Ops.from_entry_blocks([entry_block("a", 1, 10, [child("a1", 11)])])
      {:ok, held} = Ops.apply_op(rows(), anchor("b", "Ann's"), Authors.operation(:ann, :default, "ann:1"))
      late = %{base: rows(), saved?: true}
      opts = [user_id: :ann, rebase: true, held_base: rows(), confirmed: ["ann:1"], seen: [{1, 5}], late: late]

      for {seen, rescued} <- [{nil, ["b"]}, {[{1, 5}], []}] do
        ref = new_ref()
        {:ok, info} = EditSession.join(ref, @field, {without_b, without_b}, seen: seen, confirmed: [])
        EditSession.submit(info.session, @field, anchor("a", "begun"), 1)
        ann = Task.async(fn -> EditSession.join(ref, @field, {without_b, held}, opts) end)
        assert {:ok, %{rescues: rescues}} = Task.await(ann)
        assert Enum.map(rescues, & &1.group) == rescued
      end
    end

    # Follow-up: a save slower than the mark's 30 seconds rebased as a carry,
    # which showed what it had saved as unsaved changes.
    test "a slow save keeps its mark until it is done, and its saved changes are not unsaved" do
      base = rows()
      {:seeded, data} = Data.join(Data.new(1), @field, base, base)
      {:ok, data} = Data.apply_op(data, @field, anchor("b", "saved by the slow save"))
      data = Data.mark_save(data, @field, :saver, 0)
      {:ok, data} = Data.apply_op(data, @field, anchor("a", "typed while it ran"))

      # two minutes later, the save is still running
      data = Data.expire(data, 2 * 60_000)
      assert Map.has_key?(data.fields[@field].marks, :saver)

      saved = Ops.from_entry_blocks([entry_block("a", 1, 10, [child("a1", 11)]), entry_block("b", 2, 20)])
      {:ok, data, []} = Data.rebase(data, @field, saved, {:client, :saver}, 2 * 60_000)
      state = Data.state(data, @field)
      refute Map.has_key?(state.diffs, "b")
      assert state.diffs["a"]["block"]["anchor"] == "typed while it ran"
      assert data.fields[@field].marks == %{}
    end

    test "a failed save releases its mark, and one nothing clears expires after 15 minutes" do
      base = rows()
      {:seeded, data} = Data.join(Data.new(1), @field, base, base)
      data = data |> Data.mark_save(@field, :failed, 0) |> Data.mark_save(@field, :forgotten, 0)
      {:ok, data} = Data.apply_op(data, @field, anchor("a", "after the marks"))

      data = Data.release(data, :failed)
      assert Map.keys(data.fields[@field].marks) == [:forgotten]
      assert [_] = data.fields[@field].log

      assert Data.expire(data, 15 * 60_000).fields[@field].marks != %{}
      data = Data.expire(data, 15 * 60_000 + 1)
      assert data.fields[@field].marks == %{}
      assert data.fields[@field].log == []
    end

    test "a save that failed tells the session" do
      ref = new_ref()
      {:ok, info} = EditSession.join(ref, @field, {rows(), rows()})
      {:ok, _} = EditSession.fetch(info.session, @field, purpose: :save)
      assert Map.has_key?(:sys.get_state(info.session).data.fields[@field].marks, self())

      EditSession.save_failed(ref)
      wait_until(fn -> :sys.get_state(info.session).data.fields[@field].marks == %{} end)
    end

    test "the session's state names the rows only of blocks with unsaved work, its base all of them" do
      with_refs = fn uid, eb_id, block_id, refs ->
        %{id: eb_id, block: %{uid: uid, id: block_id, children: [], refs: refs}}
      end

      loaded =
        Ops.from_entry_blocks([
          with_refs.("a", 1, 10, [%{id: 100, uid: "ra"}]),
          with_refs.("b", 2, 20, [%{id: 200, uid: "rb"}])
        ])

      assert map_size(loaded.row_order) == 2
      {:seeded, data} = Data.join(Data.new(1), @field, loaded, loaded)
      assert Data.state(data, @field).row_order == %{}
      # a rejoiner's lists are merged with the ones there are (`Data.merge_held/4`)
      assert data.fields[@field].base.row_order == loaded.row_order

      # a new block is saved while it has unsaved work: the state has its rows, since
      # ops made before the save name the ones their editor had
      {:ok, data} = Data.apply_op(data, @field, {:insert, "n", :end, %{}})
      data = Data.mark_save(data, @field, :saver, 0)

      saved =
        Ops.from_entry_blocks([
          with_refs.("a", 1, 10, [%{id: 100, uid: "ra"}]),
          with_refs.("b", 2, 20, [%{id: 200, uid: "rb"}]),
          with_refs.("n", 3, 30, [%{id: 300, uid: "rn"}])
        ])

      {:ok, data, []} = Data.rebase(data, @field, saved, {:client, :saver})
      assert Data.state(data, @field).row_order == %{"n" => %{"refs" => [%{"id" => 300, "uid" => "rn"}]}}
    end

    test "a save that never rebases stops keeping the op log" do
      data = Data.new(1)
      {:seeded, data} = Data.join(data, @field, rows(), rows())
      data = Data.mark_save(data, @field, :client, 0)
      {:ok, data} = Data.apply_op(data, @field, anchor("b", "x"))
      assert [_] = data.fields[@field].log

      data = Data.expire(data, 16 * 60_000)
      assert data.fields[@field].marks == %{}
      assert data.fields[@field].log == []
    end

    test "a save's rebase finds the revision it read by the saving process" do
      data = Data.new(1)
      {:seeded, data} = Data.join(data, @field, rows(), rows())
      {:ok, data} = Data.apply_op(data, @field, {:insert, "saved", :end, %{}})
      data = Data.mark_save(data, @field, :saver, 0)
      {:ok, data} = Data.apply_op(data, @field, anchor("a", "after the read"))

      saved_rows =
        Ops.from_entry_blocks([
          entry_block("a", 1, 10, [child("a1", 11)]),
          entry_block("b", 2, 20),
          entry_block("saved", 9, 90)
        ])

      {:ok, data, []} = Data.rebase(data, @field, saved_rows, {:client, :saver})
      state = Data.state(data, @field)
      assert state.statuses["saved"] == :persisted
      assert state.diffs["a"]["block"]["anchor"] == "after the read"
    end

    # A dirty rejoin between a save's read and its rebase must not clear the
    # log while keeping the save's mark: the rebase would replay nothing onto
    # the saved rows, and the op after the read and the rejoiner's work would
    # both be gone, with no conflict.
    test "a rejoin carrying work while a save is in flight keeps that work and later ops through the save's rebase" do
      base = rows()
      {:seeded, data} = Data.join(Data.new(1), @field, base, base)
      {:ok, data} = Data.apply_op(data, @field, anchor("a", "saved"))
      data = Data.mark_save(data, @field, :saver, 0)
      {:ok, data} = Data.apply_op(data, @field, anchor("a", "after the read"))

      {:ok, held} = Ops.apply_op(base, anchor("b", "rejoiner's work"))
      {{:merged, []}, data} = Data.join(data, @field, base, held)
      {:ok, data} = Data.apply_op(data, @field, {:update, "a1", %{"description" => "after the rejoin"}})

      {:ok, data, []} = Data.rebase(data, @field, base, {:client, :saver})
      state = Data.state(data, @field)
      assert state.diffs["a"]["block"]["anchor"] == "after the read"
      assert state.diffs["b"]["block"]["anchor"] == "rejoiner's work"
      assert state.diffs["a1"]["description"] == "after the rejoin"
      assert data.fields[@field].log == []
    end

    # Carrying a rejoiner's root diff onto the session merges into the root's
    # diff; replacing it would drop another editor's change to a different
    # field of that root, with no conflict.
    test "a rejoin carrying work on a root keeps the session's changes to its other fields" do
      base = rows()
      {:seeded, data} = Data.join(Data.new(1), @field, base, base)
      {:ok, data} = Data.apply_op(data, @field, {:set_field, "a", ["block", "description"], "A, after the crash", 0})

      {:ok, held} = Ops.apply_op(base, anchor("a", "held by B"))
      {{:merged, []}, data} = Data.join(data, @field, base, held)

      assert Data.state(data, @field).diffs["a"] == %{
               "block" => %{"description" => "A, after the crash", "anchor" => "held by B"}
             }
    end

    # A cell edit names its row in a list skeleton taken when it was made, so
    # the rejoiner's diff carries the rows as it had them. Rows the session
    # added or removed since stay that way.
    test "a rejoin carrying a row edit keeps the rows the session added and removed" do
      base = rows()
      {:seeded, data} = Data.join(Data.new(1), @field, base, base)
      rows_then = [row(5), row(7)]
      added = %{"sync_uid" => "new", "cols" => "A's row"}

      {:ok, data} =
        Data.apply_op(
          data,
          @field,
          {:set_field, "a", ["block", "table_rows"], {:list, rows_then, [row(5), added]}, 0}
        )

      cell = ["block", {:at, "table_rows", {"sync_uid", "r5"}, rows_then}, "cols"]
      {:ok, held} = Ops.apply_op(base, {:set_field, "a", cell, "B's cell", 0})
      {{:merged, []}, data} = Data.join(data, @field, base, held)

      assert Data.state(data, @field).diffs["a"]["block"]["table_rows"] == [row(5, %{"cols" => "B's cell"}), added]
    end

    # Replaying the rejoiner's list as it held it, onto rows that now include
    # a row the save wrote, would make the next save delete that row.
    test "a save's rebase replays a rejoin with the rows the merge kept" do
      base = Ops.from_entry_blocks([entry_block("a", 1, 10), entry_block("b", 2, 20)])
      {:seeded, data} = Data.join(Data.new(1), @field, base, base)
      rows_then = [row(5)]
      added = %{"sync_uid" => "new", "cols" => "A's row"}

      {:ok, data} =
        Data.apply_op(
          data,
          @field,
          {:set_field, "a", ["block", "table_rows"], {:list, rows_then, rows_then ++ [added]}, 0}
        )

      data = Data.mark_save(data, @field, :saver, 0)

      cell = ["block", {:at, "table_rows", {"sync_uid", "r5"}, rows_then}, "cols"]
      {:ok, held} = Ops.apply_op(base, {:set_field, "a", cell, "B's cell", 0})
      {{:merged, []}, data} = Data.join(data, @field, base, held)

      saved =
        Ops.from_entry_blocks([
          %{
            id: 1,
            block: %{uid: "a", id: 10, children: [], table_rows: [%{id: 5, sync_uid: "r5"}, %{id: 8, sync_uid: "new"}]}
          },
          entry_block("b", 2, 20)
        ])

      {:ok, data, []} = Data.rebase(data, @field, saved, {:client, :saver})
      {:ok, params} = Ops.materialize_root(Data.state(data, @field), "a")
      assert [%{"id" => 5, "cols" => "B's cell"}, %{"id" => 8}] = params["block"]["table_rows"]
    end

    # Holding the merged lists whole, the replayed rejoin would bring the rows
    # the save had just written back as unsaved work.
    test "a save's rebase replays a rejoin without making the saved rows unsaved" do
      base = rows_with(table_rows: [5, 6])
      {:seeded, data} = Data.join(Data.new(1), @field, base, base)
      rows_then = [row(5), row(6)]

      {:ok, data} =
        Data.apply_op(
          data,
          @field,
          {:set_field, "a", ["block", {:at, "table_rows", {"sync_uid", "r5"}, rows_then}, "cols"], "saved by A", 0}
        )

      data = Data.mark_save(data, @field, :saver, 0)

      {:ok, held} =
        Ops.apply_op(
          base,
          {:set_field, "a", ["block", {:at, "table_rows", {"sync_uid", "r6"}, rows_then}, "cols"], "B's cell", 0}
        )

      {{:merged, []}, data} = Data.join(data, @field, base, held)

      {:ok, data, []} = Data.rebase(data, @field, base, {:client, :saver})

      assert Data.state(data, @field).diffs["a"]["block"]["table_rows"] == [
               row(5),
               row(6, %{"cols" => "B's cell"})
             ]
    end

    # A row that was new to the rejoiner, and that a save has given an ID since
    test "a save's rebase replays a rejoiner's change to a row it held as a new one" do
      old = rows_with(table_rows: [5])
      base = rows_with(table_rows: [5, 8])
      {:ok, seed} = Ops.apply_op(base, anchor("a", "A, saving"))
      {:seeded, data} = Data.join(Data.new(1), @field, base, seed)
      data = Data.mark_save(data, @field, :saver, 0)

      {:ok, held} =
        Ops.apply_op(
          old,
          {:update, "a", %{"block" => %{"table_rows" => [row(5), %{"sync_uid" => "r8", "cols" => "B"}]}}}
        )

      {{:merged, []}, data} = Data.merge_held(data, @field, held, old)

      {:ok, data, []} = Data.rebase(data, @field, base, {:client, :saver})
      {:ok, params} = Ops.materialize_root(Data.state(data, @field), "a")
      assert [%{"id" => 5}, %{"id" => 8, "cols" => "B"}] = params["block"]["table_rows"]
    end

    # A row inside a row the rejoiner removed stays removed through the
    # save's replay, though the session changed it before the save read.
    test "a save's rebase replays a rejoin's removal inside a row" do
      base = rows_with(table_rows: [5])
      {:seeded, data} = Data.join(Data.new(1), @field, base, base)
      vars_then = [%{"id" => 51, "key" => "one"}, %{"id" => 52, "key" => "two"}]

      at_two = [
        "block",
        {:at, "table_rows", {"sync_uid", "r5"}, [row(5)]},
        {:at, "vars", {"key", "two"}, vars_then},
        "value"
      ]

      {:ok, data} = Data.apply_op(data, @field, {:set_field, "a", at_two, "A, saving", 0})
      data = Data.mark_save(data, @field, :saver, 0)

      {:ok, held} =
        Ops.apply_op(
          base,
          {:update, "a", %{"block" => %{"table_rows" => [row(5, %{"vars" => [Map.put(hd(vars_then), "value", "B")]})]}}}
        )

      {{:merged, []}, data} = Data.join(data, @field, base, held)
      assert [%{"id" => 5, "vars" => [_]}] = Data.state(data, @field).diffs["a"]["block"]["table_rows"]

      {:ok, data, []} = Data.rebase(data, @field, base, {:client, :saver})

      assert [%{"id" => 5, "vars" => [%{"id" => 51, "value" => "B"}]}] =
               Data.state(data, @field).diffs["a"]["block"]["table_rows"]
    end

    # Maps inside a row are not passed through as the rejoiner had them: the
    # rows of a list in one (a gallery's objects) the session added are kept
    # through the save's replay.
    test "a save's rebase replays a rejoin with the rows of a list in a map inside a row" do
      base = rows_with(refs: [3])
      {:seeded, data} = Data.join(Data.new(1), @field, base, base)

      ref = fn objects ->
        objects = for object <- objects, do: Map.put(object, "uid", "g#{object["id"]}")
        %{"block" => %{"refs" => [%{"id" => 3, "uid" => "r3", "gallery" => %{"gallery_objects" => objects}}]}}
      end

      {:ok, data} =
        Data.apply_op(data, @field, {:update, "a", ref.([%{"id" => 51}, %{"id" => 52, "caption" => "A"}, %{"id" => 53}])})

      data = Data.mark_save(data, @field, :saver, 0)

      {:ok, held} =
        Ops.apply_op(base, {:update, "a", ref.([%{"id" => 51, "caption" => "B"}, %{"id" => 52}, %{"id" => 53}])})

      {{:merged, []}, data} = Data.join(data, @field, base, held)

      {:ok, data, []} = Data.rebase(data, @field, base, {:client, :saver})

      assert [%{"gallery" => %{"gallery_objects" => [%{"id" => 51, "caption" => "B"}, %{"id" => 52}, %{"id" => 53}]}}] =
               Data.state(data, @field).diffs["a"]["block"]["refs"]
    end

    # A list with two items named alike is taken whole by the merge, so the
    # log must not index it by identity either.
    test "a save's rebase replays a rejoiner's list with items named alike as it had it" do
      base = rows_with(vars: [5])
      {:seeded, data} = Data.join(Data.new(1), @field, base, base)
      {:ok, data} = Data.apply_op(data, @field, anchor("a", "A, saving"))
      data = Data.mark_save(data, @field, :saver, 0)

      options = [%{"value" => "1", "label" => "One"}, %{"value" => "1", "label" => "Also one"}]

      {:ok, held} =
        Ops.apply_op(base, {:update, "a", %{"block" => %{"vars" => [%{"id" => 5, "key" => "r5", "options" => options}]}}})

      {{:merged, []}, data} = Data.join(data, @field, base, held)

      {:ok, data, []} = Data.rebase(data, @field, base, {:client, :saver})
      assert [%{"id" => 5, "options" => ^options}] = Data.state(data, @field).diffs["a"]["block"]["vars"]
    end

    # A rejoin as `BlockField.rejoin_session/1` makes it: with the rows the
    # editor loaded, not read again. Their blocks are the session's, so the
    # session takes the editor's work, but a row may have been saved since.
    defp table_rows_of(ids),
      do:
        Ops.from_entry_blocks([
          %{
            id: 1,
            block: %{
              uid: "a",
              id: 10,
              children: [],
              table_rows: Enum.map(ids, fn {id, sync} -> %{id: id, sync_uid: sync} end)
            }
          },
          entry_block("b", 2, 20)
        ])

    defp save_rows(session, ops, saved) do
      Enum.each(Enum.with_index(ops, 1), fn {op, seq} -> EditSession.submit(session, @field, op, seq) end)
      {:ok, _} = EditSession.fetch(session, @field, purpose: :save)
      {:ok, _} = EditSession.rebase(session, @field, saved, :own_save)
    end

    # As `BlockField.join_session/2` does: rows that are not the session's
    # are read again (`rows_now`), and the join moves the session onto them.
    defp rejoin_with_stale_rows(ref, loaded, held, rows_now \\ nil) do
      Task.await(
        Task.async(fn ->
          case EditSession.join(ref, @field, {loaded, held}) do
            {:error, :base_mismatch} when rows_now != nil ->
              EditSession.join(ref, @field, {rows_now, held}, rebase: true, held_base: loaded)

            result ->
              result
          end
        end)
      )
    end

    # A new row the rejoiner held, which a save has since given an id, must
    # not come in twice (or be deleted and inserted again).
    test "a rejoin matches a new row it held with the row a save made of it" do
      ref = new_ref()
      loaded = table_rows_of([{5, "r5"}])
      rows_then = [row(5)]

      add = fn cols ->
        {:set_field, "a", ["block", "table_rows"],
         {:list, rows_then, rows_then ++ [%{"sync_uid" => "new", "cols" => cols}]}, 0}
      end

      {:ok, a} = EditSession.join(ref, @field, {loaded, loaded})
      saved = table_rows_of([{5, "r5"}, {8, "new"}])
      save_rows(a.session, [add.("A")], saved)

      {:ok, held} = Ops.apply_op(loaded, add.("B"))
      assert {:ok, %{state: state}} = rejoin_with_stale_rows(ref, loaded, held, saved)

      {:ok, params} = Ops.materialize_root(state, "a")
      assert [%{"id" => 5}, %{"id" => 8, "cols" => "B"}] = params["block"]["table_rows"]
    end

    # In a session seeded from the rows after the save, the rejoiner's new
    # row is still matched with the row the save made of it, not only the
    # rows of blocks with unsaved work.
    test "a rejoin matches a new row it held with a saved row, in a session seeded after the save" do
      ref = new_ref()
      loaded = table_rows_of([{5, "r5"}])
      rows_then = [row(5)]

      # C seeds the replaced session from the rows A's save wrote
      saved = table_rows_of([{5, "r5"}, {8, "new"}])
      {:ok, _} = EditSession.join(ref, @field, {saved, saved})

      add =
        {:set_field, "a", ["block", "table_rows"],
         {:list, rows_then, rows_then ++ [%{"sync_uid" => "new", "cols" => "B"}]}, 0}

      {:ok, held} = Ops.apply_op(loaded, add)
      assert {:ok, %{state: state}} = rejoin_with_stale_rows(ref, loaded, held, saved)

      {:ok, params} = Ops.materialize_root(state, "a")
      assert [%{"id" => 5}, %{"id" => 8, "cols" => "B"}] = params["block"]["table_rows"]
    end

    # Naming the row as the rejoiner did, the save's replay of that rejoin
    # would log it without the rejoiner's change.
    test "a save's rebase keeps a late rejoiner's change to a row a save made of its new row" do
      ref = new_ref()
      loaded = table_rows_of([{5, "r5"}])
      rows_then = [row(5)]
      saved = table_rows_of([{5, "r5"}, {8, "new"}])

      {:ok, c} = EditSession.join(ref, @field, {saved, saved})
      EditSession.submit(c.session, @field, anchor("b", "C, saving"), 1)
      {:ok, _} = EditSession.fetch(c.session, @field, purpose: :save)

      add =
        {:set_field, "a", ["block", "table_rows"],
         {:list, rows_then, rows_then ++ [%{"sync_uid" => "new", "cols" => "B"}]}, 0}

      {:ok, held} = Ops.apply_op(loaded, add)
      assert {:ok, _} = rejoin_with_stale_rows(ref, loaded, held, saved)

      assert {:ok, %{state: state}} = EditSession.rebase(c.session, @field, saved, :own_save)
      {:ok, params} = Ops.materialize_root(state, "a")
      assert [%{"id" => 5}, %{"id" => 8, "cols" => "B"}] = params["block"]["table_rows"]
    end

    # A join compares rows, not blocks only: otherwise an editor with older
    # rows (that never read a save's added row) could seed or join a session
    # as if its rows were the session's, and a later rejoin would merge
    # against them.
    test "a joiner whose rows differ from the session's in their rows reads them again" do
      ref = new_ref()
      old_rows = table_rows_of([{5, "r5"}])
      saved = table_rows_of([{5, "r5"}, {8, "r8"}])

      # B, still on the rows before A's save, seeds a replacement session
      {:ok, _} = EditSession.join(ref, @field, {old_rows, old_rows})

      # C loaded the saved rows and changed row 8
      cell = ["block", {:at, "table_rows", {"sync_uid", "r8"}, [row(5), row(8)]}, "cols"]
      {:ok, held} = Ops.apply_op(saved, {:set_field, "a", cell, "C's cell", 0})
      assert {:error, :base_mismatch} = rejoin_with_stale_rows(ref, saved, held)

      # it reads the rows again (the same) and moves the session onto them
      assert {:ok, %{state: state}} =
               Task.await(
                 Task.async(fn -> EditSession.join(ref, @field, {saved, held}, rebase: true, held_base: saved) end)
               )

      {:ok, params} = Ops.materialize_root(state, "a")
      assert [%{"id" => 5}, %{"id" => 8, "cols" => "C's cell"}] = params["block"]["table_rows"]
    end

    test "a new block two rejoiners hold that a fresh session did not have is there once" do
      ref = new_ref()
      base = rows()
      {:ok, _} = EditSession.join(ref, @field, {base, base})
      {:ok, held} = Ops.apply_op(base, {:insert, "n", 1, %{"block" => %{"uid" => "n", "description" => "same"}}})

      for _editor <- [:a, :b] do
        assert {:ok, info} = rejoin_with_stale_rows(ref, base, held)
        assert info.rescues == []
        assert info.state.order == ["a", "n", "b"]
      end
    end

    # An editor who never changed a new block, coming back after the one who
    # did, holds the older version.
    test "a rejoiner that did not change a new block itself leaves it as the session has it" do
      ref = new_ref()
      base = rows()
      insert = fn text -> {:insert, "n", 1, %{"block" => %{"uid" => "n", "description" => text}}} end
      {:ok, seed} = Ops.apply_op(base, insert.("B's change"))
      {:ok, _} = EditSession.join(ref, @field, {base, seed})

      {:ok, held} = Ops.apply_op(base, insert.("as it was"))
      {:ok, held} = Ops.apply_op(held, anchor("a", "A's own work"))
      assert {:ok, info} = rejoin_with_stale_rows(ref, base, held)
      assert info.rescues == []
      assert info.state.diffs["n"]["block"]["description"] == "B's change"
    end

    test "a rejoiner holding the same version of a new block as the session brings its other work" do
      ref = new_ref()
      base = rows()
      {:ok, held} = Ops.apply_op(base, {:insert, "n", 1, %{"block" => %{"uid" => "n", "description" => "same"}}})
      {:ok, _} = EditSession.join(ref, @field, {base, held})
      {:ok, held} = Ops.apply_op(held, anchor("a", "B's other work"))

      assert {:ok, info} = rejoin_with_stale_rows(ref, base, held)
      assert info.rescues == []
      assert info.state.diffs["a"]["block"]["anchor"] == "B's other work"
    end

    test "a rejoin carrying work after a save's read is kept by that save's rebase, on the session" do
      ref = new_ref()
      Phoenix.PubSub.subscribe(Brando.pubsub(), ref.topic)
      base = rows()

      # The session was replaced; A came back first and seeded it.
      {:ok, a} = EditSession.join(ref, @field, {base, base})
      session = a.session
      EditSession.submit(session, @field, anchor("a", "saved by A"), 1)
      {:ok, %{state: read}} = EditSession.fetch(session, @field, purpose: :save)
      assert read.diffs["a"]["block"]["anchor"] == "saved by A"

      # C types while A's save runs; then B handles the session's exit late
      # and comes back with work it held.
      c =
        Task.async(fn ->
          {:ok, _} = EditSession.join(ref, @field, {base, base})
          EditSession.submit(session, @field, {:update, "a1", %{"description" => "C, during the save"}}, 1)
          EditSession.fetch(session, @field)
        end)

      {:ok, _} = Task.await(c)
      {:ok, held} = Ops.apply_op(base, anchor("b", "held by B"))
      {:ok, b} = Task.await(Task.async(fn -> EditSession.join(ref, @field, {base, held}) end))
      assert b.state.diffs["b"]["block"]["anchor"] == "held by B"

      # the rows A wrote: same blocks, its change is in them now
      assert {:ok, after_save} = EditSession.rebase(session, @field, rows(), :own_save)

      for state <- [after_save.state, elem(session_state(ref), 0)] do
        assert state.diffs["a"] in [nil, %{}]
        assert state.diffs["a1"]["description"] == "C, during the save"
        assert state.diffs["b"]["block"]["anchor"] == "held by B"
      end

      assert_receive {:edit_session, @field, %{kind: :rebase, reason: :saved, rescues: []}}
    end
  end

  # Follow-up, round 2: who brings back unsaved work in blocks a write
  # removed. The session asks one editor per removed block, never the one
  # whose own write or join caused the rebase, and asks the next one if it
  # does not answer or leaves.
  describe "rescues" do
    setup do
      put_test_env(EditSession, grace_period: 0, rescue_timeout: 500)
    end

    defp without_b, do: Ops.from_entry_blocks([entry_block("a", 1, 10, [child("a1", 11)])])

    # `p1` worked in "b", `p2` is here too; then the rows lose "b".
    defp removed_with_work do
      ref = new_ref()
      Phoenix.PubSub.subscribe(Brando.pubsub(), ref.topic)
      {p1, info} = editor(ref)
      {p2, _} = editor(ref)
      send(p1, {:local, anchor("b", "p1's work")})
      assert_receive {:edit_session, @field, %{kind: :op, origin: {^p1, _}}}
      {ref, info.session, p1, p2}
    end

    test "the editor who worked in the block is asked, and everyone hears once the copy is there" do
      {_ref, session, p1, _p2} = removed_with_work()
      {:ok, _} = EditSession.rebase(session, @field, without_b(), :carry)

      assert_receive {:edit_session, @field, %{kind: :rebase, rescues: [pending]}}
      assert %{group: "b", kept: "b-kept", uids: ["b"], rescuer: ^p1, owners: [^p1], orphan?: false} = pending

      send(p1, {:local, {:insert, "b-kept", :end, %{}}})
      assert_receive {:edit_session, @field, %{kind: :rescued, group: "b", ok?: true, owners: [^p1], orphan?: false}}
    end

    test "an editor who says it is done without the copy there is replaced by the next" do
      {_ref, session, p1, p2} = removed_with_work()
      {:ok, _} = EditSession.rebase(session, @field, without_b(), :carry)
      assert_receive {:edit_session, @field, %{kind: :rebase, rescues: [%{rescuer: ^p1}]}}

      # the insert was turned away (its parent went meanwhile, say)
      :ok = GenServer.cast(session, {:rescued, p1, @field, "b"})
      assert_receive {:edit_session, @field, %{kind: :rescue, group: "b", rescuer: ^p2}}
    end

    test "an editor who does not answer in time is replaced by the next" do
      {ref, session, p1, p2} = removed_with_work()
      {:ok, _} = EditSession.rebase(session, @field, without_b(), :carry)
      assert_receive {:edit_session, @field, %{kind: :rebase, rescues: [%{rescuer: ^p1}]}}

      # one who joins after the work was removed never saw it, and is not told
      {late, _} = editor(ref, without_b())

      assert_receive {:edit_session, @field, %{kind: :rescue, group: "b", rescuer: ^p2}}
      send(p2, {:local, {:insert, "b-kept", :end, %{}}})
      assert_receive {:edit_session, @field, %{kind: :rescued, group: "b", ok?: true, present: present}}
      assert Enum.sort(present) == Enum.sort([p1, p2])
      refute late in present
    end

    test "a slow editor's copy landing after the next was asked counts, and no failure follows" do
      {_ref, session, p1, p2} = removed_with_work()
      {:ok, _} = EditSession.rebase(session, @field, without_b(), :carry)
      assert_receive {:edit_session, @field, %{kind: :rebase, rescues: [%{rescuer: ^p1}]}}
      assert_receive {:edit_session, @field, %{kind: :rescue, rescuer: ^p2}}

      # p2 has no copy to make; p1's insert lands late
      :ok = GenServer.cast(session, {:rescued, p2, @field, "b"})
      send(p1, {:local, {:insert, "b-kept", :end, %{}}})
      assert_receive {:edit_session, @field, %{kind: :rescued, group: "b", ok?: true}}
      refute_receive {:edit_session, @field, %{kind: :rescued, ok?: false}}, 1_200
    end

    test "an editor who leaves is replaced at once, and with nobody left the work is reported lost" do
      {ref, session, p1, p2} = removed_with_work()
      # one who may only look keeps the session open, and cannot be asked
      {_watcher, _} = editor(ref, rows(), read_only: true)
      {:ok, _} = EditSession.rebase(session, @field, without_b(), :carry)
      assert_receive {:edit_session, @field, %{kind: :rebase, rescues: [%{rescuer: ^p1}]}}

      unlink_and_kill(p1)
      assert_receive {:edit_session, @field, %{kind: :rescue, group: "b", rescuer: ^p2}}

      unlink_and_kill(p2)
      assert_receive {:edit_session, @field, %{kind: :rescued, group: "b", ok?: false, orphan?: false}}
    end

    # The origin of an outside write is asked too; otherwise the only editor,
    # activating a revision from its own drawer, would lose its work in a
    # block the revision lacks without a word.
    test "an editor whose own process wrote outside the editor is asked too" do
      ref = new_ref()
      Phoenix.PubSub.subscribe(Brando.pubsub(), ref.topic)
      {:ok, info} = EditSession.join(ref, @field, {rows(), rows()}, user_id: 1)
      EditSession.submit(info.session, @field, anchor("b", "my work"), 1)
      assert_receive {:edit_session, @field, %{kind: :op}}
      me = self()

      # what `sync_saved/1` does from the same process after the write
      {:ok, _} = EditSession.rebase(info.session, @field, without_b(), :carry)
      assert_receive {:edit_session, @field, %{kind: :rebase, rescues: [%{group: "b", rescuer: ^me}]}}
    end

    test "when nobody can bring the work back, those it concerns are told at once" do
      ref = new_ref()
      Phoenix.PubSub.subscribe(Brando.pubsub(), ref.topic)
      {:ok, info} = EditSession.join(ref, @field, {rows(), rows()}, user_id: 1)
      EditSession.submit(info.session, @field, anchor("b", "my work"), 1)
      assert_receive {:edit_session, @field, %{kind: :op}}
      me = self()

      # the replica's own rebase: it moves on with the reply, and is the only editor
      {:ok, _} = EditSession.rebase(info.session, @field, without_b(), :carry, replica: true)
      assert_receive {:edit_session, @field, %{kind: :rebase, rescues: []}}
      assert_receive {:edit_session, @field, %{kind: :rescued, group: "b", ok?: false, owners: [^me]}}
    end

    test "the editor whose join removed the block is never asked: its replica moved on with the reply" do
      ref = new_ref()
      Phoenix.PubSub.subscribe(Brando.pubsub(), ref.topic)
      {other, _} = editor(ref)
      {gone, _} = editor(ref)
      send(gone, {:local, anchor("b", "work of an editor who left")})
      assert_receive {:edit_session, @field, %{kind: :op, origin: {^gone, _}}}
      unlink_and_kill(gone)

      # a joiner whose newer rows lack "b"
      {joiner, _} = editor(ref, without_b(), rebase: true)
      assert_receive {:edit_session, @field, %{kind: :rebase, origin: ^joiner, rescues: [pending]}}
      assert %{group: "b", rescuer: ^other, orphan?: true} = pending
    end

    test "work in two children of one removed block is one group, brought back by one editor" do
      ref = new_ref()
      Phoenix.PubSub.subscribe(Brando.pubsub(), ref.topic)
      two = Ops.from_entry_blocks([entry_block("a", 1, 10, [child("a1", 11), child("a2", 12)]), entry_block("b", 2, 20)])
      {p1, info} = editor(ref, two)
      {p2, _} = editor(ref, two)
      send(p1, {:local, {:update, "a1", %{"description" => "p1"}}})
      send(p2, {:local, {:update, "a2", %{"description" => "p2"}}})
      assert_receive {:edit_session, @field, %{kind: :op, origin: {^p1, _}}}
      assert_receive {:edit_session, @field, %{kind: :op, origin: {^p2, _}}}

      {:ok, _} = EditSession.rebase(info.session, @field, Ops.from_entry_blocks([entry_block("b", 2, 20)]), :carry)
      assert_receive {:edit_session, @field, %{kind: :rebase, rescues: [pending]}}
      assert %{group: "a", rescuer: rescuer, owners: owners} = pending
      assert Enum.sort(pending.uids) == ["a1", "a2"]
      assert Enum.sort(owners) == Enum.sort([p1, p2])
      assert rescuer in [p1, p2]
    end

    # A proposal removes "b", "b" is brought back as "b-kept", the proposal
    # is undone so "b" returns while "b-kept" stays, and the editor works in
    # "b" again before another write removes it. If the earlier copy settled
    # the new rescue at once, nothing would be inserted, the new work would be
    # lost and everyone would hear it was back.
    test "a group removed again while its earlier copy is still there gets a copy of its own" do
      {_ref, session, p1, p2} = removed_with_work()
      send(p1, {:local, {:insert, "b-kept", :end, %{}}})
      assert_receive {:edit_session, @field, %{kind: :op, origin: {^p1, _}}}

      {:ok, _} = EditSession.rebase(session, @field, without_b(), :carry)
      assert_receive {:edit_session, @field, %{kind: :rebase, rescues: [%{group: "b", kept: "b-kept-2", rescuer: ^p1}]}}

      # any op settles nothing while the new copy is missing
      send(p2, {:local, anchor("a", "unrelated")})
      assert_receive {:edit_session, @field, %{kind: :op, origin: {^p2, _}}}
      refute_receive {:edit_session, @field, %{kind: :rescued}}, 100

      send(p1, {:local, {:insert, "b-kept-2", :end, %{}}})
      assert_receive {:edit_session, @field, %{kind: :rescued, group: "b", ok?: true}}
    end

    test "a copy whose blocks would take a uid an earlier copy has takes the next suffix" do
      ref = new_ref()
      Phoenix.PubSub.subscribe(Brando.pubsub(), ref.topic)
      {p1, info} = editor(ref)
      {_watcher, _} = editor(ref, rows(), read_only: true)
      # an earlier copy of "a1" is here; "a" itself has none
      send(p1, {:local, {:insert, "a1-kept", :end, %{}}})
      send(p1, {:local, {:update, "a1", %{"description" => "p1"}}})
      assert_receive {:edit_session, @field, %{kind: :op, origin: {^p1, 2}}}

      {:ok, _} = EditSession.rebase(info.session, @field, Ops.from_entry_blocks([entry_block("b", 2, 20)]), :carry)
      assert_receive {:edit_session, @field, %{kind: :rebase, rescues: [%{group: "a", kept: "a-kept-2"}]}}
    end
  end

  # The flake hunt: an editor whose session was killed rejoins as soon as
  # its :DOWN arrives, which can be before the Registry has dropped the dead
  # session. The lookup returned the dead pid, the join's retry did too,
  # and the LiveView crashed.
  test "a session killed a moment ago is replaced, even before the registry has noticed" do
    ref = new_ref()
    {:ok, info} = EditSession.join(ref, @field, {rows(), rows()})
    partition = Module.concat(Brando.EditSession.Registry, "PIDPartition0")
    assert is_pid(Process.whereis(partition))

    # the registry cannot clean up while it is suspended
    :sys.suspend(partition)

    try do
      Process.exit(info.session, :kill)
      wait_until(fn -> not Process.alive?(info.session) end)
      assert EditSession.whereis(ref) == nil
      assert {:ok, rejoined} = EditSession.join(ref, @field, {rows(), rows()})
      assert rejoined.session != info.session
    after
      :sys.resume(partition)
    end
  end

  # The pending version of a synchronized translation the session's unsaved
  # state is built on (#3760): one value for every form in the entry, so
  # entry fields and block fields load the same one. Its changes are made from
  # it each time (`BlockField.Ground`), and never carried.
  describe "the pending version" do
    defp version_ref do
      ref = new_ref()
      Phoenix.PubSub.subscribe(Brando.pubsub(), ref.topic)
      ref
    end

    # `base` with the description that version `version` has for `b`
    defp over(version, base \\ rows()) do
      {:ok, ops} = Ops.apply_op(base, described("b", "Version #{version}"), Authors.operation(nil, nil, "version"))
      {version, ops}
    end

    defp described(uid, text), do: {:set_field, uid, ["block", "description"], text, nil}
    defp description(%Ops{diffs: diffs}, uid), do: get_in(diffs, [uid, "block", "description"])

    defp join_over(ref, {_version, ops} = over, opts \\ []),
      do: EditSession.join(ref, @field, {rows(), ops}, [held_base: ops, over: over] ++ opts)

    test "a field begins with the version the first page brings, also one that only looks" do
      for opts <- [[], [read_only: true]] do
        ref = version_ref()
        assert EditSession.version(ref) == :unset
        assert {:ok, %{state: state}} = join_over(ref, over(7), opts)
        assert {description(state, "b"), EditSession.version(ref)} == {"Version 7", 7}
        assert_receive {:edit_session_version, 7}
      end
    end

    # It puts the session on the version there is now, and tries again (`on_version/3`)
    test "a page that comes with another version than the session's can't join" do
      ref = version_ref()
      {:ok, _info} = join_over(ref, over(7))
      assert join_over(ref, over(9)) == {:error, :base_mismatch}
      assert {:ok, %{state: state}} = join_over(ref, over(7))
      assert {description(state, "b"), EditSession.version(ref)} == {"Version 7", 7}
    end

    test "no version is a version: a translation without one" do
      ref = version_ref()
      {:ok, _info} = join_over(ref, {nil, rows()})
      assert EditSession.version(ref) == nil
      assert join_over(ref, over(9)) == {:error, :base_mismatch}
    end

    test "a field that is without a version is put on it first" do
      ref = version_ref()
      {:ok, info} = EditSession.join(ref, @field, {rows(), rows()})
      EditSession.submit(info.session, @field, anchor("a", "typed"), 1)
      assert join_over(ref, over(7), rebase: true) == {:error, :base_mismatch}
      assert EditSession.version(ref) == :unset
    end

    test "a field can't begin with another version than the others have" do
      ref = version_ref()
      {:ok, _info} = join_over(ref, over(7))
      {version, ops} = over(9)
      join = &EditSession.join(ref, :notes, {rows(), ops}, held_base: ops, over: {&1, ops})
      assert join.(version) == {:error, :base_mismatch}
      assert {:ok, _info} = join.(7)
    end

    # Nobody had begun on it, so a save that runs has read none of it
    test "what a page brings back whole while a save runs is there after it" do
      block = fn uid, id, children ->
        %Block{uid: uid, id: id, children: children, refs: [], vars: [], table_rows: [], block_identifiers: []}
      end

      stored = [%{id: 1, block: block.("a", 10, [block.("a1", 11, [])])}, %{id: 2, block: block.("b", 20, [])}]
      {7, ops} = over = over(7)
      {9, after_it} = over(9)
      ref = version_ref()
      {:ok, %{session: session}} = join_over(ref, over)
      {:ok, _} = EditSession.fetch(session, @field, purpose: :save)
      {:ok, held} = Ops.apply_op(ops, anchor("a", "brought"), Authors.operation(:ann, :default, "ann:1"))
      ann = Task.async(fn -> EditSession.join(ref, @field, {rows(), held}, held_base: ops, over: over) end)
      {:ok, _} = Task.await(ann)

      ground = %{Ground.stored(stored) | version: 9, ops: after_it}
      {:ok, %{state: state}} = EditSession.rebase(session, @field, ground, :own_save)
      assert {description(state, "b"), get_in(state.diffs, ["a", "block", "anchor"])} == {"Version 9", "brought"}
    end

    test "the forms hear of one that the session can't be put on, and whoever computed it does" do
      # No entry of that kind has such an id, so its blocks can't be read
      entry = %Brando.SyncTest.Article{id: "none"}
      ref = EditSession.ref_for(entry)
      Phoenix.PubSub.subscribe(Brando.pubsub(), ref.topic)
      {:ok, _info} = EditSession.join(ref, :blocks, {rows(), rows()}, held_base: rows(), over: {7, rows()})
      assert_receive {:edit_session_version, 7}
      assert {:error, %Ecto.Query.CastError{}} = EditSession.version_computed(entry, 9)
      assert_receive {:edit_session_version, 9}
    end

    test "it is not carried, whatever a page without one brings" do
      ref = version_ref()
      {:ok, _info} = join_over(ref, over(7))
      other = Ops.from_entry_blocks([entry_block("b", 2, 20)])
      assert EditSession.join(ref, @field, {other, other}, rebase: true) == {:error, :base_mismatch}
    end

    test "a save moves every form to the version there is after it, and what was typed since stays" do
      ref = version_ref()
      {:ok, info} = join_over(ref, over(7), user_id: :ann)
      assert_receive {:edit_session_version, 7}
      {:ok, _} = EditSession.fetch(info.session, @field, purpose: :save)
      EditSession.submit(info.session, @field, anchor("a", "typed"), 1)

      assert {:ok, %{state: state}} = EditSession.rebase(info.session, @field, rows(), :own_save, over: over(9))
      assert {description(state, "b"), get_in(state.diffs, ["a", "block", "anchor"])} == {"Version 9", "typed"}
      assert_receive {:edit_session_version, 9}
    end

    # The version after the save can be without the block, whatever is stored
    test "what somebody does during a save in a block that is gone after it is told" do
      without_b = fn version ->
        {:ok, ops} = Ops.apply_op(rows(), {:delete, "b"}, Authors.operation(nil, nil, "version"))
        {version, ops}
      end

      ref = version_ref()
      {:ok, info} = join_over(ref, over(7), user_id: :ann)
      {:ok, _} = EditSession.fetch(info.session, @field, purpose: :save)
      EditSession.submit(info.session, @field, anchor("b", "typed"), 1)
      {:ok, _} = EditSession.rebase(info.session, @field, rows(), :own_save, over: without_b.(9))
      assert_receive {:edit_session, @field, %{kind: :rescued, uids: ["b"], ok?: false}}
      assert_receive {:edit_session, @field, %{kind: :rebase, state: state}}
      refute Ops.known?(state, "b")
    end

    test "without a record of what the save read, the saver has to say what is unsaved" do
      ref = version_ref()
      {:ok, info} = join_over(ref, over(7), user_id: :ann)
      EditSession.submit(info.session, @field, described("b", "Ann"), 1)
      assert EditSession.rebase(info.session, @field, rows(), :own_save, over: over(9)) == {:error, :unmarked}
    end

    test "without a session there is none" do
      assert EditSession.version(new_ref()) == :unset
    end

    # An event the browser sent before the form caught up carries the ticks
    # of the version it showed then (`Form.Translation.put_acknowledged/2`):
    # they are not taken for the version the form holds now.
    test "review ticks sent for another version than the form holds are not taken" do
      socket = %Phoenix.LiveView.Socket{
        assigns: %{__changed__: %{}, translation: %{acknowledged: [], applied_version_id: 9}}
      }

      params = fn version -> %{"translation_review" => %{"version_id" => version, "acknowledged" => ["title"]}} end

      stale = BrandoAdmin.Components.Form.Translation.put_acknowledged(socket, params.("7"))
      assert stale.assigns.translation.acknowledged == []

      current = BrandoAdmin.Components.Form.Translation.put_acknowledged(socket, params.("9"))
      assert current.assigns.translation.acknowledged == ["title"]
    end
  end

  describe "tenancy" do
    setup do
      put_test_env(:tenancy_mode, :multi)
      on_exit(fn -> Tenant.put_prefix(nil) end)
      :ok
    end

    # A site as it is without environments: nobody replaces its content
    defp open_site(prefix) do
      Tenant.put_prefix(prefix)
      EditSession.put_content({:ok, nil})
    end

    test "content that replaced another under the same prefix has sessions of its own" do
      id = Ecto.UUID.generate()
      open_site("tenant_acme_production")
      before = EditSession.ref(Brando.Pages.Page, id)
      EditSession.put_content({:ok, Ecto.UUID.generate()})
      {:ok, %{session: session}} = EditSession.join(before, @field, {rows(), rows()})

      assert EditSession.whereis(before) == session
      assert EditSession.whereis(EditSession.ref(Brando.Pages.Page, id)) == nil
    end

    test "a block that two working copies bring back is each one's own" do
      put_test_env(EditSession, rescue_timeout: 500)

      kept =
        for content <- [nil, Ecto.UUID.generate()],
            [one, other] = [Ecto.UUID.generate(), Ecto.UUID.generate()],
            # The address of one can be shared
            {user, id} <- [{2, one}, {2, other}, {3, one}] do
          open_site("tenant_acme_production")
          EditSession.put_content({:ok, content})
          ref = EditSession.copy_ref(%Brando.Pages.Page{id: 1}, user, id)
          Phoenix.PubSub.subscribe(Brando.pubsub(), ref.topic)
          {editor, %{session: session}} = editor(ref)
          send(editor, {:local, anchor("b", "In the copy")})
          assert_receive {:edit_session, @field, %{kind: :op, origin: {^editor, _}}}
          rows = Ops.from_entry_blocks([entry_block("a", 1, 10, [child("a1", 11)])])
          {:ok, _} = EditSession.rebase(session, @field, rows, :carry)
          assert_receive {:edit_session, @field, %{kind: :rebase, rescues: [%{kept: "b-kept" <> _ = kept}]}}
          kept
        end

      assert length(Enum.uniq(kept)) == 6
    end

    test "the starting process's site is part of the key and set in the session" do
      id = Ecto.UUID.generate()

      open_site("tenant_acme_production")
      acme = EditSession.ref(Brando.Pages.Page, id)
      {:ok, %{session: acme_session}} = EditSession.join(acme, @field, {rows(), rows()})

      open_site("tenant_beta_production")
      beta = EditSession.ref(Brando.Pages.Page, id)
      {:ok, %{session: beta_session}} = EditSession.join(beta, @field, {rows(), rows()})

      assert acme_session != beta_session
      assert acme.topic != beta.topic
      assert acme.topic =~ "tenant_acme_production"

      {:dictionary, dictionary} = Process.info(acme_session, :dictionary)
      assert "tenant_acme_production" in Keyword.values(dictionary)
      {:dictionary, dictionary} = Process.info(beta_session, :dictionary)
      assert "tenant_beta_production" in Keyword.values(dictionary)
    end

    test "equal entry ids on different sites and environments have separate local documents" do
      id = Ecto.UUID.generate()
      prefixes = ~w(tenant_acme_production tenant_acme_staging tenant_beta_production)

      editors =
        for prefix <- prefixes do
          open_site(prefix)
          ref = EditSession.ref_for(%Brando.Pages.Page{id: id, language: :en})
          assert {:ok, pid, _, %{}} = EditSession.join_text(ref, user_id: 41, language: :en)
          assert node(pid) == node()
          assert EditSession.whereis(EditSession.ref(Brando.Pages.Page, id, :en)) == pid
          edit = %{key: :title, value: prefix, initial: "Original", source: :input, identity: nil}
          assert {:ok, %{title: _}} = EditSession.text(pid, {:fields, [edit]})
          {pid, prefix, ref.topic}
        end

      assert length(Enum.uniq_by(editors, &elem(&1, 2))) == 3

      for {pid, prefix, _} <- editors do
        assert %{title: %{value: ^prefix}} = EditSession.text(pid, :operations)
        assert is_nil(:sys.get_state(pid).text.doc)
      end
    end
  end

  defp unlink_and_kill(pid) do
    Process.unlink(pid)
    Process.exit(pid, :kill)
  end

  defp wait_until(fun, tries \\ div(ExUnit.configuration()[:assert_receive_timeout], 10)) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end
end
