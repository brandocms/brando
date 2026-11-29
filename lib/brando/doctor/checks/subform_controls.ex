defmodule Brando.Doctor.Checks.SubformControls do
  @moduledoc """
  Many-subforms whose editors cannot reorder or remove rows: an `inputs_for`
  over a `has_many, cast: true` or `embeds_many` relation without
  `sort_param` or `drop_param` leaves out the drag handle or the remove
  button (`Brando.Blueprint.Forms.Verifier.missing_subform_controls/2`, the
  rule the form's compile warning reads). `mix brando.migrate55` adds the
  options.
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
    |> missing_controls()
    |> evaluate()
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

  @doc "Turns `missing_controls/1` into a result."
  def evaluate([]), do: ok(dgettext("doctor", "every subform can reorder and remove its rows"))

  def evaluate(relations) do
    warning(
      dngettext(
        "doctor",
        "%{count} subform cannot reorder or remove its rows",
        "%{count} subforms cannot reorder or remove their rows",
        length(relations)
      ),
      fix:
        dgettext(
          "doctor",
          "editors get no drag handle or remove button for its rows. Add the options listed to the relation, or run mix brando.migrate55, which adds them"
        ),
      items:
        Enum.map(relations, fn {blueprint, name, options} ->
          "#{inspect(blueprint)}: relation #{inspect(name)}, #{Enum.map_join(options, ", ", fn {key, value} -> "#{key}: #{inspect(value)}" end)}"
        end)
    )
  end
end
