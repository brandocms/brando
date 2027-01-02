defmodule Brando.Authorization.Boundary do
  @moduledoc """
  Authorization at generated context boundaries and scoped admin reads.

  Public frontend queries keep their existing behavior outside an admin scope.
  Context mutations with a user always enforce groups once group mode is enabled.
  `:system` is reserved for explicitly trusted maintenance code.

  ## Two modes

  `config :brando, authorization_mode:` is `:legacy` (the default: the
  application's role rules) or `:groups`. In legacy mode `run/4` calls `fun`
  with no transaction, and checks only what the roles always meant:

    * module and container code (`Brando.Authorization.Catalog.superuser_only?/2`)
      is written by superusers, in both modes, and so are the fields
      `Brando.Authorization.Catalog.superuser_only_fields/1` names, such as a
      fragment's `wrapper`;
    * a `:user` account writes nothing but its own profile;
    * an account deactivates, deletes or brings back only accounts at or below
      its own role (`:user` < `:editor` < `:admin` < `:superuser`).

  Changing another user's email or password takes a superuser in both modes
  (`Brando.Trait.ProtectPassword.allowed?/2`): the email is where a password
  reset link goes. Everything else is allowed. A change to group-mode
  behaviour leaves legacy mode as it was unless it means to change it too;
  test both.

  ## `:forbidden`

  `{:error, :forbidden}` is every denial, not only a missing grant: an
  inactive account, an inactive site, a scope that does not match its site,
  environment or subject (`:wrong_scope`), an unknown permission, no backend
  access, a protected account or a resource policy. `Brando.Authorization.explain/3`
  gives the reason. Treat `:forbidden` as "not allowed in this scope", not as
  "lacks the grant".
  """
  alias Brando.Authorization.{Catalog, Engine, Groups, Scope}
  alias Brando.Repo
  alias Brando.Tenant
  alias Brando.Trait.ProtectPassword
  alias Brando.Trait.ProtectRole
  alias Brando.Users.User
  alias Brando.Videos.ProviderLibrary
  alias Brando.Videos.Video

  @scope_key {__MODULE__, :scope}
  @presentation_key {__MODULE__, :presentation}
  @query_action_key {__MODULE__, :query_action}
  @read_generation_key {__MODULE__, :read_generation}

  def current_scope, do: Process.get(@scope_key)
  def put_scope(%Scope{} = scope), do: Process.put(@scope_key, scope)
  def put_scope(nil), do: Process.delete(@scope_key)

  @doc """
  Caches the admin's authorization snapshot for menus and other presentation in this process.

  `presentation/0` only returns it while the same scope is current.
  """
  def put_presentation(snapshot), do: Process.put(@presentation_key, snapshot)

  def presentation do
    case Process.get(@presentation_key) do
      %{scope: scope} = snapshot -> if scope == current_scope(), do: snapshot
      _ -> nil
    end
  end

  @doc """
  A count this process raises (`next_read_generation/0`) whenever what its
  admin may read can have changed: on a change of permissions
  (`{:authorization_changed, _}`), and when a form reads its entry again,
  since a record read policy (an owner check) can decide otherwise with the
  same grants. Presentation that keeps read decisions between renders keys
  them on it, with the grants.

  Group authorization only: without it everything may be read
  (`readable_entries/1`, `identifiers/1`), so the count stays put and
  nothing is read again for it.
  """
  def read_generation, do: Process.get(@read_generation_key, 0)

  def next_read_generation do
    if Engine.enabled?() do
      generation = read_generation() + 1
      Process.put(@read_generation_key, generation)
      generation
    else
      read_generation()
    end
  end

  @doc "Runs scoped admin reads, restoring the previous process context afterwards."
  def with_scope(scope, fun) do
    previous = current_scope()
    put_scope(scope)

    try do
      fun.()
    after
      put_scope(previous)
    end
  end

  @doc """
  Runs `fun` as a context mutation after checking that `actor` may perform `action` on `schema`.

  With groups enabled the check and `fun` share one transaction inside the actor's scope and
  tenant prefix, and `fun` receives the authorized user. A denied check or an `{:error, reason}`
  from `fun` rolls back and returns `{:error, reason}`. `:system` runs `fun` directly; so does
  legacy mode, after its checks (see the moduledoc), with the user's role read afresh.
  """
  def run(:system, _action, _schema, fun), do: with_scope(nil, fn -> fun.(:system) end)

  def run(actor, action, schema, fun) do
    if Engine.enabled?() do
      run_authorized(actor_scope(actor), action, schema, fun)
    else
      actor = fresh_role(actor)
      with :ok <- legacy_authorize(actor, action, schema), do: fun.(actor)
    end
  end

  defp run_authorized(scope, action, schema, fun) do
    result =
      Repo.transaction(fn ->
        if schema == Brando.Users.User, do: Groups.lock!()
        with_scope(scope, fn -> run_in_scope(scope, action, schema, fun) end)
      end)

    case result do
      {:ok, value} ->
        if schema == Brando.Users.User,
          do: Phoenix.PubSub.broadcast(Brando.pubsub(), "brando:authorization", {:authorization_changed, :all})

        value

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp run_in_scope(scope, action, schema, fun) do
    snapshot = Engine.snapshot(scope)

    unless run_allowed?(snapshot, action, schema), do: Repo.rollback(:forbidden)

    if scope.kind == :site and schema.__schema__(:prefix) != "public" and not is_binary(scope.prefix),
      do: Repo.rollback(:forbidden)

    result = Brando.Tenant.with_prefix(scope.prefix, fn -> fun.(snapshot.user) end)

    case result do
      {:error, reason} -> Repo.rollback(reason)
      value -> value
    end
  end

  defp run_allowed?(snapshot, action, schema) do
    Engine.can?(snapshot, action, schema) or
      (schema == Brando.Users.User and action == :update and Engine.can?(snapshot, :update, :profile))
  end

  def authorize(:system, _, _), do: :ok

  def authorize(actor, action, subject) do
    if Engine.enabled?(),
      do: Engine.authorize(actor_scope(actor), action, subject),
      else: legacy_authorize(fresh_role(actor), action, subject)
  end

  @doc """
  The entries from one operation that the actor may not perform `action` on.
  Loads the actor's current permissions once and checks each concrete record.

  A schema among them is a row that can't be told from others, as its table has no
  `:id`. With a record policy it is forbidden, as that can refuse any of them.
  """
  def forbidden_entries(_entries, :system, _action), do: []

  def forbidden_entries(entries, actor, action) do
    if Engine.enabled?() do
      snapshot = Engine.snapshot(actor_scope(actor))
      Enum.reject(entries, &(Engine.can?(snapshot, action, &1) and not Engine.record_policy?(&1)))
    else
      actor = fresh_role(actor)
      Enum.reject(entries, &(legacy_authorize(actor, action, &1) == :ok))
    end
  end

  @doc """
  Whether `actor` is a legacy `:user` account as stored now: it reads and
  exports, and writes nothing but its own profile. Always false with groups,
  where `Engine` answers per permission. `BrandoAdmin.Authorization.Events`
  asks this of a LiveComponent's event that may write.
  """
  def read_only_account?(actor) do
    not Engine.enabled?() and actor |> fresh_role() |> legacy_role() == :user
  end

  @doc """
  Whether `actor`, as stored now, may update `subject`, for what an open form
  sends the other editors. Nothing to tell them when this cannot be answered.
  """
  def may_update?(actor, subject) do
    authorize(actor, :update, subject) == :ok
  rescue
    _ -> false
  end

  @doc """
  Whether `actor`, as stored now, may change what a form open on `entry` holds:
  update the entry or, while it has no id, create one. A new entry has no
  creator yet, so a record policy can say nothing about it: the content type is
  asked for, as `editor_access/2` does.
  """
  def may_edit?(actor, %schema{id: nil}) do
    authorize(actor, :create, schema) == :ok
  rescue
    _ -> false
  end

  def may_edit?(actor, entry), do: may_update?(actor, entry)

  @doc """
  Current permissions for one editor operation. All the field decisions
  use the same read of the account. Record policies see the scoped row
  as it is now, including changes made since the editor was opened.
  """
  def editor_access(%User{} = actor, entry) do
    Tenant.ensure_current!(entry)
    if Engine.enabled?(), do: groups_editor(actor, entry), else: legacy_editor(actor, entry)
  rescue
    _ -> :error
  end

  defp groups_editor(actor, %schema{id: id} = entry) do
    Engine.with_snapshots(fn ->
      scope = actor_scope(actor)
      snapshot = Engine.snapshot(scope)
      record = if id, do: scope |> Engine.scope(:read, schema) |> Repo.get(id), else: entry
      editor_access(record, &Engine.can?(snapshot, &1, &2), snapshot.superuser?, actor.id, :groups)
    end)
  end

  defp legacy_editor(actor, entry) do
    site_key = Tenant.current_site_key()
    site_id = if Tenant.mode() == :multi and not is_nil(site_key), do: Tenant.Cache.get_site(site_key).id

    case Tenant.Access.legacy_standing(actor.id, site_id) do
      {role, true} ->
        editor_access(entry, &role_allows?(%{actor | role: role}, &1, &2), role == :superuser, actor.id, role)

      _ ->
        :error
    end
  end

  defp editor_access(nil, _, _, _, _), do: :error

  defp editor_access(%schema{id: id} = entry, allowed?, superuser?, user_id, role) do
    write? = if id, do: allowed?.(:update, entry), else: allowed?.(:create, schema)

    if (id && allowed?.(:read, entry)) || (is_nil(id) and write?) do
      publish? = allowed?.(:publish, schema)
      protected = if superuser?, do: [], else: Catalog.superuser_only_fields(schema)
      {account, roles} = account_fields(entry, user_id, role, allowed?, superuser?)

      {:ok,
       %{
         write?: write? and (publish? or Map.get(entry, :status) != :published),
         superuser?: superuser?,
         protected: protected ++ account,
         roles: roles,
         publish?: publish?,
         schedule?: allowed?.(:schedule, schema)
       }}
    else
      :error
    end
  end

  @profile_fields [:name, :email, :password, :language, :config, :avatar, :avatar_id, :updated_at]

  # An edit made under a lesser grant must not become another user's
  # authorized change. Use the same account rules as change/3.
  defp account_fields(%User{id: id} = user, user_id, role, allowed?, superuser?) do
    profile? = role == :user or (role == :groups and not allowed?.(:update, User))
    restricted = if profile?, do: User.__schema__(:fields) -- @profile_fields, else: []
    restricted = if superuser? or id in [nil, user_id], do: restricted, else: [:email | restricted]
    account_roles(role, user, restricted)
  end

  defp account_fields(_, _, _, _, _), do: {[], nil}

  defp account_roles(:groups, _, restricted), do: {[:role | restricted], nil}

  defp account_roles(role, user, restricted) do
    actor = %{role: role}
    user = if user.id, do: %{user | role: stored_role(user.id)}, else: user
    roles = Enum.filter(Ecto.Enum.values(User, :role), &ProtectRole.allowed?(actor, user, &1))
    restricted = if legacy_may_remove?(actor, user), do: restricted, else: [:active | restricted]
    {restricted, roles}
  end

  @doc """
  What `authorize/3` would answer in legacy mode for the role `actor` already
  holds, with no read: for presentation, which a template may ask many times
  per render. An open view's held user is brought up to date by
  `BrandoAdmin.Authorization`. Decide nothing with this; use `authorize/3`.
  """
  def role_allows?(actor, action, subject), do: legacy_authorize(actor, action, subject) == :ok

  @doc """
  Whether `actor` is a superuser: in the installation's superuser group with groups
  authorization, of the `:superuser` role without. Only superusers write module and
  container code, and act on another user's credentials. Reads the role afresh.
  """
  def superuser?(:system), do: true

  def superuser?(actor) do
    if Engine.enabled?(),
      do: Engine.superuser?(Scope.installation(%{id: user_id(actor)})),
      else: actor |> fresh_role() |> legacy_role() == :superuser
  end

  # A video is restored holding its lock (`Brando.Videos.ProviderLibrary.with_restore_lock/2`),
  # taken before `run/4` opens its transaction: the lock may be waited for
  # longer than a transaction may keep its connection. An actor who may not
  # restore it is refused before that wait, and `run/4` checks again under
  # the lock. Not while a live record of the same provider video is in the
  # environment (`{:error, {:recorded_here, live}}`), and not once it is
  # purged.
  def restore(actor, %Video{} = video) do
    with :ok <- authorize(actor, :restore, video),
         do: ProviderLibrary.with_restore_lock(video, fn -> run(actor, :restore, Video, &restore_video(&1, video)) end)
  end

  # An entry with blocks, or of a synchronized type, is restored in one
  # transaction: the module locks of `Brando.Content.guard_restore/1` hold
  # until it is restored, a page brings back the fragments trashed with it
  # (`after_restore/3`), and the source of synchronized translations the
  # translations trashed with it (`restore_translations/3`). `run/4` gives it
  # one only with group authorization, so in legacy mode and for `:system`
  # this does.
  def restore(actor, %{__struct__: schema} = entry) do
    if (Brando.Blueprint.blueprint?(schema) and schema.has_trait(Brando.Trait.Blocks)) or
         Brando.Translations.synchronized?(schema),
       do: Repo.transaction(fn -> commit_or_rollback(restore_with_run(actor, entry)) end),
       else: restore_with_run(actor, entry)
  end

  defp commit_or_rollback({:ok, restored}), do: restored
  defp commit_or_rollback({:error, reason}), do: Repo.rollback(reason)

  defp restore_with_run(actor, %{__struct__: schema} = entry) do
    run(actor, :restore, schema, fn user ->
      with :ok <- authorize(user, :restore, entry), do: restore_entry(user, entry)
    end)
  end

  defp restore_video(user, video) do
    with :ok <- authorize(user, :restore, video),
         do: ProviderLibrary.guard_restore(user, video, &restore_entry(user, &1))
  end

  # `opts` go to `Brando.Repo.restore/2`
  defp restore_entry(user, %{__struct__: schema} = entry, opts \\ []) do
    with :ok <- in_trash(entry),
         changeset <- Ecto.Changeset.change(entry, deleted_at: nil),
         :ok <- change(user, :update, changeset),
         :ok <- Brando.Translations.guard_restore(schema, entry),
         :ok <- Brando.Content.guard_restore(entry),
         {:ok, restored} <- restore_row(entry, opts),
         {:ok, restored} <- after_restore(restored, entry, user),
         :ok <- restore_translations(restored, entry, user) do
      Brando.Activity.restored(restored, user)
      Brando.Notes.entry_restored(schema, entry)
      Brando.Cache.entry_changed(restored)
      Brando.EditSession.tell_deleted(restored, nil)
      {:ok, restored}
    end
  end

  defp in_trash(%{deleted_at: nil}), do: {:error, :not_in_trash}
  defp in_trash(_entry), do: :ok

  # The restore changes only `deleted_at` and the fields freed in the trash:
  # an error on `deleted_at` is the row restored or gone since it was read,
  # any other an address it can't have (`{:taken, field}`)
  defp restore_row(entry, opts) do
    case Repo.restore(entry, opts) do
      {:error, %Ecto.Changeset{errors: [{:deleted_at, _error} | _]}} -> {:error, :not_in_trash}
      {:error, %Ecto.Changeset{errors: [{field, _error} | _]}} -> {:error, {:taken, field}}
      result -> result
    end
  end

  # Matched by name: a struct pattern would make this module depend on the page blueprint at compile time
  # A page brings back the fragments trashed with it (`trashed` is the page as
  # it was in the trash)
  defp after_restore(%{__struct__: Brando.Pages.Page} = page, trashed, user) do
    with {:ok, _fragments} <- Brando.Pages.restore_fragments(trashed, user), do: Brando.Pages.restored(page)
  end

  # A container's blocks rendered without it while it was in the trash
  defp after_restore(%{__struct__: Brando.Content.Container} = container, _trashed, _user) do
    Brando.Content.render_entries_using_container(container)
    Brando.Content.Definitions.changed()
    {:ok, container}
  end

  # A palette's blocks rendered without its colours while it was in the trash
  defp after_restore(%{__struct__: Brando.Content.Palette} = palette, _trashed, _user) do
    Brando.Content.render_entries_using_palette(palette)
    Brando.Content.Definitions.changed()
    {:ok, palette}
  end

  # A module's blocks rendered without it while it was in the trash
  defp after_restore(%{__struct__: Brando.Content.Module} = module, _trashed, _user) do
    Brando.Content.render_entries_using_module(module)
    Brando.Content.Definitions.changed()
    {:ok, module}
  end

  defp after_restore(entry, _trashed, _user), do: {:ok, entry}

  # The source of synchronized translations brings back those trashed with
  # it (`trashed` is the source as it was in the trash), each as a restore of
  # its own: one refused leaves the group in the trash,
  # `{:error, {:translation, entry, reason}}`
  defp restore_translations(%{__struct__: schema} = restored, trashed, user) do
    schema
    |> Brando.Translations.trashed_with_source(trashed)
    |> Enum.reduce_while(:ok, fn translation, :ok ->
      with :ok <- authorize(user, :restore, translation),
           {:ok, _restored} <- restore_translation(user, translation) do
        {:cont, :ok}
      else
        {:error, reason} -> {:halt, {:error, {:translation, translation, reason}}}
      end
    end)
    |> case do
      :ok -> Brando.Translations.source_restored(restored)
      error -> error
    end
  end

  # A unique value it held before the trash (a page's address) taken
  # meanwhile: a refusal, which the caller rolls back with the group. A draft
  # is not given another, as a restore on its own gives it.
  defp restore_translation(user, translation) do
    restore_entry(user, translation, draft_address: :keep)
  rescue
    error in Ecto.ConstraintError -> {:error, {:taken, error.constraint}}
  end

  def change(:system, _, _), do: :ok

  def change(actor, action, changeset) do
    if Engine.enabled?() do
      with :ok <- Engine.authorize_change(actor_scope(actor), action, changeset),
           :ok <- values_only(action, changeset),
           :ok <- protect_credentials(actor, changeset),
           :ok <- protect_superuser_fields(actor, changeset) do
        protect_account(changeset)
      end
    else
      actor = fresh_role(actor)
      # A changeset built elsewhere may carry the target as it was: its stored role counts.
      changeset = with_stored_role(changeset)

      with :ok <- legacy_authorize(actor, action, changeset.data),
           :ok <- values_only(action, changeset),
           :ok <- legacy_profile(actor, changeset),
           :ok <- legacy_role_change(actor, changeset),
           :ok <- protect_credentials(actor, changeset),
           :ok <- protect_superuser_fields(actor, changeset) do
        legacy_protect_rank(actor, changeset)
      end
    end
  end

  def query(query, schema) do
    if Engine.enabled?() and current_scope() do
      action =
        case Process.get(@query_action_key) do
          {action, ^schema} -> action
          _ -> :read
        end

      if schema == Brando.Content.Identifier,
        do: identifiers(query),
        else: Engine.scope_query(current_scope(), action, query, schema)
    else
      query
    end
  end

  def with_query_action(action, schema, fun) do
    previous = Process.get(@query_action_key)
    Process.put(@query_action_key, {action, schema})

    try do
      fun.()
    after
      if previous, do: Process.put(@query_action_key, previous), else: Process.delete(@query_action_key)
    end
  end

  @doc """
  The process's authorization context: its scope and query action. A task
  does not inherit the process dictionary, and a query there with no scope is
  not narrowed at all: run the task's work in `with_captured/2`.
  `Brando.Tenant.capture_context/1` does both.
  """
  def capture, do: {current_scope(), Process.get(@query_action_key)}

  @doc "Runs `fun` in an authorization context taken with `capture/0`."
  def with_captured({scope, nil}, fun), do: with_scope(scope, fun)

  def with_captured({scope, {action, schema}}, fun),
    do: with_scope(scope, fn -> with_query_action(action, schema, fun) end)

  @doc "Applies read policies for the requested registered schemas (by default, all) before identifier pagination."
  def identifiers(query, schemas \\ :all) do
    scope_identifiers(query, &readable_identifiers(&1, schemas))
  end

  @doc """
  Names links in a translation in the authorized environment. Only links in
  rich text can hold arbitrary pasted ids and need the picker's read check.
  """
  def translation_identifiers(query, text_ids) do
    import Ecto.Query, only: [dynamic: 2]

    scope_identifiers(query, fn snapshot ->
      if text_ids == [],
        do: true,
        else: dynamic([i], i.id not in ^text_ids or ^readable_identifiers(snapshot, :all))
    end)
  end

  @doc "Whether a saved link still has a destination, even when its metadata is hidden."
  def identifier_exists?(id) do
    import Ecto.Query, only: [from: 2]

    identifier_presence(from(i in Brando.Content.Identifier, where: i.id == ^id)) == :present
  end

  @doc "Whether the authorized environment has an index with no documents at all."
  def search_index_empty?, do: identifier_presence(Brando.Search.Document) == :absent

  # Backend access lets an editor check existence without reading the source.
  # Without access to the environment neither presence nor absence is known.
  defp identifier_presence(query) do
    import Ecto.Query, only: [from: 2]

    with {query, snapshot} <- identifier_environment(query),
         true <- is_nil(snapshot) or Engine.can?(snapshot, :access, :backend) do
      if Repo.one(from(i in query, select: true, limit: 1)), do: :present, else: :absent
    else
      _ -> :unavailable
    end
  end

  defp scope_identifiers(query, filter) do
    import Ecto.Query, only: [where: 3]

    Engine.with_snapshots(fn ->
      case identifier_environment(query) do
        {query, nil} -> query
        {query, snapshot} -> where(query, [i], ^filter.(snapshot))
        # Even an empty query needs a known table when there is no tenant.
        :unavailable -> query |> identifier_prefix("public") |> where([i], false)
      end
    end)
  end

  defp identifier_environment(query) do
    if Engine.enabled?() and current_scope() do
      case Engine.snapshot(current_scope()) do
        %{reason: nil, scope: %{kind: kind, prefix: prefix}} = snapshot
        when kind == :standalone or (kind == :site and is_binary(prefix)) ->
          {identifier_prefix(query, prefix), snapshot}

        _ ->
          :unavailable
      end
    else
      {query, nil}
    end
  end

  # A sort can wrap a distinct query in a subquery or a named CTE. Follow
  # only the identifier's `from`, leaving other CTEs and source policies alone.
  defp identifier_prefix(query, prefix) do
    {query, _source} = prefix_identifier_source(query, prefix, %{})
    query
  end

  defp prefix_identifier_source(query, prefix, outer) do
    query = Ecto.Query.put_query_prefix(query, prefix)

    if query.with_ctes do
      prefix_identifier_ctes(query, prefix, outer)
    else
      prefix_identifier_from(query, prefix, outer)
    end
  end

  defp prefix_identifier_from(query, prefix, ctes) do
    case query.from.source do
      %Ecto.SubQuery{query: inner} ->
        {inner, source} = prefix_identifier_source(inner, prefix, ctes)
        query = put_in(query.from.prefix, nil)
        {put_in(query.from.source.query, inner), source}

      {name, _schema} when is_map_key(ctes, name) ->
        if ctes[name] == :cte and is_nil(query.from.prefix) do
          {query, name}
        else
          # Ecto ignores the query prefix for a CTE name. Qualify the
          # physical table even in standalone mode, where an unqualified
          # reference would select the CTE instead.
          {put_in(query.from.prefix, prefix || "public"), nil}
        end

      _ ->
        {put_in(query.from.prefix, nil), nil}
    end
  end

  # A CTE can read an earlier sibling or an enclosing query's CTE. Remember
  # the names visible to each definition, then follow only the identifier's path.
  defp prefix_identifier_ctes(%{with_ctes: with_ctes} = query, prefix, outer) do
    {definitions, visible} =
      Enum.reduce(with_ctes.queries, {[], outer}, fn {name, _, _} = cte, {acc, visible} ->
        next = Map.put(visible, name, :cte)
        scope = if with_ctes.recursive, do: next, else: Map.put_new(visible, name, :table)
        {[{cte, scope} | acc], next}
      end)

    {query, source} = prefix_identifier_from(query, prefix, visible)

    {queries, source} =
      Enum.reduce(definitions, {[], source}, fn
        {{name, opts, %Ecto.Query{} = cte}, scope}, {acc, name} ->
          {cte, next} = prefix_identifier_source(cte, prefix, scope)
          {[{name, opts, cte} | acc], next}

        {other, _scope}, {acc, next} ->
          {[other | acc], next}
      end)

    {put_in(query.with_ctes.queries, queries), source}
  end

  defp readable_identifiers(snapshot, schemas) do
    import Ecto.Query, only: [dynamic: 2, from: 2, subquery: 1]

    identifier_schemas(schemas)
    |> Enum.filter(&Engine.can?(snapshot, :read, &1))
    |> Enum.reduce(dynamic([identifier], false), fn schema, allowed ->
      ids = from(entry in Engine.scope(snapshot.scope, :read, schema), select: entry.id)
      dynamic([identifier], ^allowed or (identifier.schema == ^schema and identifier.entry_id in subquery(ids)))
    end)
  end

  defp identifier_schemas(:all), do: Catalog.schemas()

  defp identifier_schemas(schemas) do
    # Resolve names only for policy selection. The original query still casts
    # the supplied values and reports invalid names.
    requested =
      for value <- schemas, {:ok, schema} <- [Brando.Type.Module.cast(value)], into: MapSet.new(), do: schema

    Enum.filter(Catalog.schemas(), &MapSet.member?(requested, &1))
  end

  @doc """
  The `{schema, id}` entries among `entries` the current admin scope may read,
  as a `MapSet`: for naming an entry on a screen about something else. Decides
  by each entry's own schema, so an entry with no identifier row counts too.
  One query per schema, however many entries. Outside an admin scope, and
  without group authorization, all of them.

  A superuser keeps the entries of a schema this scope is merely not the place
  for, such as a user in a site scope, whose permissions have no site scope. A
  schema with a record read policy is held to it.

  `{schema, nil}`, a row of a table without an `:id` (`Brando.Content.Usage`), is
  read by those who may read all of the schema's.
  """
  def readable_entries(entries) do
    if Engine.enabled?() and current_scope() do
      Engine.with_snapshots(fn -> readable_in_scope(entries) end)
    else
      MapSet.new(entries)
    end
  end

  @doc "Whether the current admin scope may read this entry. See `readable_entries/1`."
  def readable_entry?(schema, id), do: MapSet.member?(readable_entries([{schema, id}]), {schema, id})

  defp readable_in_scope(entries) do
    entries
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.flat_map(fn {schema, ids} -> readable_of_schema(schema, Enum.uniq(ids)) end)
    |> MapSet.new()
  end

  defp readable_of_schema(schema, ids) do
    # A stored reference can outlive its Blueprint: nothing to read there.
    if Code.ensure_loaded?(schema) and function_exported?(schema, :__schema__, 1),
      do: readable_rows(schema, ids, out_of_scope_for_superuser?(Engine.snapshot(current_scope()), schema)),
      else: []
  end

  defp readable_rows(schema, [nil], every?) do
    if every? or (Engine.can?(current_scope(), :read, schema) and not Engine.record_policy?(schema)),
      do: [{schema, nil}],
      else: []
  end

  defp readable_rows(schema, ids, every?) do
    import Ecto.Query, only: [from: 2]

    query = if every?, do: schema, else: Engine.scope(current_scope(), :read, schema)

    from(entry in query, where: entry.id in ^ids, select: entry.id)
    |> Repo.all()
    |> Enum.map(&{schema, &1})
  end

  defp out_of_scope_for_superuser?(snapshot, schema) do
    snapshot.superuser? and is_nil(snapshot.reason) and not Engine.record_policy?(schema) and
      Engine.explain(snapshot, :read, schema).reason in [:wrong_scope, :unknown_permission]
  end

  def cache_options(args) do
    if Engine.enabled?() and current_scope(), do: Map.delete(args, :cache), else: args
  end

  @doc "Filters metadata queries through the parent resource's read policy."
  def subject_query(query, schema, id, action \\ :read) do
    if Engine.enabled?() and current_scope() do
      import Ecto.Query, only: [from: 2]
      schema = Brando.Authorization.Catalog.schema(schema)

      visible =
        schema && Repo.one(from(e in Engine.scope(current_scope(), action, schema), where: e.id == ^id, select: e.id))

      query = Ecto.Query.put_query_prefix(query, current_scope().prefix || "public")
      if visible, do: query, else: from(q in query, where: false)
    else
      query
    end
  end

  @doc "Checks a concrete record before a custom context operation."
  def authorize_record(:system, _, _, _), do: :ok

  def authorize_record(actor, action, schema, id) do
    if Engine.enabled?() do
      import Ecto.Query, only: [from: 2]
      scope = actor_scope(actor)

      with schema when not is_nil(schema) <- Brando.Authorization.Catalog.schema(schema),
           record when not is_nil(record) <- Repo.one(from(e in Engine.scope(scope, action, schema), where: e.id == ^id)),
           :ok <- Engine.authorize(scope, action, record),
           do: :ok,
           else: (_ -> {:error, :forbidden})
    else
      legacy_authorize(fresh_role(actor), action, schema)
    end
  end

  @doc """
  Checks `action` on the record `id` against the current admin scope.

  Returns `:ok` outside an admin scope, so public callers keep their existing behaviour.
  """
  def admin_record(action, schema, id) do
    if current_scope(), do: authorize_record(current_scope(), action, schema, id), else: :ok
  end

  def actor_scope(%Scope{} = scope), do: scope

  def actor_scope(%{id: id} = actor) do
    case current_scope() do
      %Scope{user_id: ^id} = scope -> scope
      _ -> Scope.current(actor)
    end
  end

  def actor_scope(actor), do: Scope.current(actor)

  defp protect_account(%{data: %{__struct__: Brando.Users.User, id: id}, changes: changes}) when not is_nil(id) do
    if Map.get(changes, :active) == false or Map.get(changes, :deleted_at), do: Groups.protect_account!(id)
    :ok
  end

  defp protect_account(_), do: :ok

  # The email is where a password reset link goes: changing another user's
  # takes the authority changing their password does, in both modes. An
  # invalid changeset is let through to show its own errors; it saves nothing.
  defp protect_credentials(actor, %{data: %User{id: id} = user, changes: changes, valid?: true})
       when not is_nil(id) do
    if (Map.has_key?(changes, :email) or Map.has_key?(changes, :password)) and
         not ProtectPassword.allowed?(actor, user),
       do: {:error, :forbidden},
       else: :ok
  end

  defp protect_credentials(_actor, _changeset), do: :ok

  # `update_values` fills in a global set's values; the rest of the set is
  # its definition, which takes `update`.
  defp values_only(:update_values, changeset),
    do: if(Brando.Content.VarGuard.values_only?(changeset), do: :ok, else: {:error, :forbidden})

  defp values_only(_action, _changeset), do: :ok

  # A superuser's field set in the change (a copy carries it as data, not as
  # a change). Read with `superuser?/1`, the rule module code follows.
  defp protect_superuser_fields(actor, %Ecto.Changeset{data: data, changes: changes}) do
    if Enum.any?(Catalog.superuser_only_fields(data), &Map.has_key?(changes, &1)) and not superuser?(actor),
      do: {:error, :forbidden},
      else: :ok
  end

  defp protect_superuser_fields(_actor, _changeset), do: :ok

  # The roles' meaning in legacy mode: code is a superuser's, a `:user`
  # account edits nothing, and an account is removed by its role or above. An
  # actor given by id has its stored role. One with no role (nil, as for a
  # scheduled publication whose user is gone) writes all but code, as before,
  # and removes no account. Group mode's `Engine` decides by grants, and keeps
  # the Superuser group's members to superusers.
  defp legacy_authorize(:system, _action, _subject), do: :ok

  defp legacy_authorize(actor, action, subject) do
    role = legacy_role(actor)

    cond do
      Catalog.superuser_only?(action, subject) and role != :superuser ->
        {:error, :forbidden}

      role == :user and not user_may?(actor, action, subject) ->
        {:error, :forbidden}

      action in [:delete, :restore] and not legacy_may_remove?(actor, subject) ->
        {:error, :forbidden}

      true ->
        :ok
    end
  end

  defp user_may?(actor, action, subject), do: action in [:read, :export] or own_profile?(actor, action, subject)

  # The schema itself stands for "some user": `change/3` checks the record.
  defp own_profile?(_actor, :update, User), do: true
  defp own_profile?(actor, :update, %User{id: id}), do: not is_nil(id) and id == user_id(actor)
  defp own_profile?(_actor, _action, _subject), do: false

  defp legacy_profile(actor, %{data: %User{}, changes: changes}) do
    if legacy_role(actor) == :user and not Enum.all?(Map.keys(changes), &(&1 in @profile_fields)),
      do: {:error, :forbidden},
      else: :ok
  end

  defp legacy_profile(_actor, _changeset), do: :ok

  # `Brando.Trait.ProtectRole` checks a changeset built by the schema; this
  # checks one built any other way, against the role read afresh.
  defp legacy_role_change(actor, %{data: %User{} = user, changes: %{role: new_role}, valid?: true})
       when not is_nil(new_role) do
    if ProtectRole.allowed?(%{role: legacy_role(actor)}, user, new_role), do: :ok, else: {:error, :forbidden}
  end

  defp legacy_role_change(_actor, _changeset), do: :ok

  # Deactivating, deleting and their reversal: `legacy_may_remove?/2` on the
  # account's stored role, which `change/3` puts in the changeset's data.
  defp legacy_protect_rank(actor, %{data: %User{id: id} = user, changes: changes}) when not is_nil(id) do
    if (Map.has_key?(changes, :active) or Map.has_key?(changes, :deleted_at)) and not legacy_may_remove?(actor, user),
      do: {:error, :forbidden},
      else: :ok
  end

  defp legacy_protect_rank(_actor, _changeset), do: :ok

  # Whether `actor` may deactivate, delete or bring back `user`: an account at
  # or below its own role, itself included. One with no role removes nobody.
  defp legacy_may_remove?(actor, %User{} = user) do
    case rank(legacy_role(actor)) do
      nil -> false
      actor_rank -> actor_rank >= rank(user.role || :user)
    end
  end

  defp legacy_may_remove?(_actor, _subject), do: true

  defp rank(role), do: Enum.find_index(Ecto.Enum.values(User, :role), &(&1 == role))

  # Only checked, never saved: the caller writes its own changeset.
  defp with_stored_role(%{data: %User{id: id} = user} = changeset) when is_integer(id),
    do: %{changeset | data: %{user | role: stored_role(id) || user.role}}

  defp with_stored_role(changeset), do: changeset

  defp legacy_role(%Scope{user_id: id}) when is_integer(id), do: stored_role(id)
  defp legacy_role(%{role: role}), do: role
  defp legacy_role(%{id: id}) when is_integer(id), do: stored_role(id)
  defp legacy_role(_), do: nil

  @doc """
  `actor` with the role stored now. An admin view holds the user it mounted
  with, and the role may have changed since: a check that decides anything in
  legacy mode reads it here. Anything but a stored user comes back as it is.
  """
  def fresh_role(%User{id: id} = user) when is_integer(id), do: %{user | role: stored_role(id) || user.role}
  def fresh_role(actor), do: actor

  defp stored_role(id) do
    import Ecto.Query, only: [from: 2]
    Repo.one(from(u in User, where: u.id == ^id, select: u.role), prefix: "public")
  end

  defp user_id(%Scope{user_id: id}), do: id
  defp user_id(%{id: id}), do: id
  defp user_id(_), do: nil
end
