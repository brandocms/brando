defmodule BrandoAdmin.Content.SharedLibraryLiveTest do
  # Not async: it registers sites in the tenant cache and clears
  # SharedLibrary.Cache, which are the node's
  use Brando.LiveCase, async: false

  alias Brando.Content.SharedLibrary
  alias Brando.Tenant.Access
  alias Brando.Tenant.Registry

  @prefix "tenant_shared-library-live_preview"

  setup %{current_user: current_user} do
    put_test_env(:tenancy_mode, :multi)
    Brando.Tenant.put_prefix(nil)
    SharedLibrary.Cache.clear()

    on_exit(fn ->
      Brando.Tenant.put_prefix(nil)
      SharedLibrary.Cache.clear()
    end)

    {:ok, site} =
      Registry.create_site(%{
        name: "Library Site",
        key: "shared-library-live",
        languages: ["en"],
        default_language: "en",
        status: :active,
        delivery_mode: :dynamic
      })

    {:ok, _environment} =
      Registry.create_environment(site, %{
        name: "Preview",
        key: "preview",
        live: true
      })

    Ecto.Adapters.SQL.query!(BrandoIntegration.Repo, ~s|CREATE SCHEMA "#{@prefix}"|)

    for table <- ~w(content_modules content_vars content_refs content_containers content_palettes content_blocks) do
      Ecto.Adapters.SQL.query!(
        BrandoIntegration.Repo,
        ~s|CREATE TABLE "#{@prefix}"."#{table}" (LIKE public."#{table}" INCLUDING ALL)|
      )
    end

    {:ok, shared_module} =
      SharedLibrary.create_shared(
        :module,
        %{
          name: %{"en" => "Shared hero"},
          namespace: %{"en" => "general"},
          help_text: %{"en" => "Help"},
          class: "hero",
          code: "<section>Hero</section>"
        },
        current_user
      )

    %{site: site, shared_module: shared_module}
  end

  test "superusers manage access and create entries", %{
    conn: conn,
    current_user: current_user,
    site: site,
    shared_module: shared_module
  } do
    {:ok, view, html} = live(conn, "/admin/config/content/shared_library")

    assert html =~ "Shared content library"
    assert html =~ "Shared hero"
    assert has_element?(view, "#access-module")

    view
    |> form("#access-module", access: %{kind: "module", ids: [shared_module.id]})
    |> render_submit()

    assert SharedLibrary.enabled?(site, :module, shared_module.id)

    view
    |> element("#shared-module-#{shared_module.id} button[phx-click=customize]")
    |> render_click()

    assert %{source_module_id: source_id} =
             SharedLibrary.get(:module, shared_module.id, :shared, site, @prefix)

    assert source_id == shared_module.id
    assert has_element?(view, "#shared-module-#{shared_module.id}", "Edit customization")

    # Each one asks first, in the admin's dialog (assets/src/confirm.js)
    card = "#shared-module-#{shared_module.id}"

    assert has_element?(
             view,
             ~s(#{card} button[phx-click="delete"][phx-value-kind="module"][phx-value-id="#{shared_module.id}"]) <>
               ~s([data-confirm-title="Delete this shared entry?"]) <>
               ~s([data-confirm="It cannot be deleted while any site uses it."]) <>
               ~s([data-confirm-ok="Delete"][data-confirm-destructive])
           )

    assert has_element?(
             view,
             ~s(#{card} button[phx-click="reset"][phx-value-id="#{shared_module.id}"]) <>
               ~s([data-confirm="Discard this environment's customization and use shared again?"]) <>
               ~s([data-confirm-ok="Reset to shared"][data-confirm-destructive])
           )

    assert {:ok, _} =
             SharedLibrary.update_shared(
               :module,
               shared_module.id,
               %{help_text: %{"en" => "Version two"}, version_note: "Add a field"},
               current_user
             )

    {:ok, view, _html} = live(conn, "/admin/config/content/shared_library")

    assert has_element?(
             view,
             ~s(#{card} button[phx-click="accept_update"][phx-value-id="#{shared_module.id}"]) <>
               ~s([data-confirm="Replace the customized version with the current shared version?"]) <>
               ~s([data-confirm-ok="Accept update"][data-confirm-destructive])
           )

    view
    |> form("#create-shared-container",
      entry: %{
        kind: "container",
        name: "Shared wrapper",
        namespace: "general",
        type: "liquid",
        code: "<main>{{ content }}</main>"
      }
    )
    |> render_submit()

    assert has_element?(view, "#shared-library-container", "Shared wrapper")
  end

  # A Reset with nothing to discard, and an Accept of a customization in the
  # trash, are refused on the screen
  test "Reset with no customization and Accept of a trashed one show an error", %{
    conn: conn,
    current_user: current_user,
    site: site,
    shared_module: shared_module
  } do
    :ok = SharedLibrary.enable(site, :module, shared_module.id)
    Brando.endpoint().subscribe("user:#{current_user.id}")
    {:ok, view, _html} = live(conn, "/admin/config/content/shared_library")

    render_click(view, "reset", %{"kind" => "module", "id" => shared_module.id})
    assert_receive %Phoenix.Socket.Broadcast{event: "toast", payload: %{level: :error}}

    {:ok, override} = SharedLibrary.customize(:module, shared_module.id, site, @prefix, current_user)

    override
    |> Ecto.Changeset.change(deleted_at: DateTime.truncate(DateTime.utc_now(), :second))
    |> Brando.Repo.update!(prefix: @prefix)

    render_click(view, "accept_update", %{"kind" => "module", "id" => shared_module.id})
    assert_receive %Phoenix.Socket.Broadcast{event: "toast", payload: %{level: :error}}
    assert Brando.Repo.get!(Brando.Content.Module, override.id, prefix: @prefix).deleted_at
  end

  test "the full module editor opens shared entries from public", %{
    conn: conn,
    shared_module: shared_module
  } do
    assert {:ok, _view, html} =
             live(conn, "/admin/config/content/shared_library/modules/update/#{shared_module.id}")

    assert html =~ "Shared module library"
    assert html =~ "Changelog note"
  end

  # A module override is module code in the site: a superuser's.
  test "site administrators cannot customize modules nor mutate the global library", %{
    site: site,
    shared_module: shared_module
  } do
    site_admin =
      Brando.Factory.insert(:random_user,
        role: :editor,
        config: %Brando.Users.UserConfig{}
      )

    assert :ok = SharedLibrary.enable(site, :module, shared_module.id)
    assert {:ok, _assignment} = Access.grant(site_admin, site, :admin)
    conn = log_in_user(Phoenix.ConnTest.build_conn(), site_admin)

    assert {:ok, view, html} = live(conn, "/admin/config/content/shared_library")
    assert html =~ "Site library"
    refute has_element?(view, "#create-shared-module")

    refute has_element?(view, "#shared-module-#{shared_module.id} button[phx-click=customize]")
    render_click(view, "customize", %{"kind" => "module", "id" => shared_module.id})

    assert %{source_module_id: nil, library_origin: :shared} =
             SharedLibrary.get(:module, shared_module.id, :shared, site, @prefix)

    render_click(view, "delete", %{"kind" => "module", "id" => shared_module.id})
    assert SharedLibrary.get_shared(:module, shared_module.id)
  end

  test "users without site access are redirected" do
    editor =
      Brando.Factory.insert(:random_user,
        role: :editor,
        config: %Brando.Users.UserConfig{}
      )

    conn = log_in_user(Phoenix.ConnTest.build_conn(), editor)

    assert {:error, {:redirect, %{to: "/admin/access-denied"}}} =
             live(conn, "/admin/config/content/shared_library")
  end
end
