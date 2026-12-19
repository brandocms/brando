defmodule Brando.JSONLD.Schema.SportsOrganization do
  @moduledoc """
  SportsOrganization schema
  """

  alias Brando.JSONLD.Schema.{IdentitySchema, OrganizationFields}

  @derive Jason.Encoder
  defstruct OrganizationFields.employer("SportsOrganization", [:sport])

  def build(args), do: struct(__MODULE__, IdentitySchema.build_base(args))
end
