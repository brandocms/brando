defmodule Brando.Content.TableRow do
  @moduledoc """
  Blueprint for table rows

  Table rows are used in blocks for a flexible table structure.
  """

  use Brando.Blueprint,
    application: "Brando",
    domain: "Content",
    schema: "TableRow",
    singular: "table_row",
    plural: "table_rows",
    gettext_module: Brando.Gettext

  use Gettext, backend: Brando.Gettext

  @type t :: %__MODULE__{}

  trait :sequenced
  trait :timestamped

  identifier false
  persist_identifier false

  attributes do
    # See `Brando.Content.Block`'s `sync_uid`.
    attribute :sync_uid, :string
  end

  relations do
    relation :block, :belongs_to, module: Brando.Content.Block

    relation :vars, :has_many,
      module: Brando.Content.Var,
      on_replace: :delete_if_exists,
      preload_order: [asc: :sequence, asc: :id],
      cast: true
  end

  translations do
    context :naming do
      translate :singular, t("table row")
      translate :plural, t("table rows")
    end
  end

  @doc """
  What names a row in its table for as long as it is there: its `sync_uid`, or `r` and
  its ID when it was stored without one. Given as a struct or params. A row that is not
  stored yet and has no `sync_uid` has no name: `nil`.
  """
  @spec name(struct() | map()) :: String.t() | nil
  def name(row), do: with(nil <- value(row, :sync_uid), id when id != nil <- value(row, :id), do: "r#{id}")

  defp value(row, key) do
    value = Map.get(row, key) || Map.get(row, to_string(key))
    if value != "", do: value
  end
end
