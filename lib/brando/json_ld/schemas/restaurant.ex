defmodule Brando.JSONLD.Schema.Restaurant do
  @moduledoc """
  Restaurant schema
  """

  alias Brando.JSONLD.Schema.{IdentitySchema, OrganizationFields}

  @derive Jason.Encoder
  defstruct OrganizationFields.fields(
              "Restaurant",
              ~w(knowsAbout areaServed openingHoursSpecification priceRange servesCuisine hasMenu geo)a
            )

  def build(args), do: struct(__MODULE__, IdentitySchema.build_base(args))
end
