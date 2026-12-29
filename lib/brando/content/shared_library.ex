defmodule Brando.Content.SharedLibrary do
  @moduledoc """
  Resolves Brando's shared module, container, and palette library.

  Shared entries live in `public`. Site-specific entries and overrides live in
  the active environment schema. Blocks carry an explicit origin so an integer
  ID collision between schemas can never change which entry is selected.
  """

  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization.Boundary
  alias Brando.Content.Block
  alias Brando.Content.Blocks
  alias Brando.Content.Container
  alias Brando.Content.Module
  alias Brando.Content.Palette
  alias Brando.Content.SharedLibrary.Cache
  alias Brando.Content.SiteEnabledContainer
  alias Brando.Content.SiteEnabledModule
  alias Brando.Content.SiteEnabledPalette
  alias Brando.Repo
  alias Brando.Sites.Site
  alias Brando.Tenant
  alias Brando.Tenant.Registry
  alias Ecto.Changeset

  @public_opts [prefix: "public"]
  @kinds [:module, :container, :palette]

  # A function, not a module attribute. `Ref.preloads/0` resolved inside an
  # attribute is a compile-time call into a Blueprint schema, which puts this
  # module inside Blueprint's compile-connected component — see issue #2737. The
  # map is small and built per lookup; the lookups are not hot.
  defp definitions do
    %{
      module: %{
        schema: Module,
        access_schema: SiteEnabledModule,
        access_field: :module_id,
        block_field: :module_id,
        block_origin_field: :module_origin,
        source_field: :source_module_id,
        preloads: [:vars, refs: Brando.Content.Ref.preloads()]
      },
      container: %{
        schema: Container,
        access_schema: SiteEnabledContainer,
        access_field: :container_id,
        block_field: :container_id,
        block_origin_field: :container_origin,
        source_field: :source_container_id,
        preloads: []
      },
      palette: %{
        schema: Palette,
        access_schema: SiteEnabledPalette,
        access_field: :palette_id,
        block_field: :palette_id,
        block_origin_field: :palette_origin,
        source_field: :source_palette_id,
        preloads: []
      }
    }
  end

  @doc "Returns the public IDs enabled for `site` and `kind`."
  def enabled_ids(%Site{id: site_id}, kind) when kind in @kinds do
    case Cache.get(site_id, kind) do
      %MapSet{} = ids -> ids
      nil -> Cache.fill(site_id, kind, fn -> load_enabled_ids(site_id, kind) end)
    end
  end

  @doc """
  Atomically replaces one site's allowlist for a library kind, on behalf of
  `user`, who needs `update` on the shared library.
  """
  def set_enabled(%Site{} = site, kind, ids, user \\ :system) when kind in @kinds and is_list(ids) do
    with :ok <- authorize_shared(user), do: do_set_enabled(site, kind, ids)
  end

  defp do_set_enabled(site, kind, ids) do
    definition = definition(kind)
    ids = ids |> Enum.map(&normalize_id!/1) |> Enum.uniq() |> Enum.sort()

    with :ok <- validate_shared_ids(definition.schema, ids),
         {:ok, _result} <- replace_access_rows(site.id, definition, ids) do
      # Dropped rather than replaced, as two changes here may finish in either
      # order: the next read loads the one committed last. Inside a
      # transaction, once it commits, so a read before then is not kept.
      Repo.after_commit({Cache, site.id, kind}, fn -> Cache.invalidate(site.id, kind) end)
      Brando.CacheSync.broadcast(Cache, {site.id, kind})
      if kind == :palette, do: rebuild_palettes_css(site)
      :ok
    end
  end

  @doc """
  Drops every site's cached allowlists on every node, for allowlist rows
  written outside `set_enabled/4` (a seed, a data migration, SQL): a site
  and kind at a time, as `set_enabled/4` does, on this node once the
  transaction around the caller has committed (at once outside one), and
  on the others through `Brando.CacheSync`. The next read loads them again.
  """
  @spec forget_allowlists() :: :ok
  def forget_allowlists do
    for site <- Registry.list_sites(), kind <- @kinds do
      Repo.after_commit({Cache, site.id, kind}, fn -> Cache.invalidate(site.id, kind) end)
      Brando.CacheSync.broadcast_gathered(Cache, {site.id, kind})
    end

    :ok
  end

  # The site's palette CSS holds the shared palettes enabled for it
  # (`Brando.Cache.Palettes`, which reads the allowlist again): rebuilt in
  # each of its environments once the transaction commits.
  defp rebuild_palettes_css(site) do
    for environment <- Registry.list_environments(site) do
      Tenant.with_prefix(Tenant.prefix(site, environment), fn -> Brando.Cache.rebuild_after_commit(:palettes) end)
    end
  end

  def enable(%Site{} = site, kind, id, user \\ :system) when kind in @kinds do
    ids = [normalize_id!(id) | MapSet.to_list(enabled_ids(site, kind))]
    set_enabled(site, kind, ids, user)
  end

  def disable(%Site{} = site, kind, id, user \\ :system) when kind in @kinds do
    id = normalize_id!(id)
    ids = site |> enabled_ids(kind) |> MapSet.delete(id) |> MapSet.to_list()
    set_enabled(site, kind, ids, user)
  end

  def enabled?(%Site{} = site, kind, id) when kind in @kinds do
    MapSet.member?(enabled_ids(site, kind), normalize_id!(id))
  end

  @doc "Lists every non-deleted public entry in a shared library."
  def list_shared(kind) when kind in @kinds do
    definition = definition(kind)

    definition.schema
    |> active_query()
    |> Repo.all(@public_opts)
    |> Repo.preload(definition.preloads, @public_opts)
    |> Enum.map(&mark_entry(&1, :shared, false))
  end

  @doc "Gets one public shared-library entry with its editing associations preloaded."
  def get_shared(kind, id) when kind in @kinds do
    kind
    |> get_public(normalize_id!(id))
    |> mark_entry_or_nil(:shared, false)
  end

  @doc "Creates a versioned entry directly in the public shared library."
  def create_shared(kind, attrs, user \\ :system) when kind in @kinds and is_map(attrs) do
    with :ok <- authorize_shared(user, kind), do: do_create_shared(kind, attrs, user)
  end

  defp do_create_shared(kind, attrs, user) do
    definition = definition(kind)
    schema = definition.schema

    schema
    |> struct()
    |> schema.changeset(attrs, user)
    |> Repo.insert(@public_opts)
  end

  @doc "Lists site-local entries plus only the shared entries enabled for new content."
  def list_available(kind, %Site{} = site, prefix) when kind in @kinds do
    list_effective(kind, prefix, enabled_ids(site, kind))
  end

  @doc """
  Lists all effective entries required to render existing content.

  Disabled shared entries stay in this result so blocks created before access
  was revoked continue to render; the picker uses `list_available/3` instead.
  """
  def list_for_rendering(kind, %Site{} = site, prefix) when kind in @kinds do
    list_rendered(kind, prefix, enabled_ids(site, kind))
  end

  @doc """
  `list_for_rendering/3` for the current site and environment, or the local
  entries outside a site. With `cached_allowlist: false` it reads the site's
  allowlist from the database rather than this node's cache: for a cache
  built from it, whose rebuild may run before the allowlist is forgotten,
  on this node or on one that hears of both changes at once.
  """
  def list_for_current_tenant(kind, opts \\ []) when kind in @kinds do
    opts = Keyword.validate!(opts, cached_allowlist: true)

    with prefix when is_binary(prefix) <- Tenant.current_prefix(),
         site_key when is_binary(site_key) <- Tenant.current_site_key(),
         %Site{} = site <- Registry.get_site_by_key(site_key) do
      enabled = if opts[:cached_allowlist], do: enabled_ids(site, kind), else: MapSet.new(load_enabled_ids(site.id, kind))
      list_rendered(kind, prefix, enabled)
    else
      _no_tenant -> list_local(kind, nil)
    end
  end

  @doc """
  Resolves an origin-qualified reference. Shared reads allow disabled IDs
  by default for backwards-compatible rendering; pass `require_enabled: true`
  for new-content workflows.
  """
  def get(kind, id, origin, %Site{} = site, prefix, opts \\ []) when kind in @kinds do
    id = normalize_id!(id)

    case normalize_origin(origin) do
      :local -> get_local(kind, id, prefix)
      :shared -> get_shared(kind, id, site, prefix, opts)
    end
  end

  @doc """
  Resolves a reference without an origin, tenant first: the local record, or
  else the shared one if it is enabled for `site`.
  """
  def get(kind, id, %Site{} = site, prefix) when kind in @kinds do
    id = normalize_id!(id)
    get_local(kind, id, prefix) || get_shared(kind, id, site, prefix, require_enabled: true)
  end

  def get_for_current_tenant(kind, id, origin \\ :local) when kind in @kinds do
    with prefix when is_binary(prefix) <- Tenant.current_prefix(),
         site_key when is_binary(site_key) <- Tenant.current_site_key(),
         %Site{} = site <- Registry.get_site_by_key(site_key) do
      get(kind, id, origin, site, prefix)
    else
      _no_tenant -> get_local(kind, normalize_id!(id), nil)
    end
  end

  @doc """
  The shared entries `ids` as `get_for_current_tenant/3` gives each in the current
  environment, by id: its override there, else the library's. The rows alone,
  without what they are preloaded with, in two queries however many ids.
  """
  @spec shared_for_current_tenant(atom(), [integer()]) :: %{optional(integer()) => struct()}
  def shared_for_current_tenant(kind, ids) when kind in @kinds do
    %{schema: schema, source_field: source} = definition(kind)
    overrides = from(entry in active_query(schema), where: field(entry, ^source) in ^ids)
    overrides = Map.new(Repo.all(overrides, prefix: Tenant.current_prefix()), &{Map.fetch!(&1, source), &1})
    shared = Map.new(Repo.all(from(entry in schema, where: entry.id in ^ids), @public_opts), &{&1.id, &1})

    for id <- ids, entry = effective(overrides[id], shared[id]), into: %{}, do: {id, entry}
  end

  @doc """
  Copies a shared entry into the tenant schema as an override. The site's
  override in the trash comes back instead, with its edits, restored as the
  trash restores it: `user` needs what a restore needs too.
  """
  def customize(kind, id, %Site{} = site, prefix, user \\ :system) when kind in @kinds do
    with :ok <- authorize_local(kind, site, prefix, user), do: do_customize(kind, id, site, prefix, user)
  end

  defp do_customize(kind, id, site, prefix, user) do
    id = normalize_id!(id)

    if enabled?(site, kind, id),
      do: Repo.transaction(fn -> customize_locked(kind, id, site, prefix, user) end),
      else: {:error, :not_enabled}
  end

  # The override row, live or trashed, is locked as it is read: a purge of
  # the trash waits, or has removed it
  defp customize_locked(kind, id, site, prefix, user) do
    lock_entry(kind, id, prefix)

    case get_override(kind, id, prefix, lock: true, trashed: true) do
      %{deleted_at: nil} = override ->
        override

      %{} = trashed ->
        trashed |> restore_override(site, prefix, user) |> customized(kind, prefix)

      nil ->
        case get_public(kind, id) do
          nil -> Repo.rollback(:not_found)
          shared -> kind |> create_override(shared, prefix, user) |> customized(kind, prefix)
        end
    end
  end

  defp customized({:ok, override}, kind, prefix) do
    if kind == :palette, do: Tenant.with_prefix(prefix, fn -> Brando.Cache.rebuild_after_commit(:palettes) end)
    Brando.Content.Definitions.changed(prefix)
    preload_one(override, definition(kind).preloads, prefix: prefix)
  end

  defp customized({:error, reason}, _kind, _prefix), do: Repo.rollback(reason)

  # Its entries render with it again, their block values as they are
  # (`Boundary.restore/2`)
  defp restore_override(trashed, site, prefix, user),
    do: Tenant.with_prefix(prefix, fn -> Boundary.restore(target_actor(site, prefix, user), trashed) end)

  @doc "Deletes a tenant override; origin-qualified blocks immediately use shared again."
  def reset(kind, id, %Site{} = site, prefix, user \\ :system) when kind in @kinds do
    with :ok <- authorize_local(kind, site, prefix, user), do: do_reset(kind, id, prefix)
  end

  defp do_reset(kind, id, prefix) do
    id = normalize_id!(id)

    result =
      Repo.transaction(fn ->
        lock_entry(kind, id, prefix)

        with %{} = override <- get_override(kind, id, prefix, lock: true),
             {:ok, _deleted} <- delete_override(override, prefix) do
          override_changed(prefix, kind, id)
        else
          nil -> Repo.rollback(:not_customized)
          {:error, changeset} -> Repo.rollback(changeset)
        end
      end)

    result_to_ok(result)
  end

  @doc "Destructively replaces an override with the current shared version."
  def accept_update(kind, id, %Site{} = site, prefix, user \\ :system) when kind in @kinds do
    with :ok <- authorize_local(kind, site, prefix, user), do: do_accept_update(kind, id, prefix, user)
  end

  defp do_accept_update(kind, id, prefix, user) do
    id = normalize_id!(id)

    Repo.transaction(fn ->
      lock_entry(kind, id, prefix)

      with override when not is_nil(override) <- get_override(kind, id, prefix, lock: true),
           shared when not is_nil(shared) <- get_public(kind, id),
           {:ok, _deleted} <- delete_override(override, prefix),
           {:ok, replacement} <- create_override(kind, shared, prefix, user, override.uid) do
        override_changed(prefix, kind, id)
        replacement
      else
        nil -> Repo.rollback(:not_found)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  # A container's or palette's has a form of its own, with unsaved work
  defp delete_override(override, prefix),
    do: Tenant.with_prefix(prefix, fn -> override |> Brando.Drafts.delete_with_drafts() |> Repo.delete() end)

  @doc "Acknowledges the current shared version without replacing local changes."
  def dismiss_update(kind, id, %Site{} = site, prefix, user \\ :system) when kind in @kinds do
    with :ok <- authorize_local(kind, site, prefix, user), do: do_dismiss_update(kind, id, prefix)
  end

  defp do_dismiss_update(kind, id, prefix) do
    with override when not is_nil(override) <- get_override(kind, normalize_id!(id), prefix),
         shared when not is_nil(shared) <- get_public(kind, normalize_id!(id)) do
      override
      |> Changeset.change(acknowledged_version: shared.version)
      |> Repo.update(prefix: prefix)
    else
      nil -> {:error, :not_found}
    end
  end

  @doc "Updates a public library entry and bumps its meaningful version."
  def update_shared(kind, id, attrs_or_changeset, user \\ :system)

  def update_shared(kind, id, attrs_or_changeset, user) when kind in @kinds do
    with :ok <- authorize_shared(user, kind), do: do_update_shared(kind, id, attrs_or_changeset, user)
  end

  defp do_update_shared(kind, id, %Changeset{} = changeset, _user) do
    id = normalize_id!(id)

    if changeset.data.id == id and changeset.data.__struct__ == definition(kind).schema and
         changeset.data.__meta__.prefix in [nil, "public"] do
      changeset
      |> Changeset.put_change(:version, (changeset.data.version || 1) + 1)
      |> Changeset.validate_required([:version_note])
      |> Repo.update(@public_opts)
      |> after_shared_update(kind)
    else
      {:error, :invalid_shared_changeset}
    end
  end

  defp do_update_shared(kind, id, attrs, user) when is_map(attrs) do
    definition = definition(kind)
    schema = definition.schema

    case get_public(kind, normalize_id!(id)) do
      nil ->
        {:error, :not_found}

      shared ->
        attrs =
          attrs
          |> Map.put(version_key(attrs), (shared.version || 1) + 1)
          |> Map.delete(opposite_version_key(attrs))

        result =
          shared
          |> schema.changeset(attrs, user)
          |> Changeset.validate_required([:version_note])
          |> Repo.update(@public_opts)

        after_shared_update(result, kind)
    end
  end

  @doc "Returns enabled and overridden sites for impact analysis."
  def usage(kind, id) when kind in @kinds do
    id = normalize_id!(id)

    Registry.list_sites()
    |> Enum.map(&usage_for_site(&1, kind, id))
    |> Enum.reject(&(!&1.enabled and &1.overridden_environments == [] and &1.referenced_environments == []))
  end

  @doc "Returns field-level changes between a tenant override and its current shared source."
  def diff(kind, id, %Site{}, prefix) when kind in @kinds do
    id = normalize_id!(id)

    with override when not is_nil(override) <- get_override(kind, id, prefix),
         shared when not is_nil(shared) <- get_public(kind, id) do
      definition = definition(kind)

      fields =
        definition.schema.__schema__(:fields) --
          [
            :id,
            :inserted_at,
            :updated_at,
            :deleted_at,
            :version,
            :version_note,
            :source_version,
            :acknowledged_version,
            definition.source_field
          ]

      {:ok,
       fields
       |> Enum.reduce(%{}, fn field, changes ->
         shared_value = Map.get(shared, field)
         override_value = Map.get(override, field)

         if shared_value == override_value do
           changes
         else
           Map.put(changes, field, %{shared: shared_value, override: override_value})
         end
       end)}
    else
      nil -> {:error, :not_found}
    end
  end

  @doc "Prevents deleting a shared entry while any site can still use it."
  def delete_shared(kind, id, user \\ :system) when kind in @kinds do
    with :ok <- authorize_shared(user, kind), do: do_delete_shared(kind, id)
  end

  defp do_delete_shared(kind, id) do
    id = normalize_id!(id)

    case usage(kind, id) do
      [] ->
        case get_public(kind, id) do
          nil -> {:error, :not_found}
          entry -> Repo.delete(entry, @public_opts)
        end

      usages ->
        {:error, {:shared_item_in_use, usages}}
    end
  end

  defp authorize_shared(actor, kind \\ :palette) do
    actor = Boundary.current_scope() || actor
    scope = if actor == :system, do: :system, else: Boundary.actor_scope(actor)

    with :ok <- Boundary.authorize(scope, :update, :shared_library),
         do: authorize_code(actor, kind)
  end

  # A shared module or container is code every site it reaches compiles:
  # writing one takes a superuser, whatever the shared-library grant.
  defp authorize_code(actor, kind) when kind in [:module, :container],
    do: if(Boundary.superuser?(actor), do: :ok, else: {:error, :forbidden})

  defp authorize_code(_actor, _kind), do: :ok

  defp authorize_local(kind, site, prefix, actor) do
    scope = Boundary.current_scope()

    cond do
      # A module or container override is code: in legacy mode, a superuser's
      # (`Brando.Authorization.Boundary`).
      not Brando.Authorization.enabled?() ->
        authorize_code(actor, kind)

      is_nil(scope) and actor == :system ->
        :ok

      other_site_scope?(scope, site, prefix) ->
        {:error, :forbidden}

      true ->
        authorize_target_site(kind, site, prefix, scope, actor)
    end
  end

  defp other_site_scope?(scope, site, prefix),
    do: scope && scope.kind == :site && (scope.site_id != site.id or scope.prefix != prefix)

  defp authorize_target_site(kind, site, prefix, scope, actor) do
    case target_scope(site, prefix, scope, actor) do
      nil -> {:error, :forbidden}
      target_scope -> Boundary.authorize(target_scope, :update, definition(kind).schema)
    end
  end

  # The actor's scope in the environment `prefix` of `site`, or nil when it
  # resolves to another
  defp target_scope(site, prefix, scope, actor) do
    actor = if scope, do: %{id: scope.user_id}, else: actor
    target_scope = Tenant.with_prefix(prefix, fn -> Brando.Authorization.Scope.current(actor) end)
    if target_scope.site_id == site.id, do: target_scope
  end

  # Whom a write `authorize_local/4` let through acts as in the environment
  defp target_actor(site, prefix, actor) do
    scope = Boundary.current_scope()

    cond do
      not Brando.Authorization.enabled?() -> actor
      is_nil(scope) and actor == :system -> :system
      true -> target_scope(site, prefix, scope, actor)
    end
  end

  def reference(value) when is_binary(value) do
    case String.split(value, ":", parts: 2) do
      [origin, id] when origin in ["local", "shared"] ->
        {normalize_origin(origin), normalize_id!(id)}

      [id] ->
        {:local, normalize_id!(id)}
    end
  end

  def reference(id) when is_integer(id), do: {:local, id}
  def reference({origin, id}), do: {normalize_origin(origin), normalize_id!(id)}
  def encode_reference(origin, id), do: "#{normalize_origin(origin)}:#{normalize_id!(id)}"

  defp list_rendered(kind, prefix, enabled),
    do: list_effective(kind, prefix, rendered_ids(kind, prefix, enabled, []))

  defp rendered_ids(kind, prefix, enabled, opts),
    do: MapSet.union(enabled, referenced_shared_ids(kind, prefix, opts))

  @doc """
  The physical rows behind this site's effective templates, by prefix.
  The doctor reads the templates and refs separately, without preloading
  unrelated associations that may still be awaiting their migrations.
  """
  def rendering_sources(kind, site_id, prefix, opts) when kind in [:module, :container] do
    definition = definition(kind)
    enabled = MapSet.new(load_enabled_ids(site_id, kind, opts))
    ids = rendered_ids(kind, prefix, enabled, opts) |> MapSet.to_list()

    query = active_query(definition.schema)
    fields = [:id, definition.source_field]
    locals = Repo.all(from(t in query, select: struct(t, ^fields)), [prefix: prefix] ++ opts)
    shared = Repo.all(from(t in query, where: t.id in ^ids, select: struct(t, [:id])), @public_opts ++ opts)

    kind
    |> effective_entries(locals, shared)
    |> Enum.group_by(& &1.__meta__.prefix, &(&1.override_id || &1.id))
  end

  defp list_effective(kind, prefix, shared_ids) do
    locals = list_local(kind, prefix)
    shared = kind |> list_shared() |> maybe_filter_ids(shared_ids)
    effective_entries(kind, locals, shared)
  end

  defp effective_entries(kind, locals, shared) do
    definition = definition(kind)
    {site_specific, overrides} = Enum.split_with(locals, &is_nil(Map.get(&1, definition.source_field)))
    overrides_by_source = Map.new(overrides, &{Map.fetch!(&1, definition.source_field), &1})

    shared =
      Enum.map(shared, fn entry ->
        case overrides_by_source[entry.id] do
          nil -> mark_entry(entry, :shared, false)
          override -> effective_override(override, entry)
        end
      end)

    Enum.map(site_specific, &mark_entry(&1, :local, false)) ++ shared
  end

  defp list_local(kind, prefix) do
    definition = definition(kind)
    opts = if is_binary(prefix), do: [prefix: prefix], else: []

    definition.schema
    |> active_query()
    |> Repo.all(opts)
    |> Repo.preload(definition.preloads, opts)
  end

  defp get_local(kind, id, prefix) do
    definition = definition(kind)
    opts = if is_binary(prefix), do: [prefix: prefix], else: []

    definition.schema
    |> Repo.get(id, opts)
    |> preload_one(definition.preloads, opts)
    |> mark_entry_or_nil(:local, false)
  end

  defp get_shared(kind, id, site, prefix, opts) do
    if Keyword.get(opts, :require_enabled, false) and not enabled?(site, kind, id) do
      nil
    else
      effective(get_override(kind, id, prefix), get_public(kind, id))
    end
  end

  defp effective(nil, nil), do: nil
  defp effective(nil, shared), do: mark_entry(shared, :shared, false)
  defp effective(override, nil), do: mark_entry(override, :shared, false)
  defp effective(override, shared), do: effective_override(override, shared)

  # `lock: true` holds the row until the transaction ends. `trashed: true`
  # finds one in the trash too: the index on the source field holds one row
  # for a library entry, trashed or not.
  defp get_override(kind, source_id, prefix, opts \\ []) do
    definition = definition(kind)
    query_opts = [prefix: prefix]

    query =
      from(entry in definition.schema,
        where: field(entry, ^definition.source_field) == ^source_id,
        limit: 1
      )

    query = if opts[:trashed], do: query, else: from(entry in query, where: is_nil(entry.deleted_at))

    query = if opts[:lock], do: from(entry in query, lock: "FOR UPDATE"), else: query

    query
    |> Repo.one(query_opts)
    |> preload_one(definition.preloads, query_opts)
  end

  # Customize, Reset and Accept of one library entry in one environment, one
  # at a time, until the transaction ends: each reads the override the one
  # before it left. A row lock would not do: Accept replaces the row, and
  # Customize may find none to lock.
  defp lock_entry(kind, id, prefix) do
    Ecto.Adapters.SQL.query!(Repo.repo(), "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      "brando.shared_library.#{prefix}.#{kind}.#{id}"
    ])
  end

  defp get_public(kind, id) do
    definition = definition(kind)

    definition.schema
    |> Repo.get(id, @public_opts)
    |> preload_one(definition.preloads, @public_opts)
  end

  defp shared_reference_exists?(kind, id, prefix) do
    definition = definition(kind)

    query =
      from block in Block,
        where:
          field(block, ^definition.block_field) == ^id and
            field(block, ^definition.block_origin_field) == :shared,
        select: 1,
        limit: 1

    not is_nil(Repo.one(query, prefix: prefix))
  end

  defp referenced_shared_ids(kind, prefix, opts) do
    definition = definition(kind)

    from(block in Block,
      where:
        field(block, ^definition.block_origin_field) == :shared and
          not is_nil(field(block, ^definition.block_field)),
      select: field(block, ^definition.block_field),
      distinct: true
    )
    |> Repo.all([prefix: prefix] ++ opts)
    |> MapSet.new()
  end

  defp rerender_shared(kind, id) do
    Enum.each(Registry.list_sites(), &rerender_site(&1, kind, id))
  end

  defp rerender_site(site, kind, id) do
    Enum.each(site.environments, &rerender_environment(site, &1, kind, id))
  end

  defp rerender_environment(site, environment, kind, id) do
    prefix = Tenant.prefix(site, environment)
    rerender_prefix(prefix, kind, id)

    if kind == :palette and (enabled?(site, :palette, id) or shared_reference_exists?(:palette, id, prefix)),
      do: Tenant.with_prefix(prefix, fn -> Brando.Cache.rebuild_after_commit(:palettes) end)
  end

  defp rerender_prefix(prefix, kind, id), do: Tenant.with_prefix(prefix, fn -> rerender_kind(kind, id) end)

  # An override replaced or removed in the environment `prefix`, inside the
  # transaction that does it: the blocks using it sync with the entry they
  # use now and their entries render in the same transaction, so a change
  # that commits has its renders queued. The palette CSS and an open Release
  # changes screen follow once it commits.
  defp override_changed(prefix, kind, id) do
    rerender_prefix(prefix, kind, id)
    if kind == :palette, do: Tenant.with_prefix(prefix, fn -> Brando.Cache.rebuild_after_commit(:palettes) end)
    Brando.Content.Definitions.changed(prefix)
  end

  defp rerender_kind(:module, id), do: Blocks.render_entries_with_module_id(id, :shared)
  defp rerender_kind(:container, id), do: Blocks.render_entries_with_container_id(id, :shared)
  defp rerender_kind(:palette, id), do: Blocks.render_entries_with_palette_id(id, :shared)

  defp usage_for_site(site, kind, id) do
    {overridden, referenced} =
      Enum.reduce(site.environments, {[], []}, &collect_environment_usage(&1, &2, site, kind, id))

    %{
      site: site,
      enabled: enabled?(site, kind, id),
      overridden_environments: Enum.reverse(overridden),
      referenced_environments: Enum.reverse(referenced)
    }
  end

  defp collect_environment_usage(environment, {overridden, referenced}, site, kind, id) do
    prefix = Tenant.prefix(site, environment)

    {
      prepend_if(overridden, environment.key, get_override(kind, id, prefix)),
      prepend_if(referenced, environment.key, shared_reference_exists?(kind, id, prefix))
    }
  end

  defp prepend_if(values, value, present) when present not in [false, nil], do: [value | values]
  defp prepend_if(values, _value, _missing), do: values

  defp after_shared_update({:ok, updated} = result, kind) do
    rerender_shared(kind, updated.id)
    result
  end

  defp after_shared_update(result, _kind), do: result

  # A module override keeps the library module's uid. A palette's or
  # container's has its own (the one it replaces, when it takes an update):
  # brando_245 derives the library's uid from its namespace and key or name,
  # as it does a local row's, so the library's may be a local row's here.
  # The source field relates it to the library entry.
  defp create_override(kind, shared, prefix, user, uid \\ nil) do
    definition = definition(kind)
    schema = definition.schema

    attrs =
      shared
      |> copy_fields(definition)
      |> own_uid(kind, uid)
      |> Map.put(definition.source_field, shared.id)
      |> Map.put(:source_version, shared.version || 1)
      |> Map.put(:acknowledged_version, shared.version || 1)
      |> Map.put(:version, 1)
      |> put_copy_associations(kind, shared)

    struct(schema)
    |> schema.changeset(attrs, user)
    |> Changeset.unique_constraint(definition.source_field)
    |> Repo.insert(prefix: prefix)
  end

  defp copy_fields(shared, definition) do
    excluded =
      [
        :id,
        :inserted_at,
        :updated_at,
        :deleted_at,
        :version,
        :version_note,
        :source_version,
        :acknowledged_version,
        definition.source_field
      ]

    shared
    |> Map.from_struct()
    |> Map.take(definition.schema.__schema__(:fields))
    |> Map.drop(excluded)
  end

  defp own_uid(attrs, :module, _uid), do: attrs
  defp own_uid(attrs, _kind, uid), do: Map.put(attrs, :uid, uid)

  defp put_copy_associations(attrs, :module, shared) do
    attrs
    |> Map.put(:vars, Enum.map(loaded_list(shared.vars), &copy_assoc(&1, [:module_id])))
    |> Map.put(:refs, Enum.map(loaded_list(shared.refs), &copy_assoc(&1, [:module_id])))
  end

  defp put_copy_associations(attrs, :palette, shared),
    do: Map.put(attrs, :colors, Enum.map(shared.colors || [], &Brando.Utils.map_from_struct/1))

  defp put_copy_associations(attrs, _kind, _shared), do: attrs

  defp copy_assoc(entry, owner_fields) do
    entry
    |> Map.from_struct()
    |> Map.take(entry.__struct__.__schema__(:fields))
    |> Map.drop(
      [:id, :inserted_at, :updated_at, :edited_at, :content_modified_at, :deleted_at, :creator_id, :updated_by_id] ++
        owner_fields
    )
    |> Brando.Utils.map_from_struct()
  end

  defp effective_override(override, shared) do
    shared_version = shared.version || 1

    update_available =
      (override.source_version || 0) < shared_version and
        (override.acknowledged_version || 0) < shared_version

    override
    |> Map.put(:id, shared.id)
    |> Map.put(:override_id, override.id)
    |> mark_entry(:shared, update_available)
  end

  defp mark_entry(entry, origin, update_available) do
    entry
    |> Map.put(:library_origin, origin)
    |> Map.put(:update_available, update_available)
  end

  defp mark_entry_or_nil(nil, _origin, _update_available), do: nil
  defp mark_entry_or_nil(entry, origin, update_available), do: mark_entry(entry, origin, update_available)

  defp active_query(schema), do: from(entry in schema, where: is_nil(entry.deleted_at))

  defp maybe_filter_ids(entries, %MapSet{} = ids), do: Enum.filter(entries, &MapSet.member?(ids, &1.id))

  defp validate_shared_ids(_schema, []), do: :ok

  defp validate_shared_ids(schema, ids) do
    found =
      from(entry in schema, where: entry.id in ^ids and is_nil(entry.deleted_at), select: entry.id)
      |> Repo.all(@public_opts)
      |> MapSet.new()

    missing = Enum.reject(ids, &MapSet.member?(found, &1))
    if missing == [], do: :ok, else: {:error, {:shared_items_not_found, missing}}
  end

  defp replace_access_rows(site_id, definition, ids) do
    Repo.transaction(fn ->
      from(access in definition.access_schema, where: access.site_id == ^site_id)
      |> Repo.delete_all(@public_opts)

      now = DateTime.utc_now()

      rows =
        Enum.map(ids, fn id ->
          %{definition.access_field => id, site_id: site_id, inserted_at: now, updated_at: now}
        end)

      Repo.insert_all(definition.access_schema, rows, @public_opts)
    end)
  end

  defp load_enabled_ids(site_id, kind, opts \\ []) do
    definition = definition(kind)

    from(access in definition.access_schema,
      where: access.site_id == ^site_id,
      select: field(access, ^definition.access_field)
    )
    |> Repo.all(@public_opts ++ opts)
  end

  defp preload_one(nil, _preloads, _opts), do: nil
  defp preload_one(entry, [], _opts), do: entry
  defp preload_one(entry, preloads, opts), do: Repo.preload(entry, preloads, opts)

  defp loaded_list(%Ecto.Association.NotLoaded{}), do: []
  defp loaded_list(nil), do: []
  defp loaded_list(list), do: list

  defp result_to_ok({:ok, _entry}), do: :ok
  defp result_to_ok({:error, _changeset} = error), do: error

  defp definition(kind), do: Map.fetch!(definitions(), kind)

  defp normalize_origin(origin) when origin in [:local, "local", nil], do: :local
  defp normalize_origin(origin) when origin in [:shared, "shared"], do: :shared
  defp normalize_origin(origin), do: raise(ArgumentError, "invalid library origin: #{inspect(origin)}")

  defp normalize_id!(id) when is_integer(id) and id > 0, do: id

  defp normalize_id!(id) when is_binary(id) do
    case Integer.parse(id) do
      {parsed, ""} when parsed > 0 -> parsed
      _ -> raise ArgumentError, "invalid shared library id: #{inspect(id)}"
    end
  end

  defp normalize_id!(id), do: raise(ArgumentError, "invalid shared library id: #{inspect(id)}")

  defp version_key(attrs) do
    if Enum.all?(Map.keys(attrs), &is_binary/1), do: "version", else: :version
  end

  defp opposite_version_key(attrs) do
    if Enum.all?(Map.keys(attrs), &is_binary/1), do: :version, else: "version"
  end
end
