defmodule Brando.Doctor.Checks.SubformControls do
  @moduledoc """
  Many-subforms whose editors cannot reorder or remove rows: an `inputs_for`
  over a `has_many, cast: true` or `embeds_many` relation without
  `sort_param` or `drop_param` leaves out the drag handle or the remove
  button. The rule is the one behind the form's compile warning.
  `mix brando.migrate55` adds the options. A `has_many` that such a subform
  removes rows from without an `on_replace:` (Ecto's default, `:raise`)
  raises when an editor saves after removing a saved row; the check lists
  it too, and the site chooses the value.
  """
  use Brando.Doctor.Check
  use Gettext, backend: Brando.Gettext

  alias Brando.Blueprint
  alias Brando.Blueprint.Forms.Verifier
  alias Brando.Blueprint.Relations

  @impl true
  def id, do: "subform_controls"

  @impl true
  def label, do: dgettext("doctor", "Subform controls")

  @impl true
  def run(_context) do
    (Blueprint.list_blueprints() ++ Blueprint.brando_blueprints())
    |> Enum.uniq()
    |> then(&evaluate(missing_controls(&1), raising_removals(&1)))
  end

  @doc """
  `[{blueprint, relation, options}]`: each relation of `blueprints` whose
  many-subform lacks a control, with the options that add it.
  """
  @spec missing_controls([module()]) :: [{module(), atom(), [{atom(), atom()}]}]
  def missing_controls(blueprints) do
    for blueprint <- blueprints,
        inputs = Enum.flat_map(blueprint.__forms__(), &Verifier.form_inputs/1),
        {relation, missing, _subform} <- Verifier.missing_subform_controls(Relations.__relations__(blueprint), inputs) do
      {blueprint, relation.name, Verifier.subform_control_options(missing, relation.name)}
    end
  end

  @doc """
  `[{blueprint, relation}]`: each `has_many` of `blueprints` whose
  many-subform's removed rows raise on save, for want of an `on_replace:`.
  """
  @spec raising_removals([module()]) :: [{module(), atom()}]
  def raising_removals(blueprints) do
    for blueprint <- blueprints,
        inputs = Enum.flat_map(blueprint.__forms__(), &Verifier.form_inputs/1),
        relation <- Verifier.raising_removals(Relations.__relations__(blueprint), inputs) do
      {blueprint, relation.name}
    end
  end

  @doc "Turns `missing_controls/1` and `raising_removals/1` into a result."
  def evaluate(missing, raising \\ [])

  def evaluate([], []), do: ok(dgettext("doctor", "every subform can reorder and remove its rows"))

  def evaluate(missing, raising) do
    count = (Enum.map(missing, &Tuple.delete_at(&1, 2)) ++ raising) |> Enum.uniq() |> length()

    warning(
      dngettext(
        "doctor",
        "%{count} subform cannot reorder or remove its rows",
        "%{count} subforms cannot reorder or remove their rows",
        count
      ),
      fix:
        dgettext(
          "doctor",
          "editors get no drag handle or remove button for its rows, or saving after a removal raises. Add the options listed to the relation. mix brando.migrate55 adds sort_param and drop_param; on_replace is the site's choice, usually :delete"
        ),
      items:
        Enum.map(missing, fn {blueprint, name, options} ->
          "#{inspect(blueprint)}: relation #{inspect(name)}, #{Enum.map_join(options, ", ", fn {key, value} -> "#{key}: #{inspect(value)}" end)}"
        end) ++
          Enum.map(raising, fn {blueprint, name} ->
            "#{inspect(blueprint)}: relation #{inspect(name)}, on_replace: :delete"
          end)
    )
  end
end
