defmodule Brando.JSONLD.Schema.Organization do
  @moduledoc """
  Organization schema
  """

  alias Brando.JSONLD.Schema.{IdentitySchema, OrganizationFields}

  @derive Jason.Encoder
  defstruct OrganizationFields.fields("Organization", ~w(foundingDate areaServed knowsAbout numberOfEmployees)a)

  def build(args), do: struct(__MODULE__, IdentitySchema.build_base(args))
end
