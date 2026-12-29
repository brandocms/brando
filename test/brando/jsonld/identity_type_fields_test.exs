defmodule Brando.JSONLD.Schema.IdentityTypeFieldsTest do
  @moduledoc """
  Two gaps, found while a ProfessionalService site was reporting a missing
  priceRange in Google's Rich Results Test.

  ProfessionalService and Architect sit under LocalBusiness, so Google grades
  them against the local-business rich result — but they were built as if they
  were plain Organizations, and `struct/2` would have dropped the fields anyway
  since the structs had no matching keys.

  areaServed and knowsAbout are plain Organization properties. Wiring them only
  into the LocalBusiness subtypes pushed sites towards a Place-flavoured type
  to reach fields they were entitled to as an Organization.
  """
  use ExUnit.Case, async: true

  alias Brando.JSONLD.Schema
  alias Brando.Sites

  @local_business [
    {"professional_service", Schema.ProfessionalService},
    {"architect", Schema.Architect}
  ]

  @organization [
    {"organization", Schema.Organization},
    {"corporation", Schema.Corporation}
  ]

  # ImageObject.build/1 walks unloaded assocs otherwise.
  defp seo, do: %Sites.SEO{fallback_meta_image: nil}

  defp identity(type, config \\ []) do
    %Sites.Identity{
      type: type,
      name: "Bielke&Yang",
      logo: nil,
      type_config: struct(Sites.Identity.TypeConfig, config)
    }
  end

  for {type, mod} <- @local_business do
    test "#{type} has somewhere to put the LocalBusiness fields" do
      keys = Map.keys(unquote(mod).__struct__())

      for field <- [:priceRange, :geo, :openingHoursSpecification] do
        assert field in keys, "#{unquote(inspect(mod))} is missing #{field}"
      end
    end

    test "#{type} carries priceRange and geo through to the built node" do
      config = [
        price_range: "$$$",
        geo_latitude: Decimal.new("59.9226"),
        geo_longitude: Decimal.new("10.7589")
      ]

      built = unquote(mod).build({identity(unquote(type), config), seo()})

      assert built.priceRange == "$$$"

      assert %{"@graph" => [%{"geo" => geo}]} = [built] |> Brando.JSONLD.to_graph_json() |> Jason.decode!()
      assert geo == %{"@type" => "GeoCoordinates", "latitude" => 59.9226, "longitude" => 10.7589}
    end

    test "#{type} publishes the days with hours, and none without" do
      hours = %{
        "monday" => %{"opens" => "10:00", "closes" => "16:00", "closed" => "false"},
        "tuesday" => %{"opens" => "10:00", "closed" => "false"},
        "sunday" => %{"opens" => "10:00", "closes" => "16:00", "closed" => "true"}
      }

      built = unquote(mod).build({identity(unquote(type), opening_hours_specification: hours), seo()})
      assert [%{dayOfWeek: "Monday", opens: "10:00", closes: "16:00"}] = built.openingHoursSpecification

      hours = Map.delete(hours, "monday")
      built = unquote(mod).build({identity(unquote(type), opening_hours_specification: hours), seo()})
      assert built.openingHoursSpecification == nil
    end

    test "#{type} omits the LocalBusiness fields when unconfigured" do
      built = unquote(mod).build({identity(unquote(type)), seo()})

      assert built.priceRange == nil
      assert built.geo == nil
      refute Brando.JSONLD.to_graph_json([built]) =~ "priceRange"
    end
  end

  for {type, mod} <- @organization do
    test "#{type} stays out of LocalBusiness territory" do
      keys = Map.keys(unquote(mod).__struct__())

      for field <- [:priceRange, :geo, :openingHoursSpecification] do
        refute field in keys, "#{unquote(inspect(mod))} should not carry #{field}"
      end
    end
  end

  @all_types [
    {"organization", Schema.Organization},
    {"corporation", Schema.Corporation},
    {"professional_service", Schema.ProfessionalService},
    {"local_business", Schema.LocalBusiness},
    {"restaurant", Schema.Restaurant},
    {"educational_organization", Schema.EducationalOrganization},
    {"government_organization", Schema.GovernmentOrganization},
    {"ngo", Schema.NGO},
    {"medical_organization", Schema.MedicalOrganization},
    {"sports_organization", Schema.SportsOrganization},
    {"art_gallery", Schema.ArtGallery},
    {"architect", Schema.Architect},
    {"employment_agency", Schema.EmploymentAgency}
  ]

  test "a comma-separated string from before the list change still renders as a list" do
    built =
      Schema.Organization.build({identity("organization", knows_about: "Merkevarebygging, identitetsdesign"), seo()})

    assert built.knowsAbout == ["Merkevarebygging", "identitetsdesign"]
  end

  test "an empty list is omitted rather than encoded as []" do
    built = Schema.Organization.build({identity("organization", area_served: []), seo()})
    assert built.areaServed == nil
    refute Brando.JSONLD.to_graph_json([built]) =~ "areaServed"
  end

  for {type, mod} <- @all_types do
    # struct/2 silently drops any key the schema doesn't declare.
    test "#{type} declares every field the identity builder supplies" do
      fields = Schema.IdentitySchema.build_base({identity(unquote(type)), seo()})
      assert Map.keys(fields) -- Map.keys(unquote(mod).__struct__()) == []
    end

    test "#{type} carries every Organization property" do
      config = [
        legal_name: "Bielke & Yang AS",
        vat_id: "NO123456789MVA",
        area_served: ["Norway", "Worldwide"],
        knows_about: ["Merkevarebygging", "identitetsdesign"]
      ]

      built = unquote(mod).build({identity(unquote(type), config), seo()})

      for {field, expected} <- [
            legalName: "Bielke & Yang AS",
            vatID: "NO123456789MVA",
            areaServed: ["Norway", "Worldwide"],
            knowsAbout: ["Merkevarebygging", "identitetsdesign"]
          ] do
        assert Map.fetch!(built, field) == expected,
               "#{unquote(inspect(mod))} dropped #{field}"
      end
    end

    test "#{type} omits them when unconfigured" do
      built = unquote(mod).build({identity(unquote(type)), seo()})
      json = Brando.JSONLD.to_graph_json([built])

      for field <- ~w(legalName vatID areaServed knowsAbout) do
        refute json =~ field
      end
    end
  end

  describe "person" do
    test "is a Person with what they do, and none of the Organization properties" do
      config = [
        job_title: "Artist",
        occupation: "Visual artist",
        additional_type: "https://www.wikidata.org/wiki/Q3391743",
        knows_about: ["Photography"],
        legal_name: "Ignored AS",
        vat_id: "123"
      ]

      built = Schema.IdentityPerson.build({identity("person", config), seo()})
      json = built |> Jason.encode!() |> Jason.decode!()

      assert json["@type"] == "Person"
      assert json["jobTitle"] == "Artist"
      assert json["hasOccupation"] == %{"@type" => "Occupation", "name" => "Visual artist"}
      assert json["additionalType"] == "https://www.wikidata.org/wiki/Q3391743"
      assert json["knowsAbout"] == ["Photography"]
      refute Map.has_key?(json, "legalName")
      refute Map.has_key?(json, "vatID")
      refute Map.has_key?(json, "logo")
    end

    test "leaves out an empty occupation and type" do
      built = Schema.IdentityPerson.build({identity("person", job_title: "Artist"), seo()})

      assert built.hasOccupation == nil
      assert built.additionalType == nil
    end
  end
end
