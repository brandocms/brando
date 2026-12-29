defmodule Brando.Revisions.RevisionSitesTest do
  # A revision copied with its environment, stored in the one it was taken in,
  # restores the entry of the environment it is activated in, and names the
  # records there. Not async: the test creates two environments' schemas.
  use Brando.ConnCase, async: false

  alias Brando.Authorization.Boundary
  alias Brando.Authorization.Groups
  alias Brando.Authorization.Scope
  alias Brando.EntryDocument
  alias Brando.Factory
  alias Brando.Pages.Page
  alias Brando.Repo
  alias Brando.Revisions
  alias Brando.Revisions.Revision
  alias Brando.Tenant

  setup do
    user = Factory.insert(:random_user, role: :superuser)
    image = Factory.insert(:image, path: "stored.jpg")
    # Copied into both environments' schemas below
    page = Factory.insert(:page, title: "Now", creator: user, meta_image_id: image.id)

    put_test_env(:tenancy_mode, :multi)
    Tenant.put_prefix(nil)

    {:ok, site} =
      Tenant.Registry.create_site(%{
        name: "Revisions",
        key: "revision-sites",
        languages: ["no", "en"],
        default_language: "no",
        status: :active,
        delivery_mode: :dynamic
      })

    on_exit(fn ->
      Tenant.put_prefix(nil)
      Tenant.Cache.clear()
    end)

    environments = for key <- ~w(production staging), do: tenant_environment!(site, key)
    [production, staging] = for environment <- environments, do: Tenant.prefix(site, environment)

    %{user: user, page: page, image: image, production: production, staging: staging}
    |> Map.merge(%{site: site, environment: hd(environments)})
  end

  test "one revision activated in two environments changes each its own", c do
    in_each = fn fun -> for prefix <- [c.production, c.staging], do: Tenant.with_prefix(prefix, fun) end
    page = fn -> Repo.get!(Page, c.page.id) end

    # Taken in production, and copied to staging with it
    revision =
      Tenant.with_prefix(c.production, fn ->
        {:ok, revision} = Revisions.create_revision(%{page.() | title: "Then"}, c.user, false)
        revision
      end)

    Tenant.with_prefix(c.staging, fn ->
      row = Map.take(revision, Revision.__schema__(:fields) -- [:id])
      Repo.insert_all(Revision, [row])
      Repo.update_all(Brando.Images.Image, set: [path: "staging.jpg"])
    end)

    images =
      in_each.(fn ->
        {:ok, {_, {_, entry}}} = Revisions.get_revision(Page, c.page.id, revision.revision)
        entry.meta_image.path
      end)

    assert images == ["stored.jpg", "staging.jpg"]

    for {prefix, titles} <- [{c.staging, ["Now", "Then"]}, {c.production, ["Then", "Then"]}] do
      Tenant.with_prefix(prefix, fn ->
        assert {:ok, %{title: "Then"}} = Revisions.set_entry_to_revision(Page, c.page.id, revision.revision, c.user)
      end)

      assert in_each.(fn -> page.().title end) == titles
    end
  end

  # Users are the installation's: no site scope grants reading them
  test "a related user is named for a superuser in a site, and to anyone else only themselves", c do
    put_test_env(:authorization_mode, :groups)
    {:ok, _} = Brando.Authorization.Migration.run()
    reader = Factory.insert(:random_user, role: :user)
    owner = Scope.site(c.user, c.site, c.environment)
    keys = ["brando.admin.access", "brando.pages.read", "brando.profile.read"]
    {:ok, group} = Groups.create(owner, %{name: "Pages"}, keys)
    {:ok, :ok} = Groups.add_member(owner, group.id, reader.id)

    updated_by = fn viewer, id ->
      Tenant.with_prefix(c.production, fn ->
        Boundary.with_scope(Scope.site(viewer, c.site, c.environment), fn ->
          document = EntryDocument.own(%{Repo.get!(Page, c.page.id) | updated_by_id: id})
          %{updated_by: user, updated_by_id: ^id} = EntryDocument.with_references(document)
          user && user.id
        end)
      end)
    end

    assert updated_by.(c.user, reader.id) == reader.id
    assert updated_by.(reader, c.user.id) == nil
    assert updated_by.(reader, reader.id) == reader.id
  end
end
