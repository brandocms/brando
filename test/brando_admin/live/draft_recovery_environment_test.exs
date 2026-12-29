defmodule BrandoAdmin.DraftRecoveryEnvironmentTest do
  # Not async: registers a site and an environment, and clears the tenant cache, which is the node's
  use Brando.LiveCase, async: false

  import Brando.Test.EditSessionFlushes, only: [drafts: 1, edits: 1]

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

  test "a page left open stores nothing in an environment made again with the same keys", c do
    {view, _html} = live_form(c.conn, "/admin/pages/create")
    type(view, "Typed before")
    assert [%{id: id}] = drafts(c.current_user)
    settle(view)
    assert render(view) =~ "Recovery copy saved at"

    {:ok, _} = Registry.delete_environment(c.environment)
    {:ok, _} = Registry.create_environment(c.site, %{name: "production", key: "production", live: true})

    type(view, "Typed after")
    assert [%{id: ^id} = draft] = drafts(c.current_user)
    assert edits(draft) == %{["title"] => %{"title" => "Typed before"}}
    settle(view)
    assert view |> element("[data-testid=draft-status]") |> render() =~ "copy them before you leave"
    kill_live(view)

    # What was typed is there to read, and no more
    {view, _html} = live_form(c.conn, "/admin/pages/create")
    view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
    assert view |> element("[data-testid=draft-panel]") |> render() =~ "Typed before"
    assert has_element?(view, "[data-testid=draft-review-only]")
    refute has_element?(view, "[data-testid=draft-panel] button[phx-click=draft_restore]")
    view |> with_target(cid_of(view, "#page_form-el")) |> render_hook("draft_restore", %{"id" => id})
    assert [%{id: ^id}] = drafts(c.current_user)
    assert form_params(render(view), "#page_form_form")["page"]["title"] in [nil, ""]
  end

  defp type(view, title) do
    params = %{"page" => %{"title" => title}, "_target" => ["page", "title"]}
    view |> element("#page_form_form") |> render_change(params)
  end
end
