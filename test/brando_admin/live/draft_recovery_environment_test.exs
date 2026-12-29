defmodule BrandoAdmin.DraftRecoveryEnvironmentTest do
  # Not async: registers a site and an environment, and clears the tenant cache, which is the node's
  use Brando.LiveCase, async: false

  alias Brando.Drafts
  alias Brando.Pages.Page
  alias Brando.Tenant
  alias Brando.Tenant.Registry

  setup do
    put_test_env(:tenancy_mode, :single)
    put_test_env(:site_key, "recovered")
    Tenant.Cache.clear()
    on_exit(fn -> Tenant.Cache.clear() end)

    {:ok, site} =
      Registry.create_site(%{
        name: "Recovered",
        key: "recovered",
        languages: ["en"],
        default_language: "en",
        status: :active
      })

    {:ok, site: site, environment: tenant_environment!(site, "production", rows: false)}
  end

  test "a page left open keeps no copy in an environment made again with the same keys", c do
    {view, _html} = live_form(c.conn, "/admin/pages/create")
    capture(view, "Typed before")
    assert render(view) =~ "Recovery copy saved at"

    {:ok, _} = Registry.delete_environment(c.environment)
    {:ok, _} = Registry.create_environment(c.site, %{name: "production", key: "production", live: true})

    capture(view, "Typed after")
    prefix = Tenant.prefix(c.site, c.environment)
    copies = Tenant.with_prefix(prefix, fn -> Drafts.list(Drafts.identity(Page, nil, c.current_user.id)) end)
    assert [%{payload: %{"main" => %{"title" => "Typed before"}}}] = copies
  end

  defp capture(view, title) do
    main = Plug.Conn.Query.encode(%{"page" => %{"title" => title, "uri" => "typed"}})

    view
    |> with_target(cid_of(view, "#page_form-el"))
    |> render_hook("draft_capture", %{"main" => main, "blocks" => %{}, "generation" => 1, "request_id" => 1})
  end
end
