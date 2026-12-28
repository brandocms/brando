defmodule Brando.EditSession.EntryTest do
  use ExUnit.Case, async: true

  alias Brando.EditSession
  alias Brando.EditSession.Entry
  alias Brando.EditSession.Text

  @author %{user_id: 20, form: :main}
  @peer %{user_id: 21, form: :details}

  defp change(key, value, sequence) do
    %{key: key, value: value, source: :input, initial: "", identity: %{stream: "browser", sequence: sequence}}
  end

  test "a delayed generated slug cannot replace a manual edit made during validation" do
    {before, [], text} = Entry.edit(nil, [change(:slug, "", 1)], @author, 1)
    slug = change(:slug, "from-title", 2) |> Map.merge(%{order: before.slug.order, source: :derived})
    {manual, [], text} = Entry.edit(text, [change(:slug, "manual", 1)], @peer, 1)
    {changes, [], text} = Entry.edit(text, [change(:title, "From title", 2), slug], @author, 1)
    assert Map.keys(changes) == [:title]
    assert Text.values(text) == %{title: "From title", slug: "manual"}
    assert Entry.project(text).slug == manual.slug
    assert is_nil(text.doc)
  end

  test "an acknowledgement survives rejoining with an earlier copy of the same edit" do
    {pending, [], text} = Entry.edit(nil, [change(:title, "Edit", 1)], @author, 1)
    versions = Text.versions(text)
    {[], saved, []} = Text.saved(text, %{title: "Edit"}, {:verified, versions, []})
    latest = Entry.project(Entry.saved(text, saved, 1))
    assert latest.title.operation == pending.title.operation
    refute latest.title.pending?

    for [first, second] <- [[latest, pending], [pending, latest]] do
      {_, [], text} = Entry.restore(nil, first)
      {_, [], text} = Entry.restore(text, second)
      refute Entry.project(text).title.pending?
      {changes, [], ^text} = Entry.edit(text, [change(:title, "Late", 1)], @author, 2)
      assert changes == %{}
      {changes, [], text} = Entry.edit(text, [change(:title, "New", 2)], @author, 2)
      assert changes.title.pending?
      assert Text.values(text) == %{title: "New"}
    end
  end

  test "verification after a session exits acknowledges a clear and a false value without replacing a later input" do
    {held, [], text} = Entry.edit(nil, [change(:title, "", 1), change(:featured, "false", 2)], @author, 1)
    stored = %{title: nil, featured: false}
    {receipts, saved} = Entry.interrupted(held, stored, {:verified, Text.versions(text), []}, [])
    assert receipts == %{title: held.title.operation, featured: held.featured.operation}
    assert %{title: %{pending?: false, value: nil}, featured: %{pending?: false, value: false}} = saved
    {later, [], _} = Entry.edit(text, [change(:title, "Later", 1)], @peer, 1)

    for [first, second] <- [[saved, later], [later, saved]] do
      {_, [], text} = Entry.restore(nil, first)
      {_, [], text} = Entry.restore(text, second)
      assert %{title: %{pending?: true, value: "Later"}} = Entry.project(text)
    end
  end

  test "binding a typed field, replaying a delta and replacing it leave one value and version" do
    ref = EditSession.ref(Brando.Pages.Page, System.unique_integer([:positive]))
    {:ok, pid, _, _} = EditSession.join_text(ref, user_id: 20, form: :main)
    {:ok, %{title: typed}} = EditSession.text(pid, {:fields, [change(:title, "Typed", 1)]})
    {:ok, binding} = EditSession.text(pid, {:bind, {:entry, :title}, :plain, "Stale"})
    assert binding.value == "Typed"
    assert EditSession.text(pid, :operations).title == typed
    doc = Yex.Doc.new()
    :ok = Yex.apply_update(doc, Base.decode64!(binding.snapshot))
    vector = Yex.encode_state_vector!(doc)
    :ok = Yex.Text.insert(Yex.Doc.get_text(doc, binding.name), 5, "!")
    delta = Base.encode64(Yex.encode_state_as_update!(doc, vector))
    update = {:update, {:entry, :title}, binding.name, delta, nil}
    assert :ok = EditSession.text(pid, update)
    accepted = EditSession.text(pid, :operations).title
    assert accepted.value == "Typed!"
    assert accepted.operation.source == :text
    refute accepted.version == typed.version
    assert :ok = EditSession.text(pid, update)
    assert EditSession.text(pid, :operations).title == accepted

    reset = %{change(:title, "Restored", 2) | source: :restore}
    {:ok, %{title: restored}} = EditSession.text(pid, {:fields, [reset]})
    assert :error = EditSession.text(pid, update)
    {:ok, rebound} = EditSession.text(pid, {:bind, {:entry, :title}, :plain, "Stale"})
    assert rebound.name != binding.name
    assert rebound.value == "Restored"
    assert EditSession.text(pid, :operations).title == restored
    assert EditSession.text(pid, :values) == %{title: "Restored"}
  end

  test "a rejected value never seeds a rich binding or its alternate plain form" do
    ref = EditSession.ref(Brando.Pages.Page, System.unique_integer([:positive]))
    {:ok, pid, _, _} = EditSession.join_text(ref, user_id: 20, rich: [:body])

    for kind <- [:rich, :plain] do
      assert :error = EditSession.text(pid, {:bind, {:entry, :body}, kind, "<script>bad()</script>"})
      assert is_nil(:sys.get_state(pid).text)
    end
  end

  test "a server operation cannot seed a redacted field, a nested password or refused markup" do
    schema = Brando.OptionCompatibility.AttributeMatrix
    assert :database_field in schema.__schema__(:redact_fields)
    ref = EditSession.ref(schema, System.unique_integer([:positive]))
    {:ok, pid, _, _} = EditSession.join_text(ref, user_id: 20, rich: [:body])

    edits = [
      change(:database_field, "secret", 1),
      change(:password_confirmation, "secret", 1),
      change(:settings, %{"account" => %{"current_password" => "secret"}}, 1),
      change(:body, "<script>bad()</script>", 1),
      change(:title, "Keep", 1)
    ]

    assert {:ok, accepted} = EditSession.text(pid, {:fields, edits})
    assert Map.keys(accepted) == [:title]
    assert :error = EditSession.text(pid, {:bind, {:entry, :database_field}, :plain, "secret"})
    assert EditSession.text(pid, :values) == %{title: "Keep"}
    refute inspect(:sys.get_state(pid).text) =~ "secret"
  end

  test "a refused outside value cannot replace a bound field or enter the next save" do
    for kind <- [:rich, :plain] do
      ref = EditSession.ref(Brando.Pages.Page, System.unique_integer([:positive]))
      {:ok, pid, _, _} = EditSession.join_text(ref, user_id: 20, rich: [:body])
      {:ok, _} = EditSession.text(pid, {:bind, {:entry, :body}, kind, "<p>Safe</p>"})
      restored = %{body: "<script>bad()</script>"}
      {:verify, read} = EditSession.text(pid, {:saved, restored, :outside})
      :ok = EditSession.text(pid, {:saved, restored, :outside, %{}, {:verified, read}})
      assert %{} == :sys.get_state(pid).text.fields
      assert {%{}, %{}, _} = EditSession.text(pid, :collect_for_save)
    end
  end
end
