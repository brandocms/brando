defmodule Brando.ListingOnlyTest do
  @moduledoc false
  # Stands in for the context of a schema with a page of its own and no
  # admin form: lists the placements a test puts in the app env
  # (`put_test_env(Brando.ListingOnlyTest, placements: [...])`).
  def list_placements(_args), do: {:ok, Keyword.get(Application.get_env(:brando, __MODULE__, []), :placements, [])}
end

defmodule Brando.ListingOnlyTest.Placement do
  @moduledoc false
  # A schema with a listing and no form (`Brando.Blueprint.admin_editor?/1` is
  # false): the router routes only its listing, so `__admin_route__(:update,
  # …)` raises. Audited for SEO: it has the meta trait and an absolute URL.
  use Brando.Blueprint,
    application: "Brando",
    domain: "ListingOnlyTest",
    schema: "Placement",
    singular: "placement",
    plural: "placements",
    gettext_module: Brando.Gettext

  identifier ~H"{@entry.title}"
  absolute_url ~H"/placements/{@entry.slug}"

  trait Brando.Trait.Meta

  attributes do
    attribute :title, :string, required: true
    attribute :slug, :slug, required: true
  end
end

defmodule BrandoAdmin.ListingOnlyTest.PlacementListLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Listing, schema: Brando.ListingOnlyTest.Placement

  def render(assigns), do: ~H|<div id="placements"></div>|
end
