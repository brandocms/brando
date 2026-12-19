defmodule Brando.JSONLD.Schema.LocalBusiness do
  @moduledoc """
  LocalBusiness schema
  """

  alias Brando.JSONLD.Schema.{IdentitySchema, OrganizationFields}

  @derive Jason.Encoder
  defstruct OrganizationFields.storefront("LocalBusiness")

  def build(args), do: struct(__MODULE__, IdentitySchema.build_base(args))
end
