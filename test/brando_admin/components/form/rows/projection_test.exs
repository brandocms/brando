defmodule BrandoAdmin.Components.Form.Rows.ProjectionTest do
  # A value typed in one input of an embedded row, cast as the form and a save
  # cast it. Ecto updates a row it finds by its id, and starts any other over.
  # The rest of the row is what is stored, however the relation replaces rows.
  use ExUnit.Case, async: true

  alias Brando.EditSession.Rows, as: Registers
  alias BrandoAdmin.Components.Form.EntryRows
  alias BrandoAdmin.Components.Form.Rows
  alias BrandoAdmin.Components.Form.Rows.Changes
  alias BrandoAdmin.Components.Form.Rows.Grants
  alias Ecto.Changeset

  defmodule Link do
    @moduledoc false
    use Ecto.Schema

    embedded_schema do
      field :label, :string
    end

    def changeset(link, params), do: Ecto.Changeset.cast(link, params, [:label])
  end

  for {name, key} <- [Named: {:id, :binary_id, autogenerate: true}, Nameless: false] do
    defmodule Module.concat(__MODULE__, name) do
      @moduledoc false
      use Ecto.Schema

      @primary_key key
      embedded_schema do
        field :title, :string
        field :note, :string
        field :hours, :map
        embeds_many :links, Link, on_replace: :delete
      end

      def changeset(row, params),
        do: row |> Ecto.Changeset.cast(params, [:title, :note, :hours]) |> Ecto.Changeset.cast_embed(:links)
    end
  end

  alias __MODULE__.Named
  alias __MODULE__.Nameless

  # Without an id Ecto replaces the row for any change, so those options can
  # never take one
  @taken for related <- [Named, Nameless],
             {kind, options} <- [
               many: [:delete, :raise, :mark_as_invalid],
               one: [:update, :delete, :raise, :mark_as_invalid]
             ],
             on_replace <- options,
             related == Named or on_replace in [:update, :delete],
             do: {related, kind, on_replace}
  @refused for kind <- [:many, :one], on_replace <- [:raise, :mark_as_invalid], do: {Nameless, kind, on_replace}

  defmodule Page do
    @moduledoc false
    use Ecto.Schema

    def field({related, kind, on_replace}),
      do: Enum.join([related |> Module.split() |> List.last(), kind, on_replace], "_")

    schema "rows_projection_pages" do
    end
  end

  for {related, kind, on_replace} = shape <- @taken ++ @refused do
    defmodule Module.concat(Page, Page.field(shape)) do
      @moduledoc false
      use Ecto.Schema

      schema "rows_projection_pages" do
        if kind == :many,
          do: embeds_many(:rows, related, on_replace: on_replace),
          else: embeds_one(:rows, related, on_replace: on_replace)
      end
    end
  end

  defp stored({related, kind, _} = shape) do
    rows =
      for name <- if(kind == :many, do: ["one", "two"], else: ["one"]) do
        row = struct!(related, title: name, note: "Note #{name}", hours: %{"open" => name})
        row = %{row | links: [%Link{id: "link-#{name}", label: "Link #{name}"}]}
        if related == Named, do: %{row | id: name}, else: row
      end

    struct!(Module.concat(Page, Page.field(shape)), id: 1, rows: if(kind == :many, do: rows, else: hd(rows)))
  end

  defp context(%schema{} = page, registers \\ %{}),
    do: Rows.context(page, registers, Grants.new(Grants.lists(schema, nil), [:rows], true), %Rows{})

  defp cast(page, params), do: page |> Changeset.cast(params, []) |> Changeset.cast_embed(:rows)
  defp projected(ctx, purpose), do: Map.new(Rows.project(ctx, purpose), fn {field, rows} -> {to_string(field), rows} end)

  # Without the ids of the links, which are new in a row that is started over
  defp plain(page), do: for(row <- List.wrap(page.rows), do: %{row | links: Enum.map(row.links, & &1.label)})

  for shape <- @taken, purpose <- [:show, :cast, :collect] do
    @tag shape: shape, purpose: purpose
    test "#{Page.field(shape)}: a change to one input leaves the rest of its row, for #{purpose}", c do
      page = stored(c.shape)
      ctx = context(page)
      [{row, _} | _] = Rows.rows(ctx, [:rows])
      edit = Changes.leaf_edit(ctx, [:rows], row, :title, "Changed", source: :input)
      registers = EntryRows.apply_edits(%{}, [edit], %{user_id: 1, form: nil}, 1)

      changeset = cast(page, page |> context(registers) |> projected(c.purpose))
      assert changeset.valid?
      [first | rest] = plain(page)
      assert changeset |> Changeset.apply_changes() |> plain() == [%{first | title: "Changed"} | rest]
    end
  end

  # A form that opens such an entry, or saves something else in it
  for shape <- @refused, purpose <- [:show, :cast, :collect] do
    @tag shape: shape, purpose: purpose
    test "#{Page.field(shape)}: rows nobody has touched are left alone, for #{purpose}", c do
      page = stored(c.shape)
      assert %{valid?: true, changes: changes} = cast(page, page |> context() |> projected(c.purpose))
      assert changes == %{}
      assert Registers.stored_rows(page, [:rows], context(page).names) != []
    end
  end

  # As a save does that writes a list. Another field's stored value, which a save can have
  # made another than it was asked for, isn't read then.
  test "the rows being read again says nothing of the entry's other fields" do
    socket = EntryRows.read_at(%Phoenix.LiveView.Socket{})
    settled = %{pending?: false, value: "Title", initial: "Title", observed: Rows.now()}
    socket = EntryRows.rows_read_at(socket)
    assert EntryRows.newer?(socket, settled)
    refute Rows.newer?(EntryRows.state(socket), settled)
    refute socket |> EntryRows.read_at() |> EntryRows.newer?(settled)
  end
end
