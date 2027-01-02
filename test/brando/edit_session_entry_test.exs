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
    latest = Entry.project(Entry.saved(text, saved))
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
    mode = {:save, Text.versions(text), %{}}
    verification = Text.verification(nil, 1, stored, mode, text)
    proof = Text.confirmed({:verified, verification}, stored, mode, [])
    notice = Entry.confirmation(held, proof, stored)
    saved = Entry.confirmed_fields(notice, stored, [])
    assert Text.written(%{title: :removed, featured: :unloaded}, Text.versions(text), %{}) == %{}

    assert Map.new(notice, fn {key, marker} -> {key, marker.operation} end) ==
             %{title: held.title.operation, featured: held.featured.operation}

    assert %{title: %{pending?: false, value: nil}, featured: %{pending?: false, value: false}} = saved

    # A first bind can precede the acknowledgement of an ordinary clear.
    {:ok, _, bound} = Text.bind(text, {:entry, :title}, :plain, "")
    {_, [], confirmed} = Entry.restore(bound, saved)
    assert %{title: %{pending?: false, initial: "", value: ""}, featured: %{value: false}} = Entry.project(confirmed)

    {later, [], _} = Entry.edit(text, [change(:title, "Later", 1)], @peer, 1)

    for [first, second] <- [[saved, later], [later, saved]] do
      {_, [], text} = Entry.restore(nil, first)
      {_, [], text} = Entry.restore(text, second)
      assert %{title: %{pending?: true, value: "Later"}} = Entry.project(text)
    end
  end

  test "a losing edit and its retirement still advance that writer's stream" do
    first = change(:title, "Edited", 1)
    {held, [], text} = Entry.edit(nil, [first], @author, 1)
    private = %{title: ~s(<p onclick="example">Private</p>)}
    {recent, [], _} = Entry.edit(nil, [first], @peer, 2)

    # Both a private write and a private baseline read after an ordinary
    # write retire the same public input without exposing its replacement.
    retired =
      for {versions, row} <- [
            {Text.versions(text), %{title: "Edited"}},
            {%{title: {:private, held.title.operation}}, private}
          ] do
        notice = Entry.confirmation(held, {:verified, versions, []}, row)
        refute inspect(notice) =~ "Private"
        fields = Entry.confirmed_fields(notice, private, [:title])
        assert %{title: %{retired?: true}} = fields
        refute inspect(fields) =~ "Private"
        fields
      end

    for earlier <- [held | retired], order <- [[earlier, recent], [recent, earlier]] do
      text = Enum.reduce(order ++ order, nil, fn replica, text -> elem(Entry.restore(text, replica), 2) end)
      assert %{title: %{pending?: true, operation: %{author_id: 21}}} = Entry.project(text)
      {_, [], restarted} = Entry.restore(nil, Entry.replicas(text))
      assert {%{}, [], ^restarted} = Entry.edit(restarted, [first], @author, 3)
      assert {%{title: _}, [], _} = Entry.edit(restarted, [change(:title, "Next", 2)], @author, 3)
      assert {%{other: _}, [], _} = Entry.edit(restarted, [change(:other, "", 1)], @author, 3)
    end
  end

  test "an older input committed last moves the baseline even when the newer edit was verified" do
    {first, [], before} = Entry.edit(nil, [change(:title, "First", 1)], @author, 1)
    {last, [], after_edit} = Entry.edit(before, [change(:title, " Second ", 1)], @peer, 1)
    recent = Entry.confirmation(last, {:verified, Text.versions(after_edit), []}, %{title: "Second"})
    newer = Entry.confirmed_fields(recent, %{title: "Second"}, [])

    for value <- ["First", "Second"],
        prior = Entry.confirmation(first, {:verified, Text.versions(before), []}, %{title: value}),
        older = Entry.confirmed_fields(prior, %{title: value}, []),
        observations <- [[last, older, newer], [older, newer, last], [newer, older, last]] do
      text = Enum.reduce(observations, nil, fn replica, text -> elem(Entry.restore(text, replica), 2) end)
      assert %{initial: ^value, value: "Second"} = title = Entry.project(text).title
      assert title.operation == last.title.operation
      assert title.pending? == (value != "Second")
    end
  end

  test "a late read acknowledges normalization without assigning the outside value to the edit" do
    {first, [], before} = Entry.edit(nil, [change(:title, "First", 1)], @author, 1)
    {last, [], edited} = Entry.edit(before, [change(:title, " Second ", 1)], @peer, 1)
    recent = Entry.confirmation(last, {:verified, Text.versions(edited), []}, %{title: "Second"})
    prior = Entry.confirmation(first, {:verified, Text.versions(before), []}, %{title: "First"})
    refute inspect(recent) =~ "Second"

    # Both notices are delivered after the second commit. Without evidence
    # of that commit the scoped row is an ordinary outside replacement.
    newer = Entry.confirmed_fields(recent, %{title: "First"}, [])
    older = Entry.confirmed_fields(prior, %{title: "First"}, [])
    {_, [], read} = Entry.restore(edited, newer)
    assert %{value: "First", pending?: false} = Entry.project(read).title
    refute Entry.allowed?(Entry.project(read).title, &(&1 == "First"))
    refute inspect(Entry.collect(read, Text.versions(read))) =~ "Second"

    for messages <- [[newer, older], [older, newer]] do
      text = Enum.reduce(messages ++ messages, edited, fn replica, text -> elem(Entry.restore(text, replica), 2) end)
      assert %{value: " Second ", initial: "First", pending?: true} = Entry.project(text).title
    end
  end

  test "binding a typed field, replaying a delta and replacing it leave one value and version" do
    ref = EditSession.ref(Brando.Pages.Page, Ecto.UUID.generate())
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
    ref = EditSession.ref(Brando.Pages.Page, Ecto.UUID.generate())
    {:ok, pid, _, _} = EditSession.join_text(ref, user_id: 20, rich: [:body])

    for kind <- [:rich, :plain] do
      assert :error = EditSession.text(pid, {:bind, {:entry, :body}, kind, "<script>bad()</script>"})
      assert is_nil(:sys.get_state(pid).text)
    end
  end

  test "a server operation cannot seed a redacted field, a nested password or refused markup" do
    schema = Brando.OptionCompatibility.AttributeMatrix
    assert :database_field in schema.__schema__(:redact_fields)
    ref = EditSession.ref(schema, Ecto.UUID.generate())
    {:ok, pid, _, _} = EditSession.join_text(ref, user_id: 20, rich: [:body])

    edits = [
      change(:database_field, "secret", 1),
      change(:password_confirmation, "secret", 1),
      change(:settings, %{"account" => %{"current_password" => "secret"}}, 1),
      change(:body, "<script>bad()</script>", 1),
      change(:title, "Keep", 1)
    ]

    # Nor in one of a field's languages
    edits = [change({:database_field, "en"}, "secret", 1) | edits]
    assert {:ok, accepted} = EditSession.text(pid, {:fields, edits})
    assert Map.keys(accepted) == [:title]
    assert :error = EditSession.text(pid, {:bind, {:entry, :database_field}, :plain, "secret"})
    assert EditSession.text(pid, :values) == %{title: "Keep"}
    refute inspect(:sys.get_state(pid).text) =~ "secret"
  end

  test "a refused outside value cannot replace a bound field or enter the next save" do
    for kind <- [:rich, :plain] do
      ref = EditSession.ref(Brando.SyncTest.Article, Ecto.UUID.generate())
      {:ok, pid, _, _} = EditSession.join_text(ref, user_id: 20, rich: [:subtitle])
      {:ok, _} = EditSession.text(pid, {:bind, {:entry, :subtitle}, kind, "<p>Safe</p>"})
      restored = %Brando.SyncTest.Article{subtitle: "<script>bad()</script>"}
      {:verify, read} = EditSession.text(pid, {:saved, restored, :outside})
      :ok = EditSession.text(pid, {:saved, restored, :outside, %{}, {:verified, read}})
      assert %{} == :sys.get_state(pid).text.fields
      assert {%{}, %{}, _} = EditSession.text(pid, {:collect_for_save, %{}, []})
    end
  end
end
