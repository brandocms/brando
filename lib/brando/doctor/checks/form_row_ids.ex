defmodule Brando.Doctor.Checks.FormRowIds do
  @moduledoc """
  Forms that don't open, as they draw the rows of an association whose schema
  has no `:id`. The rule is the one behind the error the Blueprint gives when it
  compiles, which is a warning, and isn't given when only the rows' schema has
  changed.
  """
  use Brando.Doctor.Check
  use Gettext, backend: Brando.Gettext

  alias Brando.Blueprint
  alias Brando.Blueprint.Forms.Verifier

  @impl true
  def id, do: "form_row_ids"

  @impl true
  def label, do: dgettext("doctor", "Rows without an id in forms")

  @impl true
  def run(_context) do
    (Blueprint.list_blueprints() ++ Blueprint.brando_blueprints())
    |> Enum.uniq()
    |> without_id()
    |> evaluate()
  end

  @doc "`[{blueprint, form, path, related}]`: each field of `blueprints`' forms that draws such rows."
  @spec without_id([module()]) :: [{module(), atom(), [atom()], module()}]
  def without_id(blueprints) do
    for blueprint <- blueprints,
        form <- blueprint.__forms__(),
        {path, related, _input} <- Verifier.rows_without_id(blueprint, Verifier.form_inputs(form)),
        do: {blueprint, form.name, path, related}
  end

  @doc "Turns `without_id/1` into a result."
  def evaluate([]), do: ok(dgettext("doctor", "every form can tell its rows apart"))

  def evaluate(found) do
    error(
      dngettext(
        "doctor",
        "%{count} form field draws rows without an id, so its form does not open",
        "%{count} form fields draw rows without an id, so their forms do not open",
        length(found)
      ),
      fix:
        dgettext(
          "doctor",
          "a form tells rows apart by their id. Give each table listed one: take primary_key false out of its Blueprint, and add the column in a migration, as the guide on migrating from 0.53 or 0.54 shows under Rows without an id"
        ),
      items:
        Enum.map(found, fn {blueprint, form, path, related} ->
          "#{inspect(blueprint)}: form #{inspect(form)}, #{Enum.join(path, ".")}, rows of #{inspect(related)}"
        end)
    )
  end
end
