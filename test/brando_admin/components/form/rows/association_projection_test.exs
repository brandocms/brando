defmodule BrandoAdmin.Components.Form.Rows.AssociationProjectionTest do
  # Rows of a table of their own, cast as the form and a save cast them, for
  # every way a relation can replace its rows. Ecto refuses some of them, or
  # raises, when a row is left out.
  use ExUnit.Case, async: true

  alias Brando.Blueprint.Forms
  alias Brando.EditSession.Rows, as: Registers
  alias BrandoAdmin.Components.Form.EntryRows
  alias BrandoAdmin.Components.Form.Rows
  alias BrandoAdmin.Components.Form.Rows.Changes
  alias BrandoAdmin.Components.Form.Rows.Grants
  alias Ecto.Changeset

  defmodule Row do
    @moduledoc false
    use Ecto.Schema

    schema "association_projection_rows" do
      field :title, :string
      field :note, :string
      field :page_id, :id
    end

    def changeset(row, params), do: Ecto.Changeset.cast(row, params, [:title, :note])
  end

  # Its rows can say themselves that they go, as a multi-select's join does
  defmodule MarkedRow do
    @moduledoc false
    use Ecto.Schema

    schema "association_projection_rows" do
      field :title, :string
      field :note, :string
      field :page_id, :id
      field :marked_as_deleted, :boolean, virtual: true, default: false
    end

    def __allow_mark_as_deleted__, do: true

    def changeset(row, params) do
      changeset = Ecto.Changeset.cast(row, params, [:title, :note, :marked_as_deleted])
      if changeset.changes[:marked_as_deleted], do: %{changeset | action: :delete}, else: changeset
    end
  end

  @lists for related <- [Row, MarkedRow],
             on_replace <- [:raise, :mark_as_invalid, :nilify, :delete, :delete_if_exists],
             do: {related, :many, on_replace}
  @ones for on_replace <- [:raise, :mark_as_invalid, :nilify, :update, :delete], do: {Row, :one, on_replace}
  @links for on_replace <- [:raise, :mark_as_invalid, :delete], do: {Row, :links, on_replace}
  @shapes @lists ++ @ones ++ @links

  defmodule Page do
    @moduledoc false
    def name({related, kind, on_replace}),
      do: Enum.join([related |> Module.split() |> List.last(), kind, on_replace], "_")
  end

  for {related, kind, on_replace} = shape <- @shapes do
    defmodule Module.concat(Page, Page.name(shape)) do
      @moduledoc false
      use Ecto.Schema

      schema "association_projection_pages" do
        case kind do
          :many ->
            has_many(:rows, related, foreign_key: :page_id, on_replace: on_replace)

          :one ->
            has_one(:rows, related, foreign_key: :page_id, on_replace: on_replace)

          :links ->
            many_to_many(:rows, related, join_through: "joins", join_keys: [page: :id, row: :id], on_replace: on_replace)
        end
      end
    end
  end

  defp stored({related, kind, _} = shape) do
    rows = for id <- 1..if(kind == :one, do: 1, else: 2), do: struct!(related, id: id, title: "T#{id}", note: "N#{id}")
    rows = Enum.map(rows, &Ecto.put_meta(&1, state: :loaded))
    page = struct!(Module.concat(Page, Page.name(shape)), id: 1, rows: if(kind == :one, do: hd(rows), else: rows))
    Ecto.put_meta(page, state: :loaded)
  end

  # The form that draws the rows, as a schema of its own has no Blueprint
  defp form do
    inputs = for name <- [:title, :note], do: %Forms.Input{name: name, type: :text, opts: []}
    subform = %Forms.Subform{name: :rows, sub_fields: inputs}
    %Forms.Form{name: :default, tabs: [%Forms.Tab{name: "Content", fields: [%Forms.Fieldset{fields: [subform]}]}]}
  end

  defp context(%schema{} = page, registers \\ %{}),
    do: Rows.context(page, registers, Grants.new(Grants.lists(schema, form()), [:rows], true), %Rows{})

  defp edited(page, edits),
    do: context(page, EntryRows.apply_edits(%{}, edits.(context(page)), %{user_id: 1, form: nil}, 1))

  # The changeset the form shows, or a save writes, of `ctx`
  defp cast(ctx, {_, :links, _}, purpose) do
    lookup = fn ids -> for id <- ids, do: struct!(Row, id: String.to_integer(to_string(id))) end
    changeset = Changeset.cast(ctx.entry, projected(ctx, purpose), [])
    Rows.dress(Brando.M2M.cast_collection(changeset, :rows, lookup, false), ctx, Rows.project(ctx, purpose), purpose)
  end

  defp cast(ctx, _, purpose) do
    changeset = ctx.entry |> Changeset.cast(projected(ctx, purpose), []) |> Changeset.cast_assoc(:rows)
    Rows.dress(changeset, ctx, Rows.project(ctx, purpose), purpose)
  end

  defp projected(ctx, purpose), do: Map.new(Rows.project(ctx, purpose), fn {field, rows} -> {to_string(field), rows} end)
  defp rows(changeset), do: changeset |> Changeset.apply_changes() |> Map.fetch!(:rows) |> List.wrap()

  for shape <- @lists ++ @ones, purpose <- [:show, :cast, :collect] do
    @tag shape: shape, purpose: purpose
    test "#{Page.name(shape)}: a change to one input leaves the rest, for #{purpose}", c do
      page = stored(c.shape)
      ctx = edited(page, &[Changes.leaf_edit(&1, [:rows], "id-1", :title, "Changed", source: :input)])
      changeset = cast(ctx, c.shape, c.purpose)
      assert changeset.valid?
      [first | rest] = List.wrap(page.rows)
      assert rows(changeset) == [%{first | title: "Changed"} | rest]
    end
  end

  # What Ecto can't take out stays, in the form too
  for {related, kind, on_replace} = shape <- @shapes, purpose <- [:show, :collect] do
    stays? =
      (on_replace == :raise and related != MarkedRow) or (kind == :one and on_replace == :update)

    @tag shape: shape, purpose: purpose, stays?: stays?
    test "#{Page.name(shape)}: a row that is removed #{if stays?, do: "stays", else: "goes"}, for #{purpose}", c do
      page = stored(c.shape)
      ctx = edited(page, &[Changes.remove(&1, [:rows], "id-1", source: :input)])
      left = if c.stays?, do: List.wrap(page.rows), else: tl(List.wrap(page.rows))
      assert for({row, _} <- Rows.rows(ctx, [:rows]), do: row) == Enum.map(left, &"id-#{&1.id}")

      changeset = cast(ctx, c.shape, c.purpose)
      # A relation declared to refuse a replacement says so in the form
      {related, _, on_replace} = c.shape
      assert changeset.valid? == (on_replace != :mark_as_invalid or related == MarkedRow)
      if changeset.valid?, do: assert(Enum.map(rows(changeset), & &1.id) == Enum.map(left, & &1.id))
    end
  end

  # A form counts the rows it draws, and an input is named by that
  test "a row that says it goes is none of the form's" do
    shape = {MarkedRow, :many, :raise}
    ctx = edited(stored(shape), &[Changes.remove(&1, [:rows], "id-1", source: :input)])
    changeset = cast(ctx, shape, :show)
    [form] = Phoenix.HTML.FormData.to_form(changeset, Phoenix.Component.to_form(changeset), :rows, [])
    assert {form.index, form.data.id} == {0, 2}
    assert [%{action: :delete}] = Enum.filter(cast(ctx, shape, :collect).changes.rows, &(&1.data.id == 1))
  end

  for on_replace <- [:raise, :delete], purpose <- [:show, :collect] do
    @tag shape: {Row, :links, on_replace}, purpose: purpose
    test "a record linked beside the others, on_replace #{on_replace}, for #{purpose}", c do
      ctx = edited(stored(c.shape), &Changes.insert(&1, [:rows], "id-3", "id-2", source: :input))
      changeset = cast(ctx, c.shape, c.purpose)
      assert changeset.valid?
      assert Enum.map(rows(changeset), & &1.id) == [1, 2, 3]
    end
  end

  # The entry was read without its rows: nothing says there are none
  test "rows that were not read are left out of the cast, whatever is pending in them" do
    page = %{
      stored({Row, :many, :delete})
      | rows: %Ecto.Association.NotLoaded{__field__: :rows, __owner__: nil, __cardinality__: :many}
    }

    ctx = edited(page, &[Changes.remove(&1, [:rows], "id-1", source: :input)])
    assert Rows.unloaded?(ctx, [:rows])
    assert Rows.project(ctx, :collect) == %{}
    assert Registers.stored_rows(page, [:rows], ctx.names) == :unloaded
  end
end
