defmodule Brando.SEOListingOnlyTest do
  @moduledoc false
  # Stands in for the context of a schema with a page of its own and no
  # admin form: lists the placements a test puts in the app env
  # (`put_test_env(Brando.SEOListingOnlyTest, placements: [...])`).
  def list_placements(_args),
    do: {:ok, Keyword.get(Application.get_env(:brando, __MODULE__, []), :placements, [])}
end

defmodule Brando.SEOListingOnlyTest.Placement do
  @moduledoc false
  # Audited for SEO (the meta trait and an absolute URL), and never edited in
  # a Blueprint form: no update route, so `__admin_route__(:update, …)` raises.
  use Brando.Blueprint,
    application: "Brando",
    domain: "SEOListingOnlyTest",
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
