defmodule Brando.JSONLD.Schema.EducationalOrganization do
  @moduledoc """
  EducationalOrganization schema
  """

  alias Brando.JSONLD.Schema.{IdentitySchema, OrganizationFields}

  @derive Jason.Encoder
  defstruct OrganizationFields.employer("EducationalOrganization")

  def build(args), do: struct(__MODULE__, IdentitySchema.build_base(args))
end
