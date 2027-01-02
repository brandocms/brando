defmodule Brando.EditSessionTextTest do
  use ExUnit.Case, async: true

  alias Brando.Content.Block
  alias Brando.Content.Ref
  alias Brando.Content.TableRow
  alias Brando.Content.Var
  alias Brando.EditSession
  alias Brando.EditSession.Text
  alias Brando.Villain.Blocks.TextBlock
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias Ecto.Changeset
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
    ref = EditSession.ref(Brando.Pages.Page, Ecto.UUID.generate(), :en)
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
      ref = EditSession.ref(Brando.Pages.Page, Ecto.UUID.generate(), :en)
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

  test "a block's text is the work of everyone who typed in it, however often an update is delivered" do
    rows = Ops.from_entry_blocks([%{id: 1, block: %{uid: "a", id: 10, children: []}}])
    ref = EditSession.ref(Brando.Pages.Page, Ecto.UUID.generate())
    key = {:block, :blocks, "a", ["anchor"]}
    path = ["block", "anchor"]

    # The session outlives an editor who leaves only while somebody is in it
    {:ok, pid, _, _} = EditSession.join_text(ref, read_only: true)

    join = fn user ->
      Task.async(fn ->
        {:ok, ^pid, _, _} = EditSession.join_text(ref, user_id: user)
        {:ok, _} = EditSession.join(ref, :blocks, {rows, rows}, user_id: user)
        {:ok, field} = EditSession.text(pid, {:bind, key, :plain, "Text", path})
        update = edit(%{field | snapshot: Base.decode64!(field.snapshot)}, 0, to_string(user))
        for _ <- 1..2, do: :ok = EditSession.text(pid, {:update, key, field.name, update, path})
        {:ok, %{state: state}} = EditSession.fetch(pid, :blocks)
        {for(%{author_id: id} <- Ops.marks(state, "a")[path], do: id), state.diffs["a"]["block"]["anchor"]}
      end)
    end

    assert Task.await(join.(:ann)) == {[:ann], "annText"}
    assert Task.await(join.(:bob)) == {[:bob, :ann], "bobannText"}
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
    id = Ecto.UUID.generate()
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
    EditSession.put_content({:ok, nil})
    {:ok, tenant, _, %{}} = EditSession.join_text(EditSession.ref(Brando.Pages.Page, id, :en), [])
    refute pid == tenant
  end

  test "the first writers racing to join get the same seed and root" do
    ref = EditSession.ref(Brando.Pages.Page, Ecto.UUID.generate(), :en)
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
    ref = EditSession.ref(Brando.Pages.Page, Ecto.UUID.generate(), :en)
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
    ref = EditSession.ref(Brando.Pages.Page, Ecto.UUID.generate(), :en)
    base = Ops.from_entry_blocks([%{id: 1, block: %{id: 2, uid: "a"}}])
    {:ok, %{session: pid}} = EditSession.join(ref, :blocks, {base, base})
    {:ok, ^pid, _, _} = EditSession.join_text(ref, [])
    key = {:block, :blocks, "a", ["description"]}
    {:ok, field} = EditSession.text(pid, {:bind, key, :plain, "one"})
    change = edit(%{field | snapshot: Base.decode64!(field.snapshot)}, 0, "two ")
    :ok = EditSession.text(pid, {:update, key, field.name, change, ~w(block description)})
    {pid, base, key}
  end

  # Its editor goes on in what the block has now, not in the text from before
  test "an outside write replaces the text shared in every block, a save that in none" do
    {pid, base, key} = block_session()
    bind = fn value -> EditSession.text(pid, {:bind, key, :plain, value}) end
    {:ok, bound} = bind.("one")
    {:ok, _} = EditSession.rebase(pid, :blocks, base, :own_save, rows: [])
    assert {:ok, %{value: "two one", name: name}} = bind.("one")
    assert name == bound.name
    {:ok, _} = EditSession.rebase(pid, :blocks, base, :carry, rows: [])
    assert {:ok, %{value: "Outside", name: other}} = bind.("Outside")
    refute other == name
  end

  test "a text in a row that was taken out is bound by nobody" do
    block = %{
      id: 2,
      uid: "a",
      vars: for({name, id} <- [{"intro", 1}, {"lead", 2}], do: %{id: id, key: name, type: :text, value: name})
    }

    base = Ops.from_entry_blocks([%{id: 1, block: block}])
    ref = EditSession.ref(Brando.Pages.Page, Ecto.UUID.generate(), :en)
    {:ok, %{session: pid}} = EditSession.join(ref, :blocks, {base, base})
    {:ok, ^pid, _, _} = EditSession.join_text(ref, [])
    bind = fn name -> EditSession.text(pid, {:bind, {:block, :blocks, "a", [{"vars", name}, "value"]}, :plain, name}) end
    assert {:ok, %{value: "lead"}} = bind.("lead")
    left = [%{"id" => 1, "key" => "intro", "type" => "text", "value" => "intro"}]
    EditSession.submit(pid, :blocks, {:set_fields, "a", [{~w(block vars), left}], 0}, 1)
    assert bind.("lead") == :error
    assert {:ok, %{value: "intro"}} = bind.("intro")
  end

  defp var(id, key), do: %Var{id: id, key: key, type: :text, value: "In #{key}"}

  defp row("vars", id, name), do: var(id, name)
  defp row("table_rows", id, name), do: %TableRow{id: id, sync_uid: name, vars: [var(id * 10, "role")]}

  defp row("refs", id, name),
    do: %Ref{
      id: id,
      uid: name,
      name: name,
      data: %TextBlock{type: "text", data: %TextBlock.Data{text: "<p>In #{name}</p>"}}
    }

  @in_row %{"vars" => ~w(value), "refs" => ~w(data data text), "table_rows" => ~w(vars 0 value)}

  # Of a page that has the block with `rows`: what it binds and writes in the `n`th of `list`
  defp in_row(list, rows, n) do
    block = struct(%Block{vars: [], refs: [], table_rows: []}, %{String.to_atom(list) => rows})
    {:ok, stable, kind, value, path} = Ops.text_field(Changeset.change(block), [list, "#{n}" | @in_row[list]])
    {{:block, :blocks, "a", stable}, kind, value, ["block" | path]}
  end

  defp rows_session(list, rows) do
    block = %{id: 2, uid: "a", vars: [var(7, "title")], refs: [], table_rows: []}
    base = fn rows -> Ops.from_entry_blocks([%{id: 1, block: Map.put(block, String.to_atom(list), rows)}]) end
    ref = EditSession.ref(Brando.Pages.Page, Ecto.UUID.generate(), :en)
    {:ok, %{session: pid}} = EditSession.join(ref, :blocks, {base.(rows), base.(rows)})
    {:ok, ^pid, _, _} = EditSession.join_text(ref, [])
    {pid, base}
  end

  # The save has taken the list out of what is unsaved, and the rows that are stored say it
  for list <- ~w(vars refs table_rows) do
    test "a text in one of the #{list} that was taken out and saved without is bound by nobody" do
      list = unquote(list)
      rows = [first, _second] = for {name, id} <- [{"one", 1}, {"two", 2}], do: row(list, id, name)
      {pid, base} = rows_session(list, rows)
      {key, kind, value, path} = in_row(list, rows, 1)
      assert {:ok, %{name: name, snapshot: snapshot}} = EditSession.text(pid, {:bind, key, kind, value, path})

      EditSession.submit(
        pid,
        :blocks,
        {:set_fields, "a", [{["block", list], {:list, names(rows), names([first])}}], 0},
        1
      )

      {:ok, _} = EditSession.fetch(pid, :blocks, purpose: :save)
      {:ok, %{state: state}} = EditSession.rebase(pid, :blocks, base.([first]), :own_save, rows: [])
      assert state.diffs == %{}

      assert EditSession.text(pid, {:update, key, name, snapshot, path}) == :error
      assert EditSession.text(pid, {:bind, key, kind, value, path}) == :error
      {key, kind, value, path} = in_row(list, rows, 0)
      assert {:ok, %{value: ^value}} = EditSession.text(pid, {:bind, key, kind, value, path})
    end
  end

  defp names(rows),
    do: for(row <- rows, do: row |> Map.take(~w(id uid key sync_uid)a) |> Map.new(fn {k, v} -> {"#{k}", v} end))

  # The list is among the unsaved changes then, with no more than the names of the other rows.
  # The block has variables of its own.
  test "a cell in another row than the one that was changed is bound" do
    rows = [row("table_rows", 1, "one"), row("table_rows", 2, "two")]
    {pid, _base} = rows_session("table_rows", rows)
    {_key, _kind, _value, path} = in_row("table_rows", rows, 0)
    EditSession.submit(pid, :blocks, {:set_field, "a", path, "Changed", 0}, 1)
    {key, kind, value, path} = in_row("table_rows", rows, 1)
    {:ok, field} = EditSession.text(pid, {:bind, key, kind, value, path})
    update = edit(%{field | snapshot: Base.decode64!(field.snapshot)}, 0, "Late ")
    assert EditSession.text(pid, {:update, key, field.name, update, path}) == :ok
    assert {:ok, %{value: "Late In role"}} = EditSession.text(pid, {:bind, key, kind, value, path})
  end

  test "a text that a change finds no place for isn't taken" do
    rows = [row("table_rows", 1, "one"), row("table_rows", 2, "two")]
    {pid, _base} = rows_session("table_rows", rows)
    {key, kind, value, _path} = in_row("table_rows", rows, 0)
    {_key, _kind, _value, elsewhere} = in_row("table_rows", [row("table_rows", 3, "three")], 0)
    {:ok, field} = EditSession.text(pid, {:bind, key, kind, value, elsewhere})
    update = edit(%{field | snapshot: Base.decode64!(field.snapshot)}, 0, "Late ")
    before = EditSession.fetch(pid, :blocks)
    assert EditSession.text(pid, {:update, key, field.name, update, elsewhere}) == :error
    assert EditSession.fetch(pid, :blocks) == before
    # Nor does the text go on with it
    assert {:ok, %{value: ^value}} = EditSession.text(pid, {:bind, key, kind, value, elsewhere})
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
    targets = %{["block", {"table_rows", {"sync_uid", "r"}}, {"vars", {"key", "k"}}, "value"] => "latest"}
    rows = [%{"vars" => [%{"key" => "k", "value" => "new row"}]}, nil, "value"]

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
    ref = EditSession.ref(Brando.Pages.Page, Ecto.UUID.generate(), :en)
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
    ref = EditSession.ref(Brando.Pages.Page, Ecto.UUID.generate(), :en)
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
    ref = EditSession.ref(Brando.Pages.Page, Ecto.UUID.generate(), :en)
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
    [token] = Map.keys(:sys.get_state(pid).interrupted_writes)
    :ok = Yex.Text.delete(chars, 0, 4)
    :ok = EditSession.text(pid, {:update, @key, name, Base.encode64(Yex.encode_state_as_update!(doc)), nil})
    send(pid, {:expire_write, token})
    assert :sys.replace_state(pid, &%{&1 | grace_ms: 0}).interrupted_writes == %{}
    outside = %Brando.Pages.Page{title: "Outside"}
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
    {[], still_pending, []} = Text.saved(pending, %{title: first.value}, {:outside, []})
    assert Text.dirty(still_pending) == %{title: newer.value}
  end

  test "a retried outside read adds only the association an editor has bound a row of since" do
    ref = EditSession.ref(Brando.SyncTest.Article, Ecto.UUID.generate(), :en)
    {:ok, pid, _, _} = EditSession.join_text(ref, [])
    {:ok, title} = EditSession.text(pid, {:bind, @key, :plain, "Title"})
    stored = %Brando.SyncTest.Article{title: "Title"}
    verify = fn entry, request -> EditSession.text(pid, {:saved, entry, :outside, %{}, {:verified, request}}) end
    {:verify, first} = EditSession.text(pid, {:saved, stored, :outside})
    assert first.associations == []
    {:verify, other} = EditSession.text(pid, {:saved, stored, :outside})
    assert :ok = verify.(stored, other)
    assert {:verify, retry} = verify.(stored, first)
    assert retry.associations == []

    bind = {:bind, {:entry, {:leaf, [:items], "id-1", :label}}, :plain, "Old"}
    {:ok, _} = EditSession.text(pid, bind)
    assert {:verify, covered} = verify.(stored, retry)
    assert covered.associations == [:items]

    update = edit(%{title | snapshot: Base.decode64!(title.snapshot)}, 0, "New ")
    assert :ok = EditSession.text(pid, {:update, @key, title.name, update, nil})
    assert :ok = verify.(%{stored | items: [%{id: 1, label: "Fresh"}]}, covered)
    assert {:ok, %{value: "Fresh"}} = EditSession.text(pid, bind)
    assert Text.dirty(:sys.get_state(pid).text) == %{title: "New Title"}
  end

  @quote_text {:leaf, [:quotes], "new-quote", :text}

  defp quote_session do
    ref = EditSession.ref(Brando.SyncTest.Article, Ecto.UUID.generate(), :en)
    {:ok, pid, _, _} = EditSession.join_text(ref, user_id: 1)
    order = %{key: {:order, [:quotes], nil, nil}, place: {"new-quote", nil}, base: [], initial: []}
    member = %{key: {:member, [:quotes], "new-quote", nil}, value: :present, initial: :absent}
    edits = for edit <- [member, order], do: Map.merge(edit, %{source: :action, identity: nil})
    {:ok, _} = EditSession.text(pid, {:fields, edits})
    {ref, pid}
  end

  defp reserve(pid, id), do: EditSession.text(pid, {:reserve, %{{[:quotes], "new-quote"} => id}})
  defp with_quotes(rows), do: %Brando.SyncTest.Article{quotes: for({id, text} <- rows, do: %{id: id, text: text})}

  test "a save during verification invalidates the read" do
    {_, pid} = quote_session()
    {:ok, _} = reserve(pid, "current")
    save = {:save, %{}, %{}}
    {_, _, collected} = EditSession.text(pid, :collect)
    current = with_quotes([{"current", "Quote"}])
    assert {:verify, token} = EditSession.text(pid, {:saved, current, save, %{}, collected})

    # The scoped read has returned. Before its result reaches the session,
    # another writer replaces the quote with an unrelated row.
    replacement = with_quotes([{"replacement", "Other"}])
    :ok = EditSession.text(pid, {:saved, replacement, save, %{}, {:verified, token}})
    bind = {:bind, {:entry, {:leaf, [:quotes], "id-replacement", :text}}, :plain, "Other"}
    assert {:ok, %{name: name}} = EditSession.text(pid, bind)

    assert {:verify, next} = EditSession.text(pid, {:saved, current, save, %{}, {:verified, token}})
    refute next == token
    :ok = EditSession.text(pid, {:saved, replacement, save, %{}, {:verified, next}})
    assert {:ok, %{name: ^name}} = EditSession.text(pid, bind)
  end

  test "a reserved row ID invalidates an earlier read before the save notice" do
    {_, pid} = quote_session()
    bind = {:bind, {:entry, @quote_text}, :plain, "First"}
    assert {:ok, %{name: name}} = EditSession.text(pid, bind)
    {:ok, title} = EditSession.text(pid, {:bind, @key, :plain, "Title"})
    update = edit(%{title | snapshot: Base.decode64!(title.snapshot)}, 0, "New ")
    :ok = EditSession.text(pid, {:update, @key, title.name, update, nil})
    {_, versions, _} = EditSession.text(pid, :collect)
    mode = {:save, versions, %{}}
    assert {:verify, token} = EditSession.text(pid, {:saved, %{with_quotes([]) | title: "New Title"}, mode, %{}, nil})

    # The first read found the older title. While it was in flight, an
    # insert committed. The second read must still compare with the write.
    {:ok, _} = reserve(pid, "current")
    before = %{with_quotes([]) | title: "Title"}
    assert {:verify, next} = EditSession.text(pid, {:saved, before, mode, %{}, {:verified, token}})
    refute next == token
    current = %{with_quotes([{"current", "First"}]) | title: "Title"}
    :ok = EditSession.text(pid, {:saved, current, mode, %{}, {:verified, next}})
    assert EditSession.text(pid, :values).title == "New Title"
    # Both names of the row lead to the binding that was open all along
    assert {:ok, %{name: ^name}} = EditSession.text(pid, bind)
    by_id = {:bind, {:entry, {:leaf, [:quotes], "id-current", :text}}, :plain, "First"}
    assert {:ok, %{name: ^name}} = EditSession.text(pid, by_id)
  end

  test "a successful scalar write invalidates an outside read before the form callback returns" do
    ref = EditSession.ref(Brando.Pages.Page, Ecto.UUID.generate(), :en)
    {:ok, pid, _, _} = EditSession.join_text(ref, [])
    bind = {:bind, @key, :plain, "Title"}
    {:ok, %{name: name} = field} = EditSession.text(pid, bind)
    update = edit(%{field | snapshot: Base.decode64!(field.snapshot)}, 0, "New ")
    :ok = EditSession.text(pid, {:update, @key, name, update, nil})
    {:check, checked} = EditSession.text(pid, :collect_for_save)
    {saved, versions, _} = EditSession.text(pid, {:collect_for_save, checked, [:title]})

    before = %Brando.Pages.Page{title: "Outside"}
    assert {:verify, read} = EditSession.text(pid, {:saved, before, :outside})
    :ok = EditSession.text(pid, {:committed, %{}, %{}, Text.written(saved, versions, %{})})
    assert {:verify, retry} = EditSession.text(pid, {:saved, before, :outside, %{}, {:verified, read}})
    refute retry == read
    assert :ok = EditSession.text(pid, {:saved, struct(before, saved), :outside, %{}, {:verified, retry}})
    assert {:ok, %{name: ^name, value: "New Title"}} = EditSession.text(pid, bind)
    assert Text.dirty(:sys.get_state(pid).text) == %{}
  end

  test "a joiner can edit and save the committed quote after its writer exits before announcing" do
    {ref, pid} = quote_session()
    {:ok, %{name: name}} = EditSession.text(pid, {:bind, {:entry, @quote_text}, :plain, "Quote"})

    writer =
      Task.async(fn ->
        {:ok, ^pid, _, _} = EditSession.join_text(ref, user_id: 2)
        {:ok, _} = reserve(pid, "current")
      end)

    Task.await(writer)
    Brando.EditSessionEditors.await(fn -> not Map.has_key?(:sys.get_state(pid).clients, writer.pid) end)

    # Opened after the commit: this editor knows the row by its id
    {:ok, ^pid, _, _} = EditSession.join_text(ref, user_id: 3)
    key = {:entry, {:leaf, [:quotes], "id-current", :text}}
    assert {:ok, %{name: ^name} = field} = EditSession.text(pid, {:bind, key, :plain, "Quote"})
    update = edit(%{field | snapshot: Base.decode64!(field.snapshot)}, 0, "New ")
    assert :ok = EditSession.text(pid, {:update, key, name, update, nil})
    {_, versions, seen} = EditSession.text(pid, :collect)
    assert %{@quote_text => %{value: "New Quote"}} = EditSession.text(pid, :operations)
    entry = with_quotes([{"current", "New Quote"}])
    mode = {:save, versions, %{}}
    assert {:verify, read} = EditSession.text(pid, {:saved, entry, mode, %{}, seen})
    assert :ok = EditSession.text(pid, {:saved, entry, mode, %{}, {:verified, read}})
    assert {:ok, %{name: ^name, value: "New Quote"}} = EditSession.text(pid, {:bind, key, :plain, "Quote"})
    refute Enum.any?(EditSession.text(pid, :operations), fn {_, held} -> held.pending? end)
  end
end
