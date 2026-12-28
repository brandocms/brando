defmodule Brando.EditSessionTextTest do
  use ExUnit.Case, async: true

  alias Brando.EditSession
  alias Brando.EditSession.Text
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias Yex.Doc

  @key {:entry, :title}

  defp edit(field, at, value) do
    doc = Doc.with_options(%Doc.Options{offset_kind: :utf16})
    :ok = Yex.apply_update(doc, field.snapshot)
    vector = Yex.encode_state_vector!(doc)
    :ok = Yex.Text.insert(Doc.get_text(doc, field.name), at, value)
    Base.encode64(Yex.encode_state_as_update!(doc, vector))
  end

  test "concurrent updates merge in either order and duplicate deliveries are idempotent" do
    {:ok, field, text} = Text.bind(Text.new(), @key, :plain, "🌱")
    {:ok, again, _} = Text.bind(text, @key, :plain, "stale")
    assert again.snapshot == field.snapshot
    a = edit(field, 0, "A")
    b = edit(field, 2, "B")

    for updates <- [[a, b, a], [b, a, b]] do
      start = %{Text.new() | fields: text.fields, clients: text.clients}
      :ok = Yex.apply_update(start.doc, field.snapshot)

      result =
        Enum.reduce(updates, start, fn update, acc ->
          {:ok, _, next} = Text.update(acc, @key, field.name, update)
          next
        end)

      assert Text.values(result) == %{title: "A🌱B"}
      assert result.fields[@key].rev == 2
    end
  end

  test "a bind can locate a peer deletion in repeated UTF-16 text until the next edit" do
    ref = EditSession.ref(Brando.Pages.Page, System.unique_integer([:positive]), :en)
    {:ok, pid, _, _} = EditSession.join_text(ref, [])
    bind = {:bind, @key, :plain, "🌱aaaa"}
    {:ok, first} = EditSession.text(pid, bind)
    doc = Doc.with_options(%Doc.Options{offset_kind: :utf16})
    :ok = Yex.apply_update(doc, Base.decode64!(first.snapshot))
    :ok = Yex.Text.delete(Doc.get_text(doc, first.name), 2, 1)
    update = Base.encode64(Yex.encode_state_as_update!(doc))
    :ok = EditSession.text(pid, {:update, @key, first.name, update, nil})
    assert {:ok, %{value: "🌱aaa", deletion: [2, 1]} = latest} = EditSession.text(pid, bind)
    insert = edit(%{latest | snapshot: Base.decode64!(latest.snapshot)}, 0, "A")
    :ok = EditSession.text(pid, {:update, @key, first.name, insert, nil})
    assert {:ok, field} = EditSession.text(pid, bind)
    refute field[:deletion]
  end

  test "redelivery preserves a deletion at either end, but replacing an identical character clears it" do
    for index <- [0, 3] do
      ref = EditSession.ref(Brando.Pages.Page, System.unique_integer([:positive]), :en)
      {:ok, pid, _, _} = EditSession.join_text(ref, [])
      bind = {:bind, @key, :plain, "aaaa"}
      {:ok, first} = EditSession.text(pid, bind)
      doc = Doc.new()
      :ok = Yex.apply_update(doc, Base.decode64!(first.snapshot))
      chars = Doc.get_text(doc, first.name)
      :ok = Yex.Text.delete(chars, index, 1)
      request = {:update, @key, first.name, Base.encode64(Yex.encode_state_as_update!(doc)), nil}
      :ok = EditSession.text(pid, request)
      assert {_, %{title: {_, 1}}, _} = EditSession.text(pid, :collect)
      :ok = EditSession.text(pid, request)
      assert {_, %{title: {_, 1}}, _} = EditSession.text(pid, :collect)
      assert {:ok, %{value: "aaa", deletion: [^index, 1]}} = EditSession.text(pid, bind)

      :ok = Yex.Text.delete(chars, 1, 1)
      :ok = Yex.Text.insert(chars, 1, "a")
      :ok = EditSession.text(pid, {:update, @key, first.name, Base.encode64(Yex.encode_state_as_update!(doc)), nil})
      assert {:ok, %{value: "aaa"} = rebound} = EditSession.text(pid, bind)
      assert {_, %{title: {_, 2}}, _} = EditSession.text(pid, :collect)
      refute rebound[:deletion]
    end
  end

  test "a field cannot write another root, carry pending deletes, or format plain text" do
    {:ok, title, text} = Text.bind(Text.new(), @key, :plain, "Title")
    {:ok, other, text} = Text.bind(text, {:entry, :uri}, :plain, "address")
    assert :error = Text.update(text, @key, title.name, "bad")
    assert :error = Text.update(text, @key, title.name, Base.encode64(other.snapshot))

    doc = Doc.new()
    :ok = Yex.apply_update(doc, other.snapshot)
    vector = Yex.encode_state_vector!(doc)
    Yex.Text.delete(Doc.get_text(doc, other.name), 0, 1)
    assert :error = Text.update(text, @key, title.name, Base.encode64(Yex.encode_state_as_update!(doc, vector)))
    assert "address" == Yex.Text.to_string(Doc.get_text(text.doc, other.name))

    doc = Doc.new()
    :ok = Yex.apply_update(doc, title.snapshot)
    Yex.Text.format(Doc.get_text(doc, title.name), 0, 1, %{"bold" => true})
    assert :error = Text.update(text, @key, title.name, Base.encode64(Yex.encode_state_as_update!(doc)))
    assert "Title" == Yex.Text.to_string(Doc.get_text(text.doc, title.name))
  end

  test "the read-only opener cannot seed or edit, and languages and tenants have separate documents" do
    id = System.unique_integer([:positive])
    ref = EditSession.ref(Brando.Pages.Page, id, :en)
    {:ok, pid, _, %{}} = EditSession.join_text(ref, read_only: true)
    assert :error = EditSession.text(pid, {:bind, @key, :plain, "wrong"})
    assert :sys.get_state(pid).text == nil
    EditSession.set_read_only(pid, false)
    assert {:ok, %{value: "correct"} = field} = EditSession.text(pid, {:bind, @key, :plain, "correct"})
    update = edit(%{field | snapshot: Base.decode64!(field.snapshot)}, 0, "A")
    EditSession.set_read_only(pid, true)
    assert :error = EditSession.text(pid, {:update, @key, field.name, update, nil})
    assert %{} == EditSession.text(pid, :values)

    {:ok, other, _, %{}} = EditSession.join_text(EditSession.ref(Brando.Pages.Page, id, :no), [])
    refute pid == other
    Brando.Test.Support.put_test_env(:tenancy_mode, :multi)
    Brando.Tenant.put_prefix("tenant_acme_production")
    {:ok, tenant, _, %{}} = EditSession.join_text(EditSession.ref(Brando.Pages.Page, id, :en), [])
    refute pid == tenant
  end

  test "the first writers racing to join get the same seed and root" do
    ref = EditSession.ref(Brando.Pages.Page, System.unique_integer([:positive]), :en)
    {:ok, pid, _, _} = EditSession.join_text(ref, read_only: true)

    writers =
      for value <- ["A", "B"] do
        Task.async(fn ->
          {:ok, ^pid, _, _} = EditSession.join_text(ref, [])
          EditSession.text(pid, {:bind, @key, :plain, value})
        end)
      end

    assert [{:ok, field}, {:ok, field}] = Task.await_many(writers)
    assert field.value in ["A", "B"]
    assert map_size(:sys.get_state(pid).text.fields) == 1
  end

  test "a delayed validate finds a moved table row and does not recreate a removed one" do
    row = fn key -> %{"sync_uid" => key, "vars" => %{"0" => %{"key" => "cell", "value" => "old"}}} end
    params = %{"block" => %{"table_rows" => %{"0" => row.("B"), "1" => row.("A")}}}

    edits = [
      {[{"table_rows", "A"}, {"vars", "cell"}, "value"], "merged"},
      {[{"table_rows", "C"}, {"vars", "cell"}, "value"], "deleted"}
    ]

    assert Ops.overlay_text(params, edits) == put_in(params, ~w(block table_rows 1 vars 0 value), "merged")
  end

  test "a join queued behind the grace timer joins the replacement process" do
    ref = EditSession.ref(Brando.Pages.Page, System.unique_integer([:positive]), :en)
    {:ok, pid, _, _} = EditSession.join_text(ref, [])
    # Deliver the stop message ourselves below. The zero-grace test
    # timer could otherwise stop the session before we suspend it.
    :sys.replace_state(pid, &%{&1 | grace_ms: 30_000})
    EditSession.leave(pid, :shared_text)
    %{stop_timer: {token, timer}} = :sys.get_state(pid)
    Process.cancel_timer(timer)
    :sys.suspend(pid)

    try do
      send(pid, {:stop_if_idle, token})
      join = Task.async(fn -> EditSession.join_text(ref, []) end)
      Brando.EditSessionEditors.await(fn -> elem(Process.info(pid, :message_queue_len), 1) >= 2 end)
      :sys.resume(pid)
      assert {:ok, replacement, _, _} = Task.await(join)
      refute replacement == pid
    after
      if Process.alive?(pid), do: :sys.resume(pid)
    end
  end

  test "persisted wire ids select the corresponding variable and moved table cell" do
    cell = %Brando.Content.Var{id: 33, key: "body", value: "old", type: :string}
    row = %Brando.Content.TableRow{id: 11, sync_uid: "A", vars: [cell]}
    block = %Brando.Content.Block{vars: [%{cell | id: 22}], table_rows: [row]}

    params = %{
      "vars" => %{"0" => %{"id" => "22", "value" => "old"}},
      "table_rows" => %{
        "0" => %{"id" => "12", "vars" => %{"0" => %{"id" => "34", "value" => "unrelated"}}},
        "1" => %{"id" => "11", "vars" => %{"0" => %{"id" => "33", "value" => "old"}}}
      }
    }

    edits = [
      {[{"vars", "body"}, "value"], "new"},
      {[{"table_rows", "A"}, {"vars", "body"}, "value"], "merged"}
    ]

    updated = Ops.overlay_text(params, edits, Ecto.Changeset.change(block))
    assert get_in(updated, ~w(vars 0 value)) == "new"
    assert get_in(updated, ~w(table_rows 1 vars 0 value)) == "merged"
    assert get_in(updated, ~w(table_rows 0 vars 0 value)) == "unrelated"
  end

  defp block_session do
    ref = EditSession.ref(Brando.Pages.Page, System.unique_integer([:positive]), :en)
    base = Ops.from_entry_blocks([%{id: 1, block: %{id: 2, uid: "a"}}])
    {:ok, %{session: pid}} = EditSession.join(ref, :blocks, {base, base})
    {:ok, ^pid, _, _} = EditSession.join_text(ref, [])
    key = {:block, :blocks, "a", ["description"]}
    {:ok, field} = EditSession.text(pid, {:bind, key, :plain, "one"})
    change = edit(%{field | snapshot: Base.decode64!(field.snapshot)}, 0, "two ")
    :ok = EditSession.text(pid, {:update, key, field.name, change, ~w(block description)})
    {pid, base, key}
  end

  test "a toggle validation collected before the last text update keeps the accepted value" do
    {pid, _, _} = block_session()
    changes = [{~w(block description), "one"}, {~w(block active), false}]
    EditSession.submit(pid, :blocks, {:set_fields, "a", changes, :validate}, 1)
    {:ok, %{state: state}} = EditSession.fetch(pid, :blocks, purpose: :save)
    block = elem(Ops.materialize_root(state, "a"), 1)["block"]
    assert block["active"] == false
    assert block["description"] == "two one"
  end

  test "block text alone does not require a scoped entry read on save" do
    {pid, _, _} = block_session()
    assert {%{}, %{}, seen} = EditSession.text(pid, :collect_for_save)
    assert :ok = EditSession.text(pid, {:saved, %{}, {:save, %{}, %{}}, %{}, seen})
    assert :ok = EditSession.text(pid, {:saved, %{}, :outside})
  end

  test "a list validation leaves unrelated values and rows without identities alone" do
    targets = %{["block", {"table_rows", {"id", 1}}, {"vars", {"id", 2}}, "value"] => "latest"}
    rows = [%{"vars" => [%{"id" => 2, "value" => "new row"}]}, nil, "value"]

    for change <- [{~w(block table_rows), rows}, {~w(block tags), ["first", "last"]}] do
      assert Ops.protect_text(change, targets) == change
    end
  end

  test "a restored draft on the same uid replaces its text even when a stale form binds first" do
    {pid, base, key} = block_session()
    {:ok, restored} = Ops.apply_op(base, {:set_field, "a", ~w(block description), "draft", 0})
    EditSession.submit(pid, :blocks, {:carry, restored, base}, 1)
    {:ok, %{state: state}} = EditSession.fetch(pid, :blocks)
    assert elem(Ops.materialize_root(state, "a"), 1)["block"]["description"] == "draft"
    assert {:ok, %{value: "draft"}} = EditSession.text(pid, {:bind, key, :plain, "stale"})
  end

  test "a delayed save can normalize only the leaves that still match its own write" do
    ref = EditSession.ref(Brando.Pages.Page, System.unique_integer([:positive]), :en)
    {:ok, pid, _, _} = EditSession.join_text(ref, [])
    title = {:bind, @key, :plain, "Title"}
    {:ok, %{name: name} = first} = EditSession.text(pid, title)

    type = fn key, field, value ->
      update = edit(%{field | snapshot: Base.decode64!(field.snapshot)}, 0, value)
      :ok = EditSession.text(pid, {:update, key, field.name, update, nil})
    end

    type.(@key, first, "First ")
    {older, b, seen} = EditSession.text(pid, :collect)
    {:ok, second} = EditSession.text(pid, title)
    type.(@key, second, "New ")
    uri = {:entry, :uri}
    {:ok, slug} = EditSession.text(pid, {:bind, uri, :plain, "taken"})
    type.(uri, slug, "already-")
    {newer, a, ^seen} = EditSession.text(pid, :collect)

    # A commits first and the backend adjusts its URI. B then writes
    # only the earlier title and announces before A returns.
    written = %{newer | uri: "already-taken-1"}
    stored = Map.merge(written, older)
    assert {:verify, read} = EditSession.text(pid, {:saved, stored, {:save, b, %{}}, %{}, seen})
    assert :ok = EditSession.text(pid, {:saved, stored, {:save, b, %{}}, %{}, {:verified, read}})
    assert EditSession.text(pid, :values) == newer
    mode = {:save, a, %{}}
    assert {:verify, token} = EditSession.text(pid, {:saved, written, mode, %{}, seen})
    :ok = EditSession.text(pid, {:saved, stored, mode, %{}, {:verified, token}})
    assert {:ok, %{name: ^name, value: "New First Title"} = next} = EditSession.text(pid, title)
    assert EditSession.text(pid, :values).uri == written.uri
    assert {:ok, ^pid, _, %{title: "New First Title"} = pending} = EditSession.join_text(ref, [])
    refute Map.has_key?(pending, :uri)
    type.(@key, next, "More ")
    assert EditSession.text(pid, :values).title == "More New First Title"
  end

  test "a save takes edits made during access checks and asks about newly edited fields" do
    ref = EditSession.ref(Brando.Pages.Page, System.unique_integer([:positive]), :en)
    {:ok, pid, _, _} = EditSession.join_text(ref, [])
    assert {%{}, %{}, _} = EditSession.text(pid, :collect_for_save)

    type = fn key, value ->
      {:ok, field} = EditSession.text(pid, {:bind, key, :plain, ""})
      update = edit(%{field | snapshot: Base.decode64!(field.snapshot)}, 0, value)
      :ok = EditSession.text(pid, {:update, key, field.name, update, nil})
    end

    type.(@key, "Title")
    assert {:check, first} = EditSession.text(pid, :collect_for_save)
    type.({:entry, :uri}, "another")
    assert {:check, both} = EditSession.text(pid, {:collect_for_save, first, [:title]})
    assert Map.has_key?(both, :uri)
    refute Map.has_key?(:sys.get_state(pid).clients[self()], :text_written)
    type.(@key, "New ")
    assert {:check, latest} = EditSession.text(pid, {:collect_for_save, both, [:title]})
    refute latest.title == both.title
    refute Map.has_key?(:sys.get_state(pid).clients[self()], :text_written)
    assert {values, versions, _} = EditSession.text(pid, {:collect_for_save, latest, [:title]})
    assert values == %{title: "New Title"}
    assert %{title: {name, 2}} = versions
    assert :sys.get_state(pid).clients[self()].text_written.collected == %{title: {{name, 2}, :pending}}
    :ok = EditSession.text(pid, :release_rows)
  end

  test "a writer lost after collection protects an undo only until grace expires" do
    ref = EditSession.ref(Brando.Pages.Page, System.unique_integer([:positive]), :en)
    {:ok, pid, _, _} = EditSession.join_text(ref, [])
    :sys.replace_state(pid, &%{&1 | grace_ms: 30_000})
    bind = {:bind, @key, :plain, "Title"}
    {:ok, %{name: name} = first} = EditSession.text(pid, bind)
    doc = Doc.new()
    :ok = Yex.apply_update(doc, Base.decode64!(first.snapshot))
    chars = Doc.get_text(doc, name)
    :ok = Yex.Text.insert(chars, 0, "New ")
    :ok = EditSession.text(pid, {:update, @key, name, Base.encode64(Yex.encode_state_as_update!(doc)), nil})

    writer =
      Task.async(fn ->
        {:ok, ^pid, _, _} = EditSession.join_text(ref, [])
        {:check, versions} = EditSession.text(pid, :collect_for_save)
        assert {%{title: "New Title"}, _, _} = EditSession.text(pid, {:collect_for_save, versions, [:title]})
      end)

    Task.await(writer)
    Brando.EditSessionEditors.await(fn -> not Map.has_key?(:sys.get_state(pid).clients, writer.pid) end)
    [token] = Map.keys(:sys.get_state(pid).interrupted_rows)
    :ok = Yex.Text.delete(chars, 0, 4)
    :ok = EditSession.text(pid, {:update, @key, name, Base.encode64(Yex.encode_state_as_update!(doc)), nil})
    send(pid, {:expire_rows, token})
    assert :sys.replace_state(pid, &%{&1 | grace_ms: 0}).interrupted_rows == %{}
    outside = %{title: "Outside"}
    assert {:verify, read} = EditSession.text(pid, {:saved, outside, :outside})
    assert :ok = EditSession.text(pid, {:saved, outside, :outside, %{}, {:verified, read}})
    assert {:ok, %{value: "Outside"}} = EditSession.text(pid, bind)
  end

  test "a second read cannot settle the late write of an interrupted writer whose result never arrived" do
    {:ok, original, text} = Text.bind(Text.new(), @key, :plain, "Title")
    {:ok, first, text} = Text.update(text, @key, original.name, edit(original, 0, "First "))
    older = Text.versions(text)
    {:ok, newer, text} = Text.update(text, @key, first.name, edit(first, 0, "New "))
    {[], saved, []} = Text.saved(text, %{title: newer.value}, {:save, Text.versions(text), %{}})

    # The first read sees the commit during grace. A later one has no
    # result from that writer to identify a distinct outside replacement.
    write = %{title: {older.title, :pending}}
    {[], pending, []} = Text.saved(saved, %{title: first.value}, {:outside, [{make_ref(), write}]})
    assert Text.dirty(pending) == %{title: newer.value}
    {[], still_pending, []} = Text.saved(pending, %{title: first.value}, :outside)
    assert Text.dirty(still_pending) == %{title: newer.value}
  end

  test "a retried outside read adds only a newly bound association the writer loaded" do
    ref = EditSession.ref(Brando.SyncTest.Article, System.unique_integer([:positive]), :en)
    {:ok, pid, _, _} = EditSession.join_text(ref, [])
    {:ok, title} = EditSession.text(pid, {:bind, @key, :plain, "Title"})
    stored = %Brando.SyncTest.Article{title: "Title"}
    written = %{stored | items: [], author: nil}
    verify = fn entry, request -> EditSession.text(pid, {:saved, entry, :outside, %{}, {:verified, request}}) end
    {:verify, first} = EditSession.text(pid, {:saved, written, :outside})
    assert first.associations == []
    {:verify, other} = EditSession.text(pid, {:saved, stored, :outside})
    assert :ok = verify.(stored, other)
    assert {:verify, retry} = verify.(stored, first)
    assert retry.associations == []

    bind = {:bind, {:entry, {:items, "id-1", :label}}, :plain, "Old"}
    {:ok, _} = EditSession.text(pid, bind)
    assert {:verify, covered} = verify.(stored, retry)
    assert covered.associations == [:items]

    update = edit(%{title | snapshot: Base.decode64!(title.snapshot)}, 0, "New ")
    assert :ok = EditSession.text(pid, {:update, @key, title.name, update, nil})
    assert :ok = verify.(%{stored | items: [%{id: 1, label: "Fresh"}]}, covered)
    assert {:ok, %{value: "Fresh"}} = EditSession.text(pid, bind)
    assert Text.dirty(:sys.get_state(pid).text) == %{title: "New Title"}
  end

  test "a save during verification invalidates the read even when the proposed moves disappear" do
    ref = EditSession.ref(Brando.SyncTest.Article, System.unique_integer([:positive]), :en)
    row = {:quotes, "new-quote"}
    {:ok, pid, _, _} = EditSession.join_text(ref, rows: [row])
    entry = fn id -> %{quotes: [%{id: id, text: id}]} end
    save = fn id -> {:save, %{}, %{quotes: %{"new-quote" => "id-#{id}"}}} end
    {_, _, collected} = EditSession.text(pid, :collect)
    :ok = EditSession.text(pid, {:saved, entry.("current"), save.("current"), %{}, collected})
    assert {:verify, token} = EditSession.text(pid, {:saved, entry.("old"), save.("old"), %{}, collected})

    # The scoped read has returned. Before its result reaches the session,
    # another writer replaces the quote with an unrelated row.
    replacement = entry.("replacement")
    {_, _, seen} = EditSession.text(pid, :collect)
    assert {:verify, ^token} = EditSession.text(pid, {:saved, replacement, {:save, %{}, %{}}, %{}, seen})
    :ok = EditSession.text(pid, {:saved, replacement, {:save, %{}, %{}}, %{}, {:verified, token}})
    :ok = EditSession.text(pid, {:rows, [{:quotes, "id-replacement"}], %{}})
    bind = {:bind, {:entry, {:quotes, "id-replacement", :text}}, :plain, "replacement"}
    assert {:ok, %{name: name}} = EditSession.text(pid, bind)

    assert {:verify, next} = EditSession.text(pid, {:saved, entry.("current"), save.("old"), %{}, {:verified, token}})
    refute next == token
    :ok = EditSession.text(pid, {:saved, replacement, save.("old"), %{}, {:verified, next}})
    assert {:ok, %{name: ^name}} = EditSession.text(pid, bind)
  end

  test "a committed row ID invalidates an earlier read before the save notice" do
    ref = EditSession.ref(Brando.SyncTest.Article, System.unique_integer([:positive]), :en)
    {:ok, pid, _, _} = EditSession.join_text(ref, rows: [{:quotes, "new-quote"}])
    bind = {:bind, {:entry, {:quotes, "new-quote", :text}}, :plain, "First"}
    assert {:ok, %{name: name}} = EditSession.text(pid, bind)
    {:ok, title} = EditSession.text(pid, {:bind, @key, :plain, "Title"})
    update = edit(%{title | snapshot: Base.decode64!(title.snapshot)}, 0, "New ")
    :ok = EditSession.text(pid, {:update, @key, title.name, update, nil})
    {_, versions, _} = EditSession.text(pid, :collect)
    mode = {:save, versions, %{}}
    written = %{title: "New Title", quotes: []}
    assert {:verify, token} = EditSession.text(pid, {:saved, written, mode, %{}, nil})

    # The first read found the older title. While it was in flight, an
    # insert committed. The second read must still compare with the write.
    before = %{title: "Title", quotes: []}
    keys = %{quotes: %{"new-quote" => "id-current"}}
    :ok = EditSession.text(pid, {:written, keys})
    assert {:verify, next} = EditSession.text(pid, {:saved, before, mode, %{}, {:verified, token}})
    refute next == token
    current = %{before | quotes: [%{id: "current", text: "First"}]}
    :ok = EditSession.text(pid, {:saved, current, mode, %{}, {:verified, next}})
    assert EditSession.text(pid, :values).title == "New Title"
    assert EditSession.text(pid, :promotions) == keys
    assert {:ok, %{name: ^name}} = EditSession.text(pid, bind)
  end

  test "a successful scalar write invalidates an outside read before the form callback returns" do
    ref = EditSession.ref(Brando.Pages.Page, System.unique_integer([:positive]), :en)
    {:ok, pid, _, _} = EditSession.join_text(ref, [])
    bind = {:bind, @key, :plain, "Title"}
    {:ok, %{name: name} = field} = EditSession.text(pid, bind)
    update = edit(%{field | snapshot: Base.decode64!(field.snapshot)}, 0, "New ")
    :ok = EditSession.text(pid, {:update, @key, name, update, nil})
    {:check, checked} = EditSession.text(pid, :collect_for_save)
    {saved, versions, _} = EditSession.text(pid, {:collect_for_save, checked, [:title]})

    before = %{title: "Outside"}
    assert {:verify, read} = EditSession.text(pid, {:saved, before, :outside})
    :ok = EditSession.text(pid, {:committed, %{}, %{}, Text.written(saved, versions, %{})})
    assert {:verify, retry} = EditSession.text(pid, {:saved, before, :outside, %{}, {:verified, read}})
    refute retry == read
    assert :ok = EditSession.text(pid, {:saved, saved, :outside, %{}, {:verified, retry}})
    assert {:ok, %{name: ^name, value: "New Title"}} = EditSession.text(pid, bind)
    assert Text.dirty(:sys.get_state(pid).text) == %{}
  end

  test "a joiner seeing the new ID invalidates an older verification that missed its commit" do
    ref = EditSession.ref(Brando.SyncTest.Article, System.unique_integer([:positive]), :en)
    {:ok, pid, _, _} = EditSession.join_text(ref, rows: [{:quotes, "new-quote"}])
    local = {:entry, {:quotes, "new-quote", :text}}
    {:ok, %{name: name}} = EditSession.text(pid, {:bind, local, :plain, "Quote"})
    :ok = EditSession.text(pid, {:written, %{quotes: %{"new-quote" => "id-current"}}})
    mode = {:save, %{}, %{}}
    before = %Brando.SyncTest.Article{quotes: []}
    assert {:verify, token} = EditSession.text(pid, {:saved, before, mode, %{}, nil})
    key = {:entry, {:quotes, "id-current", :text}}
    {:ok, ^pid, _, _} = EditSession.join_text(ref, rows: [{:quotes, "id-current"}])
    bind = {:bind, key, :plain, "Quote"}
    assert {:ok, %{name: ^name}} = EditSession.text(pid, bind)
    assert {:verify, next} = EditSession.text(pid, {:saved, before, mode, %{}, {:verified, token}})
    stored = %{before | quotes: [%{id: "current", text: "Quote"}]}
    assert :ok = EditSession.text(pid, {:saved, stored, mode, %{}, {:verified, next}})
    assert {:ok, %{name: ^name}} = EditSession.text(pid, bind)
  end

  test "a joiner can save the committed quote after its writer exits before announcing" do
    ref = EditSession.ref(Brando.SyncTest.Article, System.unique_integer([:positive]), :en)
    {:ok, pid, _, _} = EditSession.join_text(ref, rows: [{:quotes, "new-quote"}])
    local = {:entry, {:quotes, "new-quote", :text}}
    {:ok, %{name: name}} = EditSession.text(pid, {:bind, local, :plain, "Quote"})

    # The test environment normally expires grace immediately. Exercise
    # the join before expiry, then deliver the timeout before the save.
    :sys.replace_state(pid, &%{&1 | grace_ms: 30_000})

    writer =
      Task.async(fn ->
        {:ok, ^pid, _, _} = EditSession.join_text(ref, rows: [{:quotes, "new-quote"}])
        :ok = EditSession.text(pid, {:written, %{quotes: %{"new-quote" => "id-current"}}})
      end)

    Task.await(writer)
    Brando.EditSessionEditors.await(fn -> not Map.has_key?(:sys.get_state(pid).clients, writer.pid) end)
    key = {:entry, {:quotes, "id-current", :text}}
    {:ok, ^pid, _, _} = EditSession.join_text(ref, rows: [{:quotes, "id-current"}])
    assert {:ok, %{name: ^name} = field} = EditSession.text(pid, {:bind, key, :plain, "Quote"})
    [token] = Map.keys(:sys.get_state(pid).interrupted_rows)
    send(pid, {:expire_rows, token})
    assert :sys.replace_state(pid, &%{&1 | grace_ms: 0}).interrupted_rows == %{}
    update = edit(%{field | snapshot: Base.decode64!(field.snapshot)}, 0, "New ")
    assert :ok = EditSession.text(pid, {:update, key, name, update, nil})
    {values, versions, seen} = EditSession.text(pid, :collect)
    assert values == %{{:quotes, "id-current", :text} => "New Quote"}
    entry = %{quotes: [%{id: "current", text: "New Quote"}]}
    mode = {:save, versions, %{}}
    assert {:verify, read} = EditSession.text(pid, {:saved, entry, mode, %{}, seen})
    assert :ok = EditSession.text(pid, {:saved, entry, mode, %{}, {:verified, read}})
    assert :sys.get_state(pid).interrupted_rows == %{}
    assert {:ok, %{name: ^name, value: "New Quote"}} = EditSession.text(pid, {:bind, key, :plain, "Quote"})
  end

  test "a removed row drops its binding even if an edit arrived after collection" do
    key = {:entry, {:items, "id-1", :label}}
    {:ok, field, text} = Text.bind(Text.new(), key, :plain, "Before")
    versions = Text.versions(text)
    {:ok, _, text} = Text.update(text, key, field.name, edit(field, 0, "Late "))
    {[name], saved, []} = Text.saved(text, %{items: [%{id: 2, label: "Other"}]}, {:save, versions})
    assert name == field.name
    assert Text.values(saved) == %{}
    assert :error = Text.update(saved, key, field.name, edit(field, 0, "Again "))
  end
end
