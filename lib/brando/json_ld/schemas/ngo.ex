defmodule Brando.JSONLD.Schema.NGO do
  @moduledoc """
  NGO (Non-Governmental Organization) schema
  """

  alias Brando.JSONLD.Schema.{IdentitySchema, OrganizationFields}

  @derive Jason.Encoder
  defstruct OrganizationFields.employer("NGO")

  def build(args), do: struct(__MODULE__, IdentitySchema.build_base(args))
end
