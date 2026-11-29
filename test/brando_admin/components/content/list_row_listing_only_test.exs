# A schema routed only as a listing, with no form: the router has no update
# route for it, so `__admin_route__(:update, [id])` raises.
defmodule BrandoAdmin.Components.Content.ListRowListingOnlyTest.Shop.Placement do
  @moduledoc false
  use Brando.Blueprint,
    application: "ListingOnly",
    domain: "Shop",
    schema: "Placement",
    singular: "placement",
    plural: "placements",
    gettext_module: Brando.Gettext

  attributes do
    attribute :title, :string
  end
end

defmodule BrandoAdmin.Components.Content.ListRowListingOnlyTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]

  alias __MODULE__.Shop.Placement
  alias Brando.Blueprint.Listings.Components.Core
  alias Brando.Pages.Page
  alias BrandoAdmin.Components.Content.List.Row

  setup_all do
    refute Brando.Blueprint.admin_editor?(Placement)
    assert_raise UndefinedFunctionError, fn -> Placement.__admin_route__(:update, [1]) end
    :ok
  end

  test "update_link shows a listing-only entry's title without a link" do
    html =
      rendered_to_string(
        Core.update_link(%{
          entry: %Placement{id: 1, title: "Window"},
          columns: 6,
          class: nil,
          offset: nil,
          skip_style: false,
          before: [],
          outside: [],
          inner_block: [%{__slot__: :inner_block, inner_block: fn _, _ -> "Window" end}],
          __changed__: nil
        })
      )

    assert html =~ "Window"
    refute html =~ "<a"
    refute html =~ "entry-opening"
  end

  test "update_link links an entry whose schema has an editor" do
    html =
      rendered_to_string(
        Core.update_link(%{
          entry: %Page{id: 1},
          columns: 6,
          class: nil,
          offset: nil,
          skip_style: false,
          before: [],
          outside: [],
          inner_block: [%{__slot__: :inner_block, inner_block: fn _, _ -> "Home" end}],
          __changed__: nil
        })
      )

    assert html =~ ~s(href="#{Page.__admin_route__(:update, [1])}")
  end

  test "a listing-only row's language versions show without links" do
    versions = [
      %{entry_id: 1, language: "en", role: :source},
      %{entry_id: 2, language: "no", role: :target, synchronized: true, pending: false}
    ]

    html =
      rendered_to_string(
        Row.translation_status(%{
          entry: %{id: 1, translation_status: versions},
          schema: Placement,
          editor?: false,
          __changed__: nil
        })
      )

    assert html =~ "listing-translation-language"
    refute html =~ "<a"
  end

  test "a listing-only row's menu has no Edit" do
    menu = fn editor? ->
      rendered_to_string(
        Row.entry_menu(%{
          schema: Page,
          content_language: "en",
          entry: %Page{id: 1, language: :en},
          editor?: editor?,
          listing: %{name: :default, default_actions: true, actions: []},
          current_user: nil,
          __changed__: nil
        })
      )
    end

    assert menu.(true) =~ "action_default_edit_entry_1"
    refute menu.(false) =~ "action_default_edit_entry_1"
  end

  test "a listing-only row's alternates show without a way to open them" do
    alternates = fn schema, editor? ->
      rendered_to_string(
        Row.alternates(%{
          entry: %{id: 1, alternate_entries: [struct(schema, id: 2, title: "Aisle", slug: "aisle")]},
          target: nil,
          schema: schema,
          editor?: editor?,
          __changed__: nil
        })
      )
    end

    assert alternates.(Page, true) =~ "update_entry"
    refute alternates.(Brando.SEOListingOnlyTest.Placement, false) =~ "update_entry"
    refute alternates.(Brando.SEOListingOnlyTest.Placement, false) =~ "selectable"
  end

  test "opening a listing-only alternate does nothing" do
    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, entry: %Placement{id: 1}}}

    assert {:noreply, ^socket} = Row.handle_event("update_entry", %{"entry_id" => "1", "parent_id" => "1"}, socket)
  end
end
