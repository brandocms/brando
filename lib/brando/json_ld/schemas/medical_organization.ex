defmodule Brando.JSONLD.Schema.MedicalOrganization do
  @moduledoc """
  MedicalOrganization schema
  """

  alias Brando.JSONLD.Schema.{IdentitySchema, OrganizationFields}

  @derive Jason.Encoder
  defstruct OrganizationFields.employer("MedicalOrganization", [:medicalSpecialty])

  def build(args), do: struct(__MODULE__, IdentitySchema.build_base(args))
end
