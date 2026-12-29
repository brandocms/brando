defmodule BrandoAdmin.Components.Form.Rows.RecoveryTest do
  # What a recovery copy calls a row: its first text that is the author's to keep.
  use ExUnit.Case, async: true

  alias Brando.EditSession.Rows, as: Registers
  alias BrandoAdmin.Components.Form.EntryRows
  alias BrandoAdmin.Components.Form.Rows
  alias BrandoAdmin.Components.Form.Rows.Changes
  alias BrandoAdmin.Components.Form.Rows.Grants
  alias BrandoAdmin.Components.Form.Rows.Recovery

  @author 20
  @links [:links]

  defmodule Link do
    @moduledoc false
    use Ecto.Schema

    @derive_inspect_for_redacted_fields false

    embedded_schema do
      field :access_token, :string, redact: true
      field :label, :string
      field :url, :string
      field :note, :string
    end
  end

  defmodule Page do
    @moduledoc false
    use Ecto.Schema

    schema "rows_recovery_pages" do
      embeds_many :links, Link
    end
  end

  test "a row is called by its stored text, never by a secret one" do
    assert [%{"name" => "note", "label" => "Prices"}] = typed(ctx(), :note, "Mine")
  end

  test "a colleague's unsaved text is not used" do
    ctx = EntryRows.apply_edits(%{}, [leaf(ctx(), :label, "Theirs")], %{user_id: 21, form: nil}, 1) |> ctx()

    assert [%{"name" => "note", "label" => "/prices"}] = typed(ctx, :note, "Mine")
  end

  # The author typed it before the input was locked
  test "text in an input that is closed to the author by now is not used" do
    key = Registers.leaf(@links, "id-1", :label)

    held =
      %{}
      |> EntryRows.apply_edits([leaf(ctx(), :label, "Before")], %{user_id: @author, form: nil}, 1)
      |> Map.update!(key, &(&1 |> Map.drop([:value, :initial, :displaced]) |> Map.put(:withheld?, true)))

    assert [%{"name" => "note", "label" => "Prices"}] = typed(ctx(held), :note, "Mine")
  end

  defp ctx(registers \\ %{}) do
    entry = %Page{id: 1, links: [%Link{id: "1", access_token: "secret", label: "Prices", url: "/prices"}]}
    Rows.context(entry, registers, Grants.new(Grants.lists(Page, nil), [:links], true), %Rows{})
  end

  defp leaf(ctx, name, value), do: Changes.leaf_edit(ctx, @links, "id-1", name, value, source: :input)

  defp typed(ctx, name, value) do
    registers = EntryRows.apply_edits(ctx.registers, [leaf(ctx, name, value)], %{user_id: @author, form: nil}, 2)
    ctx.registers |> Map.merge(registers) |> ctx() |> Recovery.own(@author) |> Map.fetch!("own")
  end
end
