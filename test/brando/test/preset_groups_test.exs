defmodule Brando.Test.PresetGroupsTest do
  # Not async: it commits preset groups outside the sandbox, which the tests that count, import
  # or seed groups must not see. on_exit removes them again.
  use ExUnit.Case, async: false

  import Brando.Test.Support
  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization.{Catalog, Grant, Group, Membership, Migration}
  alias Brando.Test.Users
  alias BrandoIntegration.Repo
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    put_test_env(:authorization_mode, :groups)
    put_test_env(:tenancy_mode, :none)

    before = Sandbox.unboxed_run(Repo, fn -> Repo.all(from(g in Group, select: g.id)) end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn -> Repo.delete_all(from(g in Group, where: g.id not in ^before)) end)
      # Registry.create_site/1 caches the sites these tests make for the whole node
      Brando.Tenant.Cache.clear()
    end)

    :ok
  end

  describe "seed_preset_groups/0" do
    test "commits the Superuser group and the standalone presets with their default grants" do
      assert :ok = Users.seed_preset_groups()

      assert committed_presets() == [
               {:installation, :superuser},
               {:standalone, :admin},
               {:standalone, :editor},
               {:standalone, :user}
             ]

      for {kind, preset} <- committed_presets(), do: assert(grants(kind, preset) == defaults(kind, preset))
    end

    test "commits the presets of every committed site with several sites" do
      put_test_env(:tenancy_mode, :multi)
      sites = Sandbox.unboxed_run(Repo, fn -> [site("Seeded A", "seeded-a"), site("Seeded B", "seeded-b")] end)
      on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> Enum.each(sites, &Repo.delete!/1) end) end)

      assert :ok = Users.seed_preset_groups()

      for site <- sites do
        presets =
          Sandbox.unboxed_run(Repo, fn ->
            Repo.all(from(g in Group, where: g.site_id == ^site.id, select: g.preset, order_by: g.preset))
          end)

        assert presets == [:admin, :editor, :user]
      end
    end

    test "run twice, puts changed and incomplete presets back at the defaults" do
      assert :ok = Users.seed_preset_groups()
      editor = preset_group(:standalone, :editor)
      admin = preset_group(:standalone, :admin)
      [removed | _] = defaults(:standalone, :admin)
      [added | _] = defaults(:standalone, :admin) -- defaults(:standalone, :editor)

      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from(g in Grant, where: g.group_id == ^admin.id and g.permission_key == ^removed))
        Repo.insert!(%Grant{group_id: editor.id, permission_key: added})
      end)

      refute grants(:standalone, :admin) == defaults(:standalone, :admin)
      refute grants(:standalone, :editor) == defaults(:standalone, :editor)

      assert :ok = Users.seed_preset_groups()
      assert grants(:standalone, :editor) == defaults(:standalone, :editor)
      assert grants(:standalone, :admin) == defaults(:standalone, :admin)
      assert preset_group(:standalone, :editor).id == editor.id
    end

    test "commits all of it or nothing" do
      # A group that holds the Editor preset's key makes creating the Editor preset fail
      Sandbox.unboxed_run(Repo, fn ->
        Repo.insert!(%Group{key: "editor", name: "Not the preset", scope_kind: :standalone})
      end)

      assert_raise Ecto.ConstraintError, fn -> Users.seed_preset_groups() end
      assert committed_presets() == []
    end
  end

  describe "after seed_preset_groups/0" do
    setup do
      :ok = Users.seed_preset_groups()
      :ok = Sandbox.checkout(Repo)
      :ok
    end

    test "role users join the committed presets without the authorization lock" do
      superuser = Users.insert_user()
      editor = Users.insert_user(role: :editor)

      assert advisory_locks() == 0
      assert memberships(superuser) == [{:installation, :superuser}]
      assert memberships(editor) == [{:standalone, :editor}]
    end

    test "a membership a test took away stays away after a backfill" do
      superuser = Users.insert_user()
      editor = Users.insert_user(role: :editor)
      Repo.delete_all(from(m in Membership, where: m.user_id in ^[superuser.id, editor.id]))

      assert {:ok, _} = Migration.run()
      assert memberships(superuser) == []
      assert memberships(editor) == []
    end

    test "a single site made in the test gives its own preset group" do
      put_test_env(:tenancy_mode, :single)

      for key <- ["single-one", "single-two"] do
        site = site(key, key)
        put_test_env(:site_key, key)
        user = Users.insert_user(role: :editor)

        assert [%Group{site_id: site_id, preset: :editor}] = member_groups(user)
        assert site_id == site.id

        Repo.delete_all(from(m in Membership, where: m.user_id == ^user.id))
        assert {:ok, _} = Migration.run()
        assert member_groups(user) == []
      end

      put_test_env(:site_key, "single-missing")
      assert_raise ArgumentError, ~r/:site_not_found/, fn -> Users.insert_user(role: :editor) end
    end
  end

  test "role users are made concurrently, each in its own sandbox transaction" do
    :ok = Users.seed_preset_groups()
    parent = self()

    first =
      Task.async(fn ->
        :ok = Sandbox.checkout(Repo)
        user = Users.insert_user(role: :editor)
        send(parent, {:made, user})

        receive do
          :finish -> Sandbox.checkin(Repo)
        after
          10_000 -> raise "the first test was never finished"
        end
      end)

    assert_receive {:made, first_user}, 10_000

    second =
      Task.async(fn ->
        :ok = Sandbox.checkout(Repo)
        users = [Users.insert_user(role: :editor), Users.insert_user(role: :admin)]
        Sandbox.checkin(Repo)
        users
      end)

    # On the lock, the second waits until the first checks in
    assert [%{role: :editor}, %{role: :admin}] = second_users = Task.await(second, 5_000)
    send(first.pid, :finish)
    Task.await(first)

    user_ids = [first_user.id | Enum.map(second_users, & &1.id)]

    Sandbox.unboxed_run(Repo, fn ->
      assert Repo.all(from(u in Brando.Users.User, where: u.id in ^user_ids)) == []
      assert Repo.all(from(m in Membership, where: m.user_id in ^user_ids)) == []
    end)

    assert length(committed_presets()) == 4
  end

  defp committed_presets do
    Sandbox.unboxed_run(Repo, fn ->
      Repo.all(
        from(g in Group,
          where: not is_nil(g.preset),
          select: {g.scope_kind, g.preset},
          order_by: [g.scope_kind, g.preset]
        )
      )
    end)
  end

  defp preset_group(kind, preset) do
    Sandbox.unboxed_run(Repo, fn ->
      Repo.one!(from(g in Group, where: g.scope_kind == ^kind and g.preset == ^preset and is_nil(g.site_id)))
    end)
  end

  defp grants(kind, preset) do
    group = preset_group(kind, preset)

    Sandbox.unboxed_run(Repo, fn ->
      Enum.sort(Repo.all(from(g in Grant, where: g.group_id == ^group.id, select: g.permission_key)))
    end)
  end

  defp defaults(kind, preset), do: Enum.sort(Catalog.preset_permissions(preset, kind))

  defp advisory_locks do
    %{rows: [[count]]} =
      Ecto.Adapters.SQL.query!(
        Repo,
        "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid()"
      )

    count
  end

  defp member_groups(user) do
    Repo.all(from(g in Group, join: m in Membership, on: m.group_id == g.id, where: m.user_id == ^user.id))
  end

  defp memberships(user), do: Enum.map(member_groups(user), &{&1.scope_kind, &1.preset})

  defp site(name, key) do
    {:ok, site} =
      Brando.Tenant.Registry.create_site(%{
        name: name,
        key: key,
        languages: ["en"],
        default_language: "en",
        status: :active,
        delivery_mode: :dynamic
      })

    site
  end
end
