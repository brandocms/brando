defmodule Brando.Doctor.Checks.SubformRichText do
  @moduledoc """
  Fields that print as rich text on the row itself, but as escaped text
  through its owner. A component-only subform gives no rule, so the row
  keeps its own.
  """
  use Brando.Doctor.Check
  use Gettext, backend: Brando.Gettext

  alias Brando.Blueprint
  alias Brando.Blueprint.Relations
  alias Brando.RichText

  @impl true
  def id, do: "subform_rich_text"

  @impl true
  def label, do: dgettext("doctor", "Rich text in subforms")

  @impl true
  def run(_context) do
    (Blueprint.list_blueprints() ++ Blueprint.brando_blueprints())
    |> Enum.uniq()
    |> evaluate()
  end

  @doc "Checks each row relation against the fields its owner prints as rich text."
  def evaluate(blueprints) do
    items =
      for owner <- blueprints,
          %{type: type, name: name, opts: %{module: row}} <- Relations.__relations__(owner),
          type in [:belongs_to, :has_one, :has_many, :many_to_many, :embeds_one, :embeds_many],
          fields = RichText.row_fields_for_printing(owner, name),
          Code.ensure_loaded?(row),
          field <- RichText.fields_for_printing(row) -- fields,
          do: "#{inspect(owner)}.#{name}.#{field}"

    case items do
      [] ->
        ok(dgettext("doctor", "no subform escapes a row's rich text"))

      items ->
        warning(
          dngettext(
            "doctor",
            "%{count} rich text field prints as escaped text through its owner",
            "%{count} rich text fields print as escaped text through their owner",
            length(items)
          ),
          fix: dgettext("doctor", "draw each field as :rich_text in the owner's subform to print its markup"),
          items: Enum.sort(items)
        )
    end
  end
end
