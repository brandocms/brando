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

  # A relation a form draws, which its Blueprint doesn't cast
  defmodule Uncast do
    @moduledoc false
    use Brando.Blueprint,
      application: "Brando",
      domain: "AssociationProjectionTest",
      schema: "Uncast",
      singular: "uncast",
      plural: "uncasts",
      gettext_module: Brando.Gettext

    table "association_projection_pages"
    identifier false
    persist_identifier false

    relations do
      relation :rows, :has_many, module: Brando.RowsTest.TourStop, foreign_key: :tour_id, on_replace: :delete
    end

    forms do
      form do
        tab "Content" do
          fieldset do
            inputs_for :rows do
              cardinality :many
              style :inline
              default %{}

              input :label, :text
              input :minutes, :number
            end
          end
        end
      end
    end
  end

  # A trait of the site's own casts the rows by a callback: a stop takes as many
  # minutes as its label has letters, and nobody types them
  defmodule CastsRows do
    @moduledoc false
    use Brando.Trait

    def changeset_mutator(_, _, changeset, _, _), do: Changeset.cast_assoc(changeset, :rows, with: &row/2)

    def row(row, params) do
      changeset = Changeset.cast(row, params, [:label])
      Changeset.put_change(changeset, :minutes, String.length(Changeset.get_field(changeset, :label) || ""))
    end
  end

  defmodule CastByTrait do
    @moduledoc false
    use Brando.Blueprint,
      application: "Brando",
      domain: "AssociationProjectionTest",
      schema: "CastByTrait",
      singular: "cast_by_trait",
      plural: "cast_by_traits",
      gettext_module: Brando.Gettext

    table "association_projection_pages"
    identifier false
    persist_identifier false

    trait CastsRows

    relations do
      relation :rows, :has_many, module: Brando.RowsTest.TourStop, foreign_key: :tour_id, on_replace: :delete
    end

    forms do
      form do
        tab "Content" do
          fieldset do
            inputs_for :rows do
              cardinality :many
              style :inline
              default %{}

              input :label, :text
              input :minutes, :number
            end
          end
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
  defp form(schema), do: if(function_exported?(schema, :__forms__, 0), do: hd(schema.__forms__()), else: form())

  defp form do
    inputs = for name <- [:title, :note], do: %Forms.Input{name: name, type: :text, opts: []}
    subform = %Forms.Subform{name: :rows, sub_fields: inputs}
    %Forms.Form{name: :default, tabs: [%Forms.Tab{name: "Content", fields: [%Forms.Fieldset{fields: [subform]}]}]}
  end

  defp context(%schema{} = page, registers \\ %{}),
    do: Rows.context(page, registers, Grants.new(Grants.lists(schema, form(schema)), [:rows], true), %Rows{})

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

  describe "a relation without cast: true that a form draws" do
    defp typed(schema, name, value) do
      row = Ecto.put_meta(%Brando.RowsTest.TourStop{id: 1, label: "One", minutes: 3}, state: :loaded)
      page = schema |> struct(id: 1, rows: [row]) |> Ecto.put_meta(state: :loaded)
      edited(page, &[Changes.leaf_edit(&1, [:rows], "id-1", name, value, source: :input)])
    end

    defp cast_blueprint(%{entry: %schema{} = page} = ctx, purpose) do
      changeset = schema.changeset(page, projected(ctx, purpose), :system)
      projected = Rows.project(ctx, purpose)
      changeset |> Rows.cast_rest(ctx, projected, :system) |> Rows.dress(ctx, projected, purpose) |> rows()
    end

    for purpose <- [:show, :collect] do
      @tag purpose: purpose
      test "is cast by the form, for #{purpose}", c do
        assert [%{id: 1, label: "Eleven", minutes: 3}] = Uncast |> typed(:label, "Eleven") |> cast_blueprint(c.purpose)
        assert [%{id: 1, label: "One", minutes: 9}] = Uncast |> typed(:minutes, "9") |> cast_blueprint(c.purpose)
      end

      @tag purpose: purpose
      test "is as the site's own cast of it made it, for #{purpose}", c do
        assert [%{id: 1, label: "Eleven", minutes: 6}] =
                 CastByTrait |> typed(:label, "Eleven") |> cast_blueprint(c.purpose)

        # Which can find nothing to change
        assert [%{id: 1, label: "One", minutes: 3}] = CastByTrait |> typed(:minutes, "9") |> cast_blueprint(c.purpose)
      end
    end
  end

  # Whether an input is hidden is asked of the row alone, when a save collects it
  test "a row with a gallery can be read by the conditions of its inputs" do
    row = Ecto.put_meta(%Brando.RowsTest.TourStop{id: 1, label: "One"}, state: :loaded)
    tour = Ecto.put_meta(%Brando.RowsTest.Tour{id: 1, stops: [row]}, state: :loaded)
    registers = &EntryRows.apply_edits(%{}, &1, %{user_id: 1, form: nil}, 1)
    grants = Grants.new(Grants.lists(Brando.RowsTest.Tour, form(Brando.RowsTest.Tour)), [:stops], true)
    ctx = Rows.context(tour, %{}, grants, %Rows{})
    edits = [Changes.leaf_edit(ctx, [:stops], "id-1", :label, "Changed", source: :input)]
    ctx = Rows.context(tour, registers.(edits), grants, %Rows{})
    assert Rows.row_form(ctx, [:stops], "id-1")[:label].value == "Changed"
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
