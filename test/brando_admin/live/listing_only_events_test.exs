defmodule BrandoAdmin.ListingOnlyEventsTest do
  # A schema with a listing and no form: the row menu sends none of the
  # events that open an entry or a new language version in its form. One sent
  # anyway is dropped, rather than raising in `__admin_route__(:update, …)`
  # and taking the editor's listing down.
  use Brando.LiveCase, async: true

  alias Brando.ListingOnlyTest.Placement

  setup_all do
    refute Brando.Blueprint.admin_editor?(Placement)
    :ok
  end

  for {event, params} <- [
        {"edit_entry", %{"id" => "1"}},
        {"duplicate_entry_to_language", %{"id" => "1", "language" => "no"}},
        {"translate_entry_to_language", %{"id" => "1", "language" => "no"}},
        {"create_entry_translation", %{"id" => "1", "language" => "no"}},
        {"create_entry_translation_with_ai", %{"id" => "1", "language" => "no"}}
      ] do
    test "#{event} does nothing for a schema with no editor", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/admin/listing-only/placements")

      assert render_click(view, unquote(event), unquote(Macro.escape(params))) =~ ~s(id="placements")
      refute_received {:set_content_language_and_navigate, _, _}
    end
  end
end
