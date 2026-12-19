defmodule Brando.JSONLD.Schema.OrganizationFields do
  @moduledoc false

  @common ~w(address alternateName description email telephone image logo name vatID legalName sameAs url)a

  # Preserve __info__(:struct) order. Organization and Corporation list foundingDate first,
  # so they supply their own field order instead of using @employer.
  @employer ~w(knowsAbout areaServed foundingDate numberOfEmployees)a
  @storefront ~w(knowsAbout openingHoursSpecification priceRange areaServed geo)a
  # ProfessionalService and its subtypes also carry the LocalBusiness fields for Google's local pack.
  @professional_service ~w(foundingDate areaServed knowsAbout openingHoursSpecification priceRange geo)a

  def employer(type, extra \\ []), do: fields(type, @employer ++ extra)
  def storefront(type), do: fields(type, @storefront)
  def professional_service(type), do: fields(type, @professional_service)

  def fields(type, extra) do
    ["@context": "https://schema.org", "@id": "https://default/#identity", "@type": type] ++ @common ++ extra
  end
end
