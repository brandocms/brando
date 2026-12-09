defmodule BrandoAdmin.IdentityLiveTest do
  # Configuration → Identity: its fields and the links subform, which adds
  # and drops rows with plain server events. How the identity's title prefix
  # and links render in a page's head: utils_test.exs ("render_title") and
  # meta/render_test.exs.
  # Not async: it updates the seeded identity or SEO rows, which every test's
  # sandbox shares: two tests that update one at once wait on its lock, or deadlock
  use Brando.LiveCase, async: false

  alias Brando.Sites.Identity

  @form "#identity_form_form"
  @links "#identity_links-field-base"

  # Saving refreshes the identity cache, which outlives the sandbox.
  setup do
    cached = Brando.Cache.get(:identity)
    on_exit(fn -> Brando.Cache.put(:identity, cached, :infinite) end)
    :ok
  end

  defp identity, do: Repo.get_by!(Identity, language: "en")

  test "the identity's fields and links are saved, without a link dropped before the save", %{conn: conn} do
    kept = Enum.map(identity().links, &{&1.name, &1.url})
    # Pages render their head from the cache: fill it, so the save must refresh it
    refute Brando.Cache.Identity.get("en").title_prefix == "Acme // "
    {view, _html} = live_form(conn, "/admin/config/identity", "identity_form")

    fields = %{
      "name" => "Acme Organization",
      "alternate_name" => "Acme Org",
      "email" => "info@acme.com",
      "phone" => "+47 987 65 432",
      "address" => "Acme Street 1",
      "address2" => "Walkup 1",
      "city" => "Oslo",
      "zipcode" => "0101",
      "title_prefix" => "Acme // ",
      "title" => "Hello!"
    }

    view |> form(@form, %{"identity" => fields}) |> render_change()

    links = [
      {"Instagram", "https://instagram.com/acme"},
      {"Facebook", "https://facebook.com/acme"},
      {"Twitter", "https://twitter.com/acme"}
    ]

    for {{name, url}, index} <- Enum.with_index(links, length(kept)) do
      view |> element("#{@links} button", "Add entry") |> render_click()
      link = %{"#{index}" => %{"name" => name, "url" => url}}
      view |> form(@form, %{"identity" => %{"links" => link}}) |> render_change()
    end

    facebook = to_string(length(kept) + 1)
    assert has_element?(view, "#{@links} button[name='identity[drop_links_ids][]'][value='#{facebook}']")
    view |> element(@form) |> render_change(%{"identity" => %{"drop_links_ids" => [facebook]}})
    view |> form(@form) |> render_submit()
    settle(view)

    saved = identity()
    assert Map.new(fields, fn {key, _} -> {key, Map.fetch!(saved, String.to_existing_atom(key))} end) == fields
    added = [{"Instagram", "https://instagram.com/acme"}, {"Twitter", "https://twitter.com/acme"}]
    assert Enum.map(saved.links, &{&1.name, &1.url}) == kept ++ added

    cached = Brando.Cache.Identity.get("en")
    assert cached.title_prefix == "Acme // "
    assert Enum.map(cached.links, &{&1.name, &1.url}) == kept ++ added
  end
end
