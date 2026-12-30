defmodule Brando.Revisions.RevisionSitesTest do
  # A revision copied with its environment, stored in the one it was taken in,
  # restores the entry of the environment it is activated in, and names the
  # records there. Not async: the test creates two environments' schemas.
  use Brando.ConnCase, async: false

  alias Brando.Authorization.Boundary
  alias Brando.Authorization.Groups
  alias Brando.Authorization.Scope
  alias Brando.Content.Transfer.EntryCodec
  alias Brando.Content.Var
  alias Brando.EntryDocument
  alias Brando.Factory
  alias Brando.Pages.Page
  alias Brando.Repo
  alias Brando.Revisions
  alias Brando.Revisions.Revision
  alias Brando.Tenant
  alias Brando.Translations.Labels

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

  defp count_queries(fun) do
    test = self()
    counter = :counters.new(1, [])
    id = {__MODULE__, make_ref()}
    count = fn _event, _measurements, _meta, _config -> if self() == test, do: :counters.add(counter, 1, 1) end
    :telemetry.attach(id, [:brando_integration, :repo, :query], count, nil)
    result = fun.()
    :telemetry.detach(id)
    {result, :counters.get(counter, 1)}
  end

  for mode <- [:legacy, :groups] do
    @tag mode: mode
    test "one revision activated in two environments changes each its own, #{mode}", c do
      if c.mode == :groups do
        put_test_env(:authorization_mode, :groups)
        {:ok, _} = Brando.Authorization.Migration.run()
      end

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
  end

  # The page has the same id in both
  test "entries of two environments in one list have each its own rows", c do
    pages =
      for prefix <- [c.production, c.staging] do
        Tenant.with_prefix(prefix, fn ->
          Repo.insert!(%Var{type: :string, key: "place", value: prefix, page_id: c.page.id})
          Repo.get!(Page, c.page.id)
        end)
      end

    assert [%{vars: [%{value: production}]}, %{vars: [%{value: staging}]}] = EntryCodec.preload(pages)
    assert {production, staging} == {c.production, c.staging}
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

  # The shared library and a site each number their own
  test "a block's module, container and palette are the shared library's or the site's own, as the block says", c do
    alias Brando.Content.Block
    alias Brando.Content.Container
    alias Brando.Content.Module
    alias Brando.Content.Palette
    alias Brando.Content.SharedLibrary

    entries = fn name, prefix, fields ->
      text = %{"en" => name}

      for entry <- [
            %Module{name: text, namespace: text, help_text: text, class: name, code: ""},
            %Container{name: name, namespace: "general", help_text: name, code: ""},
            %Palette{name: name, key: name, namespace: "general"}
          ],
          do:
            entry
            |> struct!([uid: "#{name}-#{System.unique_integer([:positive])}"] ++ fields)
            |> Repo.insert!(prefix: prefix)
    end

    # The third shared one is in the site too, changed there
    for id <- 71..73, do: entries.("shared#{id}", "public", id: id)
    for id <- 71..72, do: entries.("local#{id}", c.production, id: id)
    [module, container, palette] = entries.("changed", c.production, id: 173)

    for {entry, field} <- [{module, :source_module_id}, {container, :source_container_id}, {palette, :source_palette_id}],
        do: entry |> Ecto.Changeset.change([{field, 73}]) |> Repo.update!(prefix: c.production)

    block = fn id, origin ->
      own = for name <- [:module, :container, :palette], do: {:"#{name}_id", id}
      origins = for name <- [:module, :container, :palette], do: {:"#{name}_origin", origin}
      %Page.Blocks{block: struct!(%Block{uid: "#{origin}-#{id}", type: :module}, own ++ origins)}
    end

    blocks = [block.(71, :local), block.(71, :shared), block.(72, :shared), block.(73, :shared), block.(74, :shared)]

    names = fn document ->
      for %{block: block} <- document.entry_blocks,
          do:
            Enum.uniq([
              block.module && block.module.name["en"],
              block.container && block.container.name,
              block.palette && block.palette.name
            ])
    end

    Tenant.with_prefix(c.production, fn ->
      document = EntryDocument.own(%{Repo.get!(Page, c.page.id) | entry_blocks: blocks})
      loaded = EntryDocument.with_references(document)
      assert names.(loaded) == [["local71"], ["shared71"], ["shared72"], ["changed"], [nil]]

      # A translation's work list names the blocks the same way, however many
      {index, queries} = count_queries(fn -> Labels.block_index(Page, document) end)
      labels = Map.new(index, fn {_identity, block} -> {block.uid, block.module_name} end)

      assert Enum.map(document.entry_blocks, &labels[&1.block.uid]) ==
               ["local71", "shared71", "shared72", "changed", "Block"]

      assert queries == 3

      # As the library gives each, by the id the block has
      %{block: changed} = Enum.at(loaded.entry_blocks, 3)
      assert %{id: 73, override_id: 173, library_origin: :shared} = changed.module
      assert changed.module.id == SharedLibrary.get_for_current_tenant(:module, 73, :shared).id

      # One loaded by its id alone is not the record the block names
      [first, shared | _] = document.entry_blocks

      wrong = %{
        document
        | entry_blocks: [first, put_in(shared.block, Map.put(shared.block, :module, Repo.get!(Module, 71)))]
      }

      assert names.(EntryDocument.with_references(wrong)) == [["local71"], ["shared71"]]

      put_test_env(:authorization_mode, :groups)
      {:ok, _} = Brando.Authorization.Migration.run()
      reader = Factory.insert(:random_user, role: :user)
      owner = Scope.site(c.user, c.site, c.environment)

      {:ok, group} =
        Groups.create(owner, %{name: "Pages"}, [
          "brando.admin.access",
          "brando.pages.read",
          Brando.Authorization.Catalog.get(:read, Palette).key
        ])

      {:ok, :ok} = Groups.add_member(owner, group.id, reader.id)

      Boundary.with_scope(Scope.site(reader, c.site, c.environment), fn ->
        assert Enum.take(names.(EntryDocument.with_references(document)), 2) == [[nil, "local71"], [nil, "shared71"]]
      end)

      Boundary.with_scope(owner, fn ->
        assert Enum.take(names.(EntryDocument.with_references(document)), 2) == [["local71"], ["shared71"]]
      end)
    end)
  end
end
