defmodule Brando.JSONLD.Schema.ProfessionalService do
  @moduledoc """
  ProfessionalService schema
  """

  alias Brando.JSONLD.Schema.{IdentitySchema, OrganizationFields}

  @derive Jason.Encoder
  defstruct OrganizationFields.professional_service("ProfessionalService")

  def build(args), do: struct(__MODULE__, IdentitySchema.build_base(args))
end
