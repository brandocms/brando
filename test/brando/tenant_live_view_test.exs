defmodule Brando.TenantLiveViewTest do
  # Not async: sets :site_key for the node; writes the shared and tenant caches
  use ExUnit.Case, async: false
  use Brando.ConnCase

  alias Brando.Tenant
  alias Brando.Tenant.Access
  alias Brando.Tenant.Cache
  alias Brando.Tenant.LiveView
  alias Brando.Tenant.Registry

  setup do
    put_test_env(:tenancy_mode, :multi)
    Cache.clear()

    on_exit(fn ->
      Tenant.put_prefix(nil)
      Cache.clear()
    end)

    {:ok, site} =
      Registry.create_site(%{
        name: "Acme",
        key: "acme",
        languages: ["en"],
        default_language: "en",
        status: :active,
        delivery_mode: :dynamic
      })

    {:ok, production} =
      Registry.create_environment(site, %{
        name: "Production",
        key: "production",
        live: true
      })

    {:ok, preview} =
      Registry.create_environment(site, %{
        name: "Preview",
        key: "preview",
        live: false
      })

    superuser = Brando.Factory.insert(:random_user, role: :superuser)
    editor = Brando.Factory.insert(:random_user, role: :editor)
    {:ok, _assignment} = Access.grant(editor, site, :editor)

    %{editor: editor, site: site, production: production, preview: preview, superuser: superuser}
  end

  test "resolves the selected site and environment from signed session", context do
    assert {site, environment} =
             LiveView.resolve_context(
               %{},
               %{
                 "brando_site_key" => "acme",
                 "brando_environment_key" => "preview"
               },
               context.superuser
             )

    assert site.id == context.site.id
    assert environment.id == context.preview.id
  end

  test "falls back to the live environment when the selection is missing", context do
    assert {_site, environment} = LiveView.resolve_context(%{}, %{}, context.editor)

    assert environment.id == context.production.id
  end

  defp pinned(context) do
    %{
      "brando_site_key" => context.site.key,
      "brando_site_id" => to_string(context.site.id),
      "brando_environment_key" => context.preview.key,
      "brando_environment_id" => to_string(context.preview.id)
    }
  end

  test "a pinned editor cannot fall back to production or a replacement with the same key", c do
    params = pinned(c)
    assert {_, preview} = LiveView.resolve_context(params, %{}, c.editor)
    assert preview.id == c.preview.id
    {:ok, _} = Registry.delete_environment(c.preview)
    assert is_nil(LiveView.resolve_context(params, %{}, c.editor))
    assert {_, %{live: true}} = LiveView.resolve_context(Map.take(params, ["brando_environment_key"]), %{}, c.editor)
    {:ok, _} = Registry.create_environment(c.site, %{name: "Replacement", key: c.preview.key, live: false})
    assert is_nil(LiveView.resolve_context(params, %{}, c.editor))
  end

  test "a pinned editor requires both site and environment, even with access to another site", c do
    params = pinned(c)

    {:ok, other} =
      Registry.create_site(%{name: "Other", key: "other", languages: ["en"], default_language: "en", status: :active})

    {:ok, _} = Registry.create_environment(other, %{name: "Production", key: "production", live: true})
    {:ok, _} = Access.grant(c.editor, other, :editor)
    assert is_nil(LiveView.resolve_context(%{params | "brando_site_id" => to_string(other.id)}, %{}, c.editor))
    assert is_nil(LiveView.resolve_context(Map.delete(params, "brando_environment_id"), %{}, c.editor))
    Access.revoke(c.editor, c.site)
    assert is_nil(LiveView.resolve_context(params, %{}, c.editor))
    assert {%{key: "other"}, _} = LiveView.resolve_context(%{}, %{}, c.editor)
  end

  test "an invalid pin stops the editor mount in single-site mode", c do
    put_test_env(:tenancy_mode, :single)
    put_test_env(:site_key, c.site.key)

    socket =
      Phoenix.Component.assign(
        %Phoenix.LiveView.Socket{private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}}},
        :current_user,
        c.editor
      )

    params = %{pinned(c) | "brando_environment_id" => to_string(c.production.id)}

    assert {:halt, %{redirected: {:redirect, %{to: "/admin/access-denied"}}}} =
             LiveView.on_mount(:default, params, %{}, socket)
  end

  test "resolves child LiveViews that are not mounted at the router", context do
    assert {site, environment} =
             LiveView.resolve_context(
               :not_mounted_at_router,
               %{
                 "brando_site_key" => "acme",
                 "brando_environment_key" => "preview"
               },
               context.superuser
             )

    assert site.id == context.site.id
    assert environment.id == context.preview.id
  end

  test "single mode derives its configured site without a session site key", context do
    put_test_env(:tenancy_mode, :single)
    put_test_env(:site_key, "acme")

    assert {site, environment} = LiveView.resolve_context(%{}, %{})
    assert site.id == context.site.id
    assert environment.id == context.production.id
  end

  test "multi mode does not resolve a site without an authorized user" do
    assert LiveView.resolve_context(%{}, %{}) == nil
  end

  test "multi mode does not resolve a site for an unassigned user" do
    unassigned = Brando.Factory.insert(:random_user, role: :admin)
    assert LiveView.resolve_context(%{}, %{}, unassigned) == nil
  end

  test "none mode has no LiveView tenant context" do
    put_test_env(:tenancy_mode, :none)
    assert LiveView.resolve_context(%{}, %{}) == nil
  end
end
