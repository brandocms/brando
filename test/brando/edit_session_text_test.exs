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
end
