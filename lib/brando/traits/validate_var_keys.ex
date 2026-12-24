defmodule Brando.Trait.ValidateVarKeys do
  @moduledoc """
  Validates that module var keys do not collide with reserved HEEx assigns or a Liquid translation dictionary.
  """
  use Brando.Trait

  def changeset_mutator(_, _, changeset, _, _) do
    Brando.Content.Module.validate_var_keys(changeset)
  end
end
