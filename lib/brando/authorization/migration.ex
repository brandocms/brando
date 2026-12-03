defmodule Brando.Authorization.Migration do
  @moduledoc """
  Explicit, idempotent migration from legacy roles to scoped group memberships.

  Run the report before enabling `config :brando, authorization_mode: :groups`.
  The migration creates grants only when a preset is first created. Re-running
  it never rewrites an administrator's permission edits.
  """
  import Ecto.Query, only: [from: 2]
  alias Brando.Authorization.{Catalog, Grant, Group, Groups, Membership, Scope}
  alias Brando.Repo

  @doc "Reports the intended mappings without changing the database."
  def report do
    users = Repo.all(Brando.Users.User)
    assignments = Repo.all(Brando.Users.UserSite)

    %{
      mode: Brando.Tenant.mode(),
      users: length(users),
      assignments: length(assignments),
      superusers: Enum.count(users, &(&1.role == :superuser)),
      unassigned_user_ids:
        if(Brando.Tenant.mode() == :multi,
          do:
            for(user <- users, user.role != :superuser, not Enum.any?(assignments, &(&1.user_id == user.id)), do: user.id),
          else: []
        ),
      application_rules: legacy_rules_report()
    }
  end

  @doc "Backfills scoped presets and memberships. Does not enable the new resolver."
  def run(opts \\ []) do
    if Keyword.get(opts, :dry_run, false) do
      {:ok, report()}
    else
      Repo.transaction(&backfill/0)
    end
  end

  @doc """
  Gives one user the memberships `run/1` gives their role, in the scopes it
  picks, and records the import, so a later run leaves them as they are. The
  role is the stored one, read under the lock.
  """
  def import_user(%Brando.Users.User{} = user), do: import_user(user, lock: true)

  @doc """
  `import_user/1` with `lock: true`. With `lock: false`, as `Brando.Test`'s
  role-user helpers call it, the authorization lock is taken only before a
  missing preset group is created: imports into committed presets run
  concurrently, and the role is read without the lock.
  """
  def import_user(%Brando.Users.User{} = user, lock: lock?) do
    Repo.transaction(fn ->
      if lock?, do: Groups.lock!()

      case Repo.get(Brando.Users.User, user.id) do
        nil -> Repo.rollback(:user_not_found)
        current -> import_users([current])
      end

      :ok
    end)
  end

  @doc """
  Creates the installation's Superuser group and the preset groups of the
  standalone scope, or of every site, that are missing, and puts every
  preset's grants back at the defaults, under the lock, in one transaction.
  This discards an administrator's grant edits: it is for test databases
  (`Brando.Test.seed_preset_groups/0`), not for an installation.
  """
  def reset_presets do
    Repo.transaction(fn ->
      Groups.lock!()

      for {scope, preset} <- [{Scope.installation(nil), :superuser} | scope_presets()] do
        group = ensure_preset(scope, preset)
        Repo.delete_all(from(g in Grant, where: g.group_id == ^group.id))
        insert_grants(group, preset, scope)
      end

      :ok
    end)
  end

  defp scope_presets do
    scopes =
      if Brando.Tenant.mode() == :none,
        do: [Scope.standalone(nil)],
        else: Enum.map(Repo.all(Brando.Sites.Site), &Scope.site(nil, &1))

    for scope <- scopes, preset <- [:user, :editor, :admin], do: {scope, preset}
  end

  defp backfill do
    Groups.lock!()
    import_users(Repo.all(Brando.Users.User))
    report()
  end

  defp import_users(users) do
    superuser = ensure_preset(Scope.installation(nil), :superuser)
    Enum.each(users, &import_superuser(&1, superuser))
    migrate_scopes(users)
  end

  defp import_superuser(user, superuser) do
    if user.role == :superuser,
      do: import_once("users", user.id, fn -> insert_membership(user.id, superuser.id) end)
  end

  @doc "Seeds an explicitly selected scope. Intended for provisioning and operator setup."
  def seed_scope(%Scope{} = scope) do
    Repo.transaction(fn ->
      Groups.lock!()
      Enum.map([:user, :editor, :admin], &ensure_preset(scope, &1))
    end)
  end

  @doc "Explicit operator recovery: restores an eligible account's system membership."
  def recover_superuser(user) do
    result =
      Repo.transaction(fn ->
        Groups.lock!()
        current = Repo.get(Brando.Users.User, user.id)
        unless current && current.active && is_nil(current.deleted_at), do: Repo.rollback(:inactive_account)
        group = ensure_preset(Scope.installation(current), :superuser)
        insert_membership(current.id, group.id)

        Repo.insert!(%Brando.Authorization.AuditEvent{
          action: "operator.superuser_recovered",
          group_id: group.id,
          subject_user_id: current.id,
          after: %{user_id: current.id}
        })

        :ok
      end)

    if result == {:ok, :ok},
      do: Phoenix.PubSub.broadcast(Brando.pubsub(), "brando:authorization", {:authorization_changed, :all})

    result
  end

  defp migrate_scopes(users) do
    case Brando.Tenant.mode() do
      :none ->
        migrate_users(users, Scope.standalone(nil))

      :single ->
        site = Brando.Tenant.Registry.get_site_by_key(Brando.RuntimeConfig.get(:site_key))
        if is_nil(site), do: Repo.rollback(:site_not_found)
        migrate_users(users, Scope.site(nil, site))

      :multi ->
        user_ids = Enum.map(users, & &1.id)
        Enum.each(Repo.all(Brando.Sites.Site), &migrate_site(&1, user_ids))
    end
  end

  defp migrate_site(site, user_ids) do
    scope = Scope.site(nil, site)
    presets = Map.new([:user, :editor, :admin], &{&1, ensure_preset(scope, &1)})

    Repo.all(from(a in Brando.Users.UserSite, where: a.site_id == ^site.id and a.user_id in ^user_ids))
    |> Enum.each(&import_site_assignment(&1, presets))
  end

  defp import_site_assignment(assignment, presets) do
    import_once("user_sites", assignment.id, fn ->
      insert_membership(assignment.user_id, presets[assignment.role].id)
    end)
  end

  defp migrate_users(users, scope) do
    presets = Map.new([:user, :editor, :admin], &{&1, ensure_preset(scope, &1)})

    Enum.each(users, fn user ->
      source = "users:#{scope.kind}:#{scope.site_id}"
      if group = presets[user.role], do: import_once(source, user.id, fn -> insert_membership(user.id, group.id) end)
    end)
  end

  defp ensure_preset(scope, preset) do
    query = from(g in Group, where: g.scope_kind == ^scope.kind and g.preset == ^preset)

    query =
      if scope.site_id,
        do: from(g in query, where: g.site_id == ^scope.site_id),
        else: from(g in query, where: is_nil(g.site_id))

    case Repo.one(query) do
      nil ->
        # Callers that took the lock already hold it; the others take it before creating
        Groups.lock!()
        Repo.one(query) || create_preset(scope, preset)

      group ->
        group
    end
  end

  defp create_preset(scope, preset) do
    group =
      Repo.insert!(%Group{
        key: Atom.to_string(preset),
        name: String.capitalize(Atom.to_string(preset)),
        description: description(preset),
        scope_kind: scope.kind,
        site_id: scope.site_id,
        preset: preset
      })

    insert_grants(group, preset, scope)
    group
  end

  defp insert_grants(group, preset, scope) do
    grants = Enum.map(Catalog.preset_permissions(preset, scope.kind), &%{group_id: group.id, permission_key: &1})
    Repo.insert_all(Grant, grants)
  end

  defp insert_membership(user_id, group_id) do
    Repo.insert_all(Membership, [%{user_id: user_id, group_id: group_id, inserted_at: DateTime.utc_now()}],
      on_conflict: :nothing
    )
  end

  defp import_once(source, id, fun) do
    {count, _} =
      Repo.insert_all(
        "authorization_legacy_mappings",
        [%{source: source, source_id: id, inserted_at: DateTime.utc_now()}],
        on_conflict: :nothing,
        prefix: "public"
      )

    if count == 1, do: fun.()
  end

  defp description(:superuser), do: "Installation administration and access across active sites."
  defp description(:admin), do: "Manage content and settings within this workspace."
  defp description(:editor), do: "Create, edit and publish content."
  defp description(:user), do: "No workspace access until another group grants it."

  @doc "Inspects each legacy role without claiming to translate application policy."
  def legacy_rules_report(module \\ Brando.authorization()) do
    if Code.ensure_loaded?(module) and function_exported?(module, :__rules__, 1) do
      roles = Enum.map([:superuser, :admin, :editor, :user], &inspect_rules(module, &1))

      %{
        module: inspect(module),
        available: true,
        roles: roles,
        review_count: Enum.sum(Enum.map(roles, &length(&1.rules)))
      }
    else
      %{module: inspect(module), available: false, roles: [], review_count: 0}
    end
  end

  defp inspect_rules(module, role) do
    rules =
      Enum.map(module.__rules__(role), fn rule ->
        %{
          action: to_string(rule.action),
          subject: inspect(rule.subject),
          effect: if(rule.inverted, do: "Cannot", else: "Can"),
          conditions: if(rule.conditions, do: inspect(rule.conditions, pretty: true, limit: :infinity)),
          conditional: not is_nil(rule.conditions)
        }
      end)

    %{role: role, rules: rules, error: nil}
  rescue
    FunctionClauseError -> %{role: role, rules: [], error: "No rules declared for this role."}
    _ -> %{role: role, rules: [], error: "Rules could not be inspected. Review the application module before cutover."}
  end
end
