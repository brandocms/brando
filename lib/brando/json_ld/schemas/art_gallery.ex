defmodule Brando.JSONLD.Schema.ArtGallery do
  @moduledoc """
  ArtGallery schema (subtype of LocalBusiness)
  """

  alias Brando.JSONLD.Schema.{IdentitySchema, OrganizationFields}

  @derive Jason.Encoder
  defstruct OrganizationFields.storefront("ArtGallery")

  def build(args), do: struct(__MODULE__, IdentitySchema.build_base(args))
end
