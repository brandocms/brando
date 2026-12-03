defmodule Brando.Doctor.Checks.LockedEmbedInputs do
  @moduledoc """
  Locked inputs a save cannot keep: an input declared `readonly:` or
  `disabled:` in the rows of an `inputs_for` over an `embeds_many` whose
  embedded schema has no primary key. A save keeps a locked input in a row
  by matching the row to its stored one by id, so in these rows the lock
  is display only. The rule is the one behind the form's compile warning,
  which only sees an embedded schema compiled before the Blueprint.
  """
  use Brando.Doctor.Check
  use Gettext, backend: Brando.Gettext

  alias Brando.Blueprint
  alias Brando.Blueprint.Forms.Verifier
  alias Brando.Blueprint.Relations

  @impl true
  def id, do: "locked_embed_inputs"

  @impl true
  def label, do: dgettext("doctor", "Locked inputs in embedded rows")

  @impl true
  def run(_context) do
    (Blueprint.list_blueprints() ++ Blueprint.brando_blueprints())
    |> Enum.uniq()
    |> unmatched()
    |> evaluate()
  end

  @doc """
  `[{blueprint, relation, inputs}]`: each `embeds_many` of `blueprints`
  whose rows have no id, with the inputs its subforms lock.
  """
  @spec unmatched([module()]) :: [{module(), atom(), [atom()]}]
  def unmatched(blueprints) do
    for blueprint <- blueprints,
        inputs = Enum.flat_map(blueprint.__forms__(), &Verifier.form_inputs/1),
        {relation, names, _subform} <- Verifier.unmatched_locked_embeds(Relations.__relations__(blueprint), inputs) do
      {blueprint, relation.name, names}
    end
  end

  @doc "Turns `unmatched/1` into a result."
  def evaluate([]), do: ok(dgettext("doctor", "every locked input in a subform's rows is kept at save"))

  def evaluate(unmatched) do
    warning(
      dngettext(
        "doctor",
        "%{count} embedded subform has locked inputs a save cannot keep",
        "%{count} embedded subforms have locked inputs a save cannot keep",
        length(unmatched)
      ),
      fix:
        dgettext(
          "doctor",
          "their rows have no id, so a save cannot match a row to its stored one, and an editor can change a locked value by sending it. Give the embedded schema an id, or leave the inputs unlocked"
        ),
      items:
        Enum.map(unmatched, fn {blueprint, name, inputs} ->
          "#{inspect(blueprint)}: relation #{inspect(name)}, #{Enum.map_join(inputs, ", ", &inspect/1)}"
        end)
    )
  end
end
