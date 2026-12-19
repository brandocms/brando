defmodule Brando.JSONLD.Schema.EmploymentAgency do
  @moduledoc """
  EmploymentAgency schema (subtype of LocalBusiness)
  """

  alias Brando.JSONLD.Schema.{IdentitySchema, OrganizationFields}

  @derive Jason.Encoder
  defstruct OrganizationFields.storefront("EmploymentAgency")

  def build(args), do: struct(__MODULE__, IdentitySchema.build_base(args))
end
