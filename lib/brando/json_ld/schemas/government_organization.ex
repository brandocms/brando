defmodule Brando.JSONLD.Schema.GovernmentOrganization do
  @moduledoc """
  GovernmentOrganization schema
  """

  alias Brando.JSONLD.Schema.{IdentitySchema, OrganizationFields}

  @derive Jason.Encoder
  defstruct OrganizationFields.employer("GovernmentOrganization")

  def build(args), do: struct(__MODULE__, IdentitySchema.build_base(args))
end
