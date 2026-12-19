defmodule Brando.JSONLD.Schema.Architect do
  @moduledoc """
  Architect schema (subtype of ProfessionalService)
  """

  alias Brando.JSONLD.Schema.{IdentitySchema, OrganizationFields}

  @derive Jason.Encoder
  defstruct OrganizationFields.professional_service("Architect")

  def build(args), do: struct(__MODULE__, IdentitySchema.build_base(args))
end
