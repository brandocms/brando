defmodule Brando.Trait.ValidateVarKeys do
  @moduledoc """
  Validates that the var keys of a module or a table template do not collide with each other, and a
  module's not with reserved HEEx assigns or a Liquid translation dictionary.
  """
  use Brando.Trait

  def changeset_mutator(_, _, changeset, _, _) do
    Brando.Content.Module.validate_var_keys(changeset)
  end
end
