defmodule Brando.Content do
  @moduledoc """
  Interface to Villain HTML editor.

  ### Available variables when rendering

  For module and container templates. What editors write in refs and vars is
  text: Liquid in it is printed, not run.

    - `{{ entry.<key> }}`
    Gets `<key>` from currently rendering entry. So if we are rendering a `%Page{}` and we
    want the `meta_description` we can do `{{ entry.meta_description }}`. Text prints escaped,
    rich-text fields sanitized (`Brando.Villain.TemplateView`).

    - `{{ links.<key> }}`
    Gets `<key>` from list of links in the Identity configuration.

    - `{{ globals.<category_key>.<key> }}`
    Gets `<key>` from `<category_key>` in list of globals in the Identity configuration.

    - `{{ forloop.index }}`
    Only available inside for loops or modules with `multi` set to true. Returns the current index
    of the for loop, starting at `1`

    - `{{ forloop.index0 }}`
    Only available inside for loops or modules with `multi` set to true. Returns the current index
    of the for loop, starting at `0`

    - `{{ forloop.count }}`
    Only available inside for loops or modules with `multi` set to true. Returns the total amount
    of entries in the for loop

  """
  use Brando.Query
  use Gettext, backend: Brando.Gettext
  import Ecto.Query

  alias Brando.Authorization.Boundary
  alias Brando.Content.Block
  alias Brando.Content.Blocks, as: ContentBlocks
  alias Brando.Content.Container
  alias Brando.Content.Identifier
  alias Brando.Content.Module
  alias Brando.Content.ModuleSet
  alias Brando.Content.ModuleSetModule
  alias Brando.Content.Palette
  alias Brando.Content.Ref
  alias Brando.Content.TableTemplate
  alias Brando.Content.Template
  alias Brando.Content.Var
  alias Brando.Repo

  query :list, Block, do: fn query -> from(q in query) end

  filters Block do
    fn
      {:name, name}, query ->
        from(q in query, where: ilike(q.name, ^"%#{name}%"))

      {:class, class}, query ->
        from(q in query, where: ilike(q.class, ^"%#{class}%"))

      {:module_id, module_id}, query ->
        from(q in query, where: q.module_id == ^module_id)

      {:ids, ids}, query ->
        from(q in query, where: q.id in ^ids)
    end
  end

  query(:list, Module, do: fn query -> from(q in query) end)

  filters Module do
    fn
      {:name, name}, query ->
        from(q in query,
          where: jsonb_contains_any_value_ilike(q.name, "%#{name}%")
        )

      {:class, class}, query ->
        from(q in query, where: ilike(q.class, ^"%#{class}%"))

      {:code, code}, query ->
        from(q in query, where: ilike(q.code, ^"%#{code}%"))

      {:ids, ids}, query ->
        from(q in query, where: q.id in ^ids)

      {:parent_id, nil}, query ->
        from(q in query, where: is_nil(q.parent_id))

      {:parent_id, parent_id}, query ->
        from(q in query, where: q.parent_id == ^parent_id)

      {:namespace, namespace}, query ->
        filter_by_namespace(query, namespace)

      {:datasource, datasource}, query ->
        from(q in query, where: q.datasource == ^datasource)

      {:datasource_module, datasource_module}, query ->
        from(q in query, where: q.datasource_module == ^datasource_module)

      {:datasource_type, datasource_type}, query ->
        from(q in query, where: q.datasource_type == ^datasource_type)

      {:datasource_query, datasource_query}, query ->
        from(q in query, where: q.datasource_query == ^datasource_query)
    end
  end

  query(:single, Module,
    do: fn query ->
      from(q in query,
        preload: [:vars, refs: [:image, :video, gallery: [gallery_objects: [:image, video: [:thumbnail]]]]]
      )
    end
  )

  matches Module do
    fn
      {:id, id}, query ->
        from(t in query, where: t.id == ^id)

      {:name, name}, query ->
        from(t in query,
          where: t.name == ^name
        )

      {:namespace, namespace}, query ->
        from(t in query,
          where: t.namespace == ^namespace
        )
    end
  end

  # Open forms are told once the module is committed: one rolled back with
  # the caller's transaction is never announced. What a release would change
  # is worked out again (`Brando.Content.Definitions.ReleaseStatus`).
  mutation :create, Module do
    fn entry ->
      Brando.Repo.after_commit(fn ->
        Phoenix.PubSub.broadcast(Brando.pubsub(), "brando:modules", {entry, [:module, :created]})
      end)

      Brando.Content.Definitions.changed()

      {:ok, entry}
    end
  end

  mutation :update, Module do
    fn entry ->
      {id, origin} = rendered_reference(entry.id, entry.source_module_id)
      ContentBlocks.render_entries_with_module_id(id, origin)

      Brando.Repo.after_commit(fn ->
        Phoenix.PubSub.broadcast(Brando.pubsub(), "brando:modules", {entry, [:module, :updated]})
      end)

      Brando.Content.Definitions.changed()

      {:ok, entry}
    end
  end

  # Its blocks render as not found (`Brando.Villain.Parser`), or, for a
  # site's override, as the library module
  mutation :delete, Module do
    fn entry ->
      render_entries_using_module(entry)
      Brando.Content.Definitions.changed()
      {:ok, entry}
    end
  end

  @doc """
  Queues the renders of the entries whose blocks use `module`, leaving the
  blocks as they are: for a module put in the trash or restored from it.
  """
  def render_entries_using_module(module) do
    {id, origin} = rendered_reference(module.id, module.source_module_id)
    ContentBlocks.render_entries_with_module_id_as_is(id, origin)
  end

  @doc """
  The entries whose blocks use `module`, as `{schema, id}`: those
  `render_entries_using_module/1` renders. Entries in the trash are left out.
  """
  def list_entries_using_module(module) do
    {id, origin} = rendered_reference(module.id, module.source_module_id)

    for {schema, ids} <- ContentBlocks.list_entry_ids_using_module(id, origin), id <- ids, do: {schema, id}
  end

  @doc """
  Refuses to put a module in the trash while entries outside the trash have
  blocks using it, which would render as not found:
  `{:error, :module_in_use}`. A site's override goes: its blocks render as
  the library module, as after a Reset.

  Run it in the delete's transaction: it locks the module first, so a save
  or restore that brings the module into use
  (`Brando.Content.Blocks.guard_added_modules/1`) either commits before the
  check sees its blocks, or waits and finds the module in the trash.
  """
  def guard_delete(Module, %Module{source_module_id: nil} = module) do
    Repo.one!(from(m in Module, where: m.id == ^module.id, lock: "FOR UPDATE", select: m.id))
    if list_entries_using_module(module) == [], do: :ok, else: {:error, :module_in_use}
  end

  def guard_delete(_schema, _entry), do: :ok

  @doc """
  Refuses to restore `entry` from the trash while it holds a block of a
  module in the trash: `{:error, {:module_in_trash, %{module: name}}}`. A
  page counts the fragments its restore brings back with it
  (`Brando.Pages.restore_fragments/2`). Run it in the restore's transaction,
  as `Brando.Content.Blocks.guard_restored_modules/1` says.
  """
  def guard_restore(%{__struct__: Brando.Pages.Page} = page),
    do: ContentBlocks.guard_restored_modules([page | Brando.Pages.list_fragments_trashed_with(page)])

  def guard_restore(entry), do: ContentBlocks.guard_restored_modules([entry])

  @doc """
  The editor's text for `{:error, {:module_in_trash, refusal}}`, from an
  entry save (`Brando.Content.Blocks.guard_added_modules/1`) or a restore
  (`guard_restore/1`).
  """
  def module_in_trash_message(%{module: name, block: place}) do
    gettext(
      "Not saved: %{block} uses the module “%{module}”, which is in the trash. Remove the block, or restore the module from the trash, and save again.",
      block: block_place(place),
      module: translated_name(name)
    )
  end

  def module_in_trash_message(%{module: name}) do
    gettext("Not restored: it holds blocks of the module “%{module}”, which is in the trash. Restore the module first.",
      module: translated_name(name)
    )
  end

  @doc """
  The editor's text for `{:error, {:module_in_trash, refusal}}` from a
  revision restore (`:revision`) or a duplicate (`:duplicate`), where
  nothing was edited that could be saved again
  (`Brando.Content.Blocks.guard_written_modules/2`).
  """
  def module_in_trash_message(%{module: name, block: place}, :revision) do
    gettext(
      "Not restored: %{block} of the revision uses the module “%{module}”, which is in the trash. Restore the module from the trash first.",
      block: block_place(place),
      module: translated_name(name)
    )
  end

  def module_in_trash_message(%{module: name, block: place}, :duplicate) do
    gettext(
      "Not duplicated: %{block} uses the module “%{module}”, which is in the trash. Restore the module from the trash, or remove the block, first.",
      block: block_place(place),
      module: translated_name(name)
    )
  end

  @doc """
  How the editor finds a block a refusal names (`module_in_trash_message/1`):
  by its description, or by its place among the entry's blocks.
  """
  def block_place({:described, description}), do: "“#{description}”"
  def block_place({:root, position}), do: gettext("block %{number}", number: position)
  def block_place({:inside, place}), do: gettext("a block inside %{block}", block: block_place(place))

  defp translated_name(name), do: Brando.Type.I18nString.localized(name) || ""

  @doc """
  Duplicates the module `id` as a new module: a new lineage at v1, as an
  exported module is (`prepare_modules_for_export/2`), with its own `uid`
  and without the original's version history or shared-library link. Its
  class gets a `-copy` suffix (numbered when taken), its name `_dupl`. The
  copy takes copies of the module's references, variables and child modules,
  and joins the module sets the original is in.
  """
  def duplicate_module(id, user, override_opts \\ []) do
    Brando.Repo.transaction(fn ->
      with {:ok, copy} <-
             Brando.Query.Mutations.duplicate(__MODULE__, Module, "module", id,
               user: user,
               duplicate_opts: module_duplicate_opts(),
               override_opts: override_opts
             ),
           {:ok, copy} <- point_media_drop_at_copied_child(copy, id),
           :ok <- copy_module_set_memberships(id, copy.id) do
        copy
      else
        {:error, reason} -> Brando.Repo.rollback(reason)
      end
    end)
  end

  defp module_duplicate_opts do
    [
      change_fields: [
        uid: &__MODULE__.duplicate_module_uid/2,
        class: &__MODULE__.duplicate_module_class/2,
        version: 1,
        name: &__MODULE__.duplicate_module_name/2,
        vars: &__MODULE__.duplicate_vars/2,
        refs: &__MODULE__.duplicate_refs/2,
        children: &__MODULE__.duplicate_children/2
      ],
      delete_fields: [:version_note, :source_module_id, :source_version, :acknowledged_version]
    ]
  end

  def duplicate_module_uid(_entry, _uid), do: Brando.Utils.generate_uid()

  @doc false
  # A copy is a definition of its own (`Brando.Content.Definition`)
  def duplicate_uid(_entry, _uid), do: Brando.Utils.generate_uid()

  @doc """
  The class of a duplicated module: `<class>-copy`, numbered when another
  module has it. A class is used in the module's template, so it stays one
  CSS class name.
  """
  def duplicate_module_class(_entry, nil), do: nil

  def duplicate_module_class(_entry, class) do
    base = "#{class}-copy"
    taken = MapSet.new(Brando.Repo.all(from(m in Module, where: like(m.class, ^"#{base}%"), select: m.class)))

    1
    |> Stream.iterate(&(&1 + 1))
    |> Stream.map(&if(&1 == 1, do: base, else: "#{base}-#{&1}"))
    |> Enum.find(&(not MapSet.member?(taken, &1)))
  end

  @doc """
  The child (entry) modules of a duplicated multi module, as new modules of
  the copy, with copies of their own references and variables.
  """
  def duplicate_children(entry, _children) do
    children_query = from(c in Module, where: is_nil(c.deleted_at), order_by: [asc: c.sequence, asc: c.id])

    entry
    |> Brando.Repo.preload([children: {children_query, [:vars, :refs]}], force: true)
    |> Map.get(:children)
    |> Enum.map(fn child ->
      child
      |> Map.merge(%{
        id: nil,
        parent_id: nil,
        uid: Brando.Utils.generate_uid(),
        version: 1,
        version_note: nil,
        source_module_id: nil,
        source_version: nil,
        acknowledged_version: nil,
        inserted_at: nil,
        updated_at: nil,
        vars: duplicate_vars(child, nil),
        refs: duplicate_refs(child, nil)
      })
      |> put_in([Access.key(:__meta__), Access.key(:state)], :built)
    end)
  end

  # The copy's children are copies with new UIDs (`duplicate_children/2`,
  # in the original's order): its `media_drop` names the copy of the child
  # the original's names.
  defp point_media_drop_at_copied_child(%{media_drop_child: nil} = copy, _original_id), do: {:ok, copy}

  defp point_media_drop_at_copied_child(copy, original_id) do
    children_query = from(c in Module, where: is_nil(c.deleted_at), order_by: [asc: c.sequence, asc: c.id])
    original = Repo.one!(from(m in Module, where: m.id == ^original_id, preload: [children: ^children_query]))
    copy = Repo.preload(copy, [children: children_query], force: true)

    copy
    |> Ecto.Changeset.change(media_drop_child: copied_child_uid(copy.media_drop_child, original.children, copy.children))
    |> Repo.update()
  end

  defp copied_child_uid(uid, originals, copies) do
    originals
    |> Enum.map(& &1.uid)
    |> Enum.zip(Enum.map(copies, & &1.uid))
    |> Map.new()
    |> Map.get(uid)
  end

  # The copy joins every module set the original is in, last in each
  defp copy_module_set_memberships(original_id, copy_id) do
    memberships = from(msm in ModuleSetModule, where: msm.module_id == ^original_id) |> Repo.all()

    Enum.each(memberships, fn %{module_set_id: set_id} ->
      last =
        from(msm in ModuleSetModule, where: msm.module_set_id == ^set_id, select: max(msm.sequence))
        |> Repo.one()

      Repo.insert!(%ModuleSetModule{module_set_id: set_id, module_id: copy_id, sequence: (last || 0) + 1})
    end)
  end

  def duplicate_module_name(entry, _) do
    Map.new(entry.name, fn {k, v} -> {k, "#{v}_dupl"} end)
  end

  def duplicate_vars(entry, _) do
    entry
    |> Brando.Repo.preload(:vars)
    |> Map.get(:vars)
    |> ContentBlocks.remove_pk_from_vars()
    |> Enum.map(&put_in(&1, [Access.key(:__meta__), Access.key(:state)], :built))
  end

  def duplicate_refs(entry, _) do
    entry
    |> Brando.Repo.preload(:refs)
    |> Map.get(:refs)
    |> ContentBlocks.remove_pk_from_refs()
    |> Enum.map(&Map.put(&1, :uid, Brando.Utils.generate_uid()))
    |> Enum.map(&put_in(&1, [Access.key(:__meta__), Access.key(:state)], :built))
  end

  @doc """
  Find module with `id` in `modules`
  """
  def find_module(modules, id, origin \\ :local) do
    modules
    |> Enum.find(&(&1.id == id and library_origin(&1) == normalize_library_origin(origin)))
    |> case do
      nil -> {:error, {:module, :not_found, id}}
      mod -> {:ok, mod}
    end
  end

  @doc """
  Find container with `id` in `containers`
  """
  def find_container(containers, id, origin \\ :local) do
    containers
    |> Enum.find(&(&1.id == id and library_origin(&1) == normalize_library_origin(origin)))
    |> case do
      nil -> {:error, {:container, :not_found, id}}
      mod -> {:ok, mod}
    end
  end

  # A function, not a module attribute: `Ref.preloads/0` resolved into an
  # attribute is a compile-time call into a Blueprint schema, which is one of the
  # edges holding Blueprint's compile-connected cycle together. See issue #2737.
  defp module_cache_opts do
    %{
      cache: {:ttl, :infinite},
      preload: [{:vars, {Var, [asc: :sequence, asc: :id]}}, refs: Brando.Content.Ref.preloads()]
    }
  end

  @container_cache_opts %{
    cache: {:ttl, :infinite},
    preload: [:palette]
  }

  @doc """
  Fetch a single module by ID, respecting the current shared-library origin.
  """
  def fetch_module(id, origin \\ :local)

  def fetch_module(id, origin) do
    if Brando.Tenant.enabled?() do
      Brando.Content.SharedLibrary.get_for_current_tenant(:module, id, origin)
    else
      Brando.Villain.RenderSourceQuery.get_module(id, module_cache_opts())
    end
  end

  @doc """
  Fetch a single container by ID from the cached container list.
  """
  def fetch_container(id, origin \\ :local)

  def fetch_container(id, origin) do
    if Brando.Tenant.enabled?() do
      Brando.Content.SharedLibrary.get_for_current_tenant(:container, id, origin)
    else
      {:ok, containers} = list_containers(@container_cache_opts)
      Enum.find(containers, &(&1.id == id))
    end
  end

  ## Vars
  ##

  mutation :create, Var

  ## Module Sets
  ##

  query(:list, ModuleSet, do: fn query -> from(q in query) end)

  filters ModuleSet do
    fn
      {:title, title}, query ->
        from(q in query, where: ilike(q.title, ^"%#{title}%"))
    end
  end

  query(:single, ModuleSet, do: fn query -> from(q in query) end)

  matches ModuleSet do
    fn
      {:id, id}, query ->
        from(t in query, where: t.id == ^id)

      {:title, title}, query ->
        from(t in query,
          where: t.title == ^title
        )

      {:filter_modules, %{parent_id: nil}}, query ->
        from t in query,
          join: msm in assoc(t, :module_set_modules),
          join: m in assoc(msm, :module),
          where: is_nil(m.parent_id)

      {:filter_modules, %{parent_id: parent_id}}, query ->
        from t in query,
          join: msm in assoc(t, :module_set_modules),
          join: m in assoc(msm, :module),
          where: m.parent_id == ^parent_id
    end
  end

  mutation :create, ModuleSet
  mutation :update, ModuleSet
  mutation :delete, ModuleSet
  mutation :duplicate, {ModuleSet, change_fields: [:title]}

  ## Palettes
  ##

  query(:list, Palette, do: fn query -> from(q in query) end)

  filters Palette do
    fn
      {:name, name}, query ->
        from(q in query, where: ilike(q.name, ^"%#{name}%"))

      {:key, key}, query ->
        from(q in query, where: ilike(q.key, ^"%#{key}%"))

      {:color, color}, query ->
        from(q in query, where: jsonb_contains(q, :colors, [%{hex_value: color}]))

      {:namespace, namespace}, query ->
        namespace =
          (String.contains?(namespace, ",") && String.split(namespace, ",")) || namespace

        case namespace do
          "all" ->
            query

          namespace_list when is_list(namespace_list) ->
            from(t in query, where: t.namespace in ^namespace_list)

          _ ->
            from(t in query, where: t.namespace == ^namespace)
        end
    end
  end

  query(:single, Palette, do: fn query -> from(q in query) end)

  matches Palette do
    fn
      {:id, id}, query ->
        from(t in query, where: t.id == ^id)

      {:key, key}, query ->
        from(t in query,
          where: t.key == ^key
        )

      {:namespace, namespace}, query ->
        from(t in query,
          where: t.namespace == ^namespace
        )
    end
  end

  # Palettes and containers are definitions too: what a release would change
  # is worked out again (`Brando.Content.Definitions.ReleaseStatus`)
  mutation :create, Palette do
    fn entry ->
      Brando.Content.Definitions.changed()
      Brando.Cache.Palettes.update({:ok, entry})
    end
  end

  mutation :update, Palette do
    fn palette ->
      render_entries_using_palette(palette)
      Brando.Content.Definitions.changed()
      Brando.Cache.Palettes.update({:ok, palette})
    end
  end

  # Palettes are soft-deleted: `Brando.Cache.entry_changed/1` puts one
  # restored from the trash back
  mutation :delete, Palette do
    fn entry ->
      Brando.Content.Definitions.changed()
      Brando.Cache.Palettes.update({:ok, entry})
    end
  end

  mutation :duplicate,
           {Palette, change_fields: [:name, key: &__MODULE__.duplicate_palette_key/2, uid: &__MODULE__.duplicate_uid/2]} do
    fn entry -> Brando.Cache.Palettes.update({:ok, entry}) end
  end

  # A key names CSS (`Palette.css_name?/1`): " (copy)" would not be one. A
  # key taken in the namespace gets a number, so two copies' sections differ.
  def duplicate_palette_key(_palette, nil), do: nil
  def duplicate_palette_key(palette, key), do: free_palette_key(palette.namespace, "#{key}-copy", 1)

  defp free_palette_key(namespace, base, n) do
    candidate = if n == 1, do: base, else: "#{base}-#{n}"
    query = from(p in Palette, where: p.key == ^candidate)
    query = if namespace, do: where(query, [p], p.namespace == ^namespace), else: where(query, [p], is_nil(p.namespace))

    if Brando.Repo.aggregate(query, :count) > 0, do: free_palette_key(namespace, base, n + 1), else: candidate
  end

  @doc """
  Find palette with `id` in `palettes`
  """
  def find_palette(palettes, id, origin \\ :local) do
    palettes
    |> Enum.find(&(&1.id == id and library_origin(&1) == normalize_library_origin(origin)))
    |> case do
      nil -> {:error, {:palette, :not_found, id}}
      palette -> {:ok, palette}
    end
  end

  # "all" skips the filter; a comma-separated value matches any of its namespaces.
  defp filter_by_namespace(query, namespace) do
    query =
      from(t in query,
        order_by: [asc: t.sequence, asc: t.id, desc: t.updated_at]
      )

    namespace =
      (String.contains?(namespace, ",") && String.split(namespace, ",")) || namespace

    case namespace do
      "all" ->
        query

      namespace_list when is_list(namespace_list) ->
        from(t in query, where: t.namespace in ^namespace_list)

      _ ->
        from(t in query, where: t.namespace == ^namespace)
    end
  end

  defp library_origin(entry), do: Map.get(entry, :library_origin) || :local
  defp normalize_library_origin(origin) when origin in [:shared, "shared"], do: :shared
  defp normalize_library_origin(_origin), do: :local

  @doc """
  Get color from palette by key

  ## Example

      iex> get_color(palette, "fg")
      "#ef00aa"

  """
  def get_color(%Palette{} = palette, color_key, fallback \\ "") do
    case Enum.find(palette.colors, &(&1.key == color_key)) do
      nil -> fallback
      color -> color.hex_value
    end
  end

  ## Templates
  ##

  query(:list, Template, do: fn query -> from(q in query) end)

  filters Template do
    fn
      {:name, name}, query ->
        from(q in query, where: ilike(q.name, ^"%#{name}%"))

      {:namespace, namespace}, query ->
        filter_by_namespace(query, namespace)
    end
  end

  query(:single, Template, do: fn query -> from(q in query) end)

  matches Template do
    fn
      {:id, id}, query ->
        from(t in query, where: t.id == ^id)

      {:namespace, namespace}, query ->
        from(t in query,
          where: t.namespace == ^namespace
        )
    end
  end

  mutation :create, Template
  mutation :update, Template
  mutation :delete, Template
  mutation :duplicate, {Template, change_fields: [:name]}

  ## Table Templates
  ##

  query(:list, TableTemplate, do: fn query -> from(q in query) end)

  filters TableTemplate do
    fn
      {:name, name}, query ->
        from(q in query, where: ilike(q.name, ^"%#{name}%"))
    end
  end

  query(:single, TableTemplate, do: fn query -> from(q in query) end)

  matches TableTemplate do
    fn
      {:id, id}, query ->
        from(t in query, where: t.id == ^id)

      {:name, name}, query ->
        from(t in query,
          where: t.name == ^name
        )
    end
  end

  # Table templates are definitions too: what a release would change is
  # worked out again (`Brando.Content.Definitions.ReleaseStatus`)
  mutation :create, TableTemplate do
    fn entry ->
      Brando.Content.Definitions.changed()
      {:ok, entry}
    end
  end

  mutation :update, TableTemplate do
    fn entry ->
      Brando.Content.Definitions.changed()
      {:ok, entry}
    end
  end

  mutation :delete, TableTemplate do
    fn entry ->
      Brando.Content.Definitions.changed()
      {:ok, entry}
    end
  end

  mutation :duplicate, {TableTemplate, change_fields: [:name]}

  ## Containers
  ##

  query(:list, Container, do: fn query -> from(q in query) end)

  filters Container do
    fn
      {:name, name}, query ->
        from(q in query, where: ilike(q.name, ^"%#{name}%"))
    end
  end

  query(:single, Container, do: fn query -> from(q in query) end)

  matches Container do
    fn
      {:id, id}, query ->
        from(t in query, where: t.id == ^id)

      {:name, name}, query ->
        from(t in query,
          where: t.name == ^name
        )
    end
  end

  mutation :create, Container do
    fn entry ->
      Brando.Content.Definitions.changed()
      {:ok, entry}
    end
  end

  mutation :update, Container do
    fn entry ->
      render_entries_using_container(entry)
      Brando.Content.Definitions.changed()
      {:ok, entry}
    end
  end

  # Its blocks render as sections of their own (`Brando.Villain.Parser`)
  mutation :delete, Container do
    fn entry ->
      render_entries_using_container(entry)
      Brando.Content.Definitions.changed()
      {:ok, entry}
    end
  end

  @doc "Queues the renders of the entries whose blocks use `container`."
  def render_entries_using_container(container) do
    {id, origin} = rendered_reference(container.id, container.source_container_id)
    ContentBlocks.render_entries_with_container_id(id, origin)
  end

  @doc "Queues the renders of the entries whose blocks use `palette`, after clearing the cached containers holding it."
  def render_entries_using_palette(palette) do
    Brando.Cache.Query.evict_schema(Container)
    {id, origin} = rendered_reference(palette.id, palette.source_palette_id)
    ContentBlocks.render_entries_with_palette_id(id, origin)
  end

  mutation :duplicate, {Container, change_fields: [:name, uid: &__MODULE__.duplicate_uid/2]}

  filters Identifier do
    fn
      {:ids, ids}, query ->
        from(q in query, where: q.id in ^ids)
    end
  end

  def list_identifiers do
    query =
      from(t in Brando.Content.Identifier,
        order_by: [asc: t.schema, asc: t.entry_id]
      )

    {:ok, query |> Brando.Authorization.Boundary.identifiers() |> Brando.Repo.all()}
  end

  def list_identifiers(schema, list_opts) when is_atom(schema) do
    query = from(t in Identifier, where: t.schema == ^schema)
    list_identifiers(query, [schema], list_opts)
  end

  def list_identifiers(schemas, list_opts) when is_list(schemas) do
    query = from(t in Identifier, where: t.schema in ^schemas)
    list_identifiers(query, schemas, list_opts)
  end

  defp list_identifiers(query, schemas, list_opts) do
    scoped = Boundary.identifiers(query, schemas)
    reduced = Brando.Query.run_list_query_reducer(Brando.Query, list_opts, scoped, Identifier)
    ordered = from(t in reduced, order_by: [asc: t.schema, asc: t.language, asc: t.title])

    # A custom sort can replace the query. Check again with current permissions.
    {:ok, ordered |> Boundary.identifiers(schemas) |> Repo.all()}
  end

  def list_identifiers(args) when is_map(args) do
    module = Brando.Content.Identifier
    initial_query = from(t in module)
    source = module.__schema__(:source)

    Brando.Query.handle_list_query(
      __MODULE__,
      {:list, source, args},
      scope_identifier_order(args),
      initial_query,
      module
    )
  end

  def list_identifiers(ids) when is_list(ids) do
    query =
      from(t in Brando.Content.Identifier,
        where: t.id in ^ids,
        order_by: fragment("array_position(?, ?)", ^ids, t.id)
      )

    {:ok, query |> Brando.Authorization.Boundary.identifiers() |> Brando.Repo.all()}
  end

  # As for the pickers, a custom order can replace the scoped query. Apply
  # the policies again before the list query counts or pages its results.
  defp scope_identifier_order(%{order: order} = args) when is_function(order, 1),
    do: %{args | order: fn query -> Boundary.identifiers(order.(query)) end}

  defp scope_identifier_order(args), do: args

  def list_identifiers_for(entries) when is_list(entries) do
    ids_and_schemas =
      entries
      |> Enum.with_index()
      |> Enum.map(&%{id: elem(&1, 0).id, schema: elem(&1, 0).__struct__, sequence: elem(&1, 1)})

    query =
      from(x in Brando.Content.Identifier,
        inner_join:
          j in fragment(
            "SELECT distinct * from jsonb_to_recordset(?) AS j(id int,schema text,sequence int)",
            ^ids_and_schemas
          ),
        on: x.entry_id == j.id and x.schema == j.schema,
        order_by: [asc: j.sequence]
      )

    identifiers = Brando.Repo.all(query)
    {:ok, identifiers}
  end

  def get_entries_from_identifiers(identifiers, preloads_or_opts \\ %{})

  def get_entries_from_identifiers(identifiers, preloads) when is_list(preloads) do
    IO.warn(
      "get_entries_from_identifiers(identifiers, preloads) is deprecated, " <>
        "use get_entries_from_identifiers(identifiers, %{preload: preloads}) instead"
    )

    get_entries_from_identifiers(identifiers, %{preload: preloads})
  end

  def get_entries_from_identifiers(identifiers, query_opts) do
    entry_blueprint =
      identifiers
      |> Enum.with_index()
      |> Enum.map(&{elem(&1, 0).schema, elem(&1, 0).entry_id, elem(&1, 1)})

    grouped_entries = Enum.group_by(entry_blueprint, &elem(&1, 0))

    # build some queries
    unsorted_entries =
      for {schema, entry_blueprints} <- grouped_entries do
        schema_ids = Enum.map(entry_blueprints, &elem(&1, 1))

        base_query =
          from(t in schema,
            where: t.id in ^schema_ids,
            order_by: fragment("array_position(?, ?)", ^schema_ids, t.id)
          )

        {:ok, entries} =
          Brando.Query.handle_list_query(
            __MODULE__,
            {:list, schema, query_opts},
            query_opts,
            base_query,
            schema
          )

        entries
      end

    flattened_unsorted_entries = List.flatten(unsorted_entries)

    sorted_entries =
      Enum.map(entry_blueprint, fn {schema, id, _} ->
        Enum.find(flattened_unsorted_entries, fn entry ->
          entry.id == id && schema == entry.__struct__
        end)
      end)

    {:ok, sorted_entries}
  end

  def has_identifier(module) do
    if module.__has_identifier__() do
      {:ok, :has_identifier}
    else
      {:error, :no_identifier}
    end
  rescue
    UndefinedFunctionError -> {:error, :no_identifier}
  end

  def persist_identifier(module) do
    if module.__persist_identifier__() do
      {:ok, :persist_identifier}
    else
      {:error, :ignore_identifier}
    end
  rescue
    UndefinedFunctionError -> {:error, :no_identifier}
  end

  def delete_identifier(module, entry) do
    with {:ok, :has_identifier} <- has_identifier(module),
         {:ok, :persist_identifier} <- persist_identifier(module),
         {:ok, identifier} <- get_identifier(module, entry) do
      delete_identifier(identifier)
    else
      _ -> {:ok, false}
    end
  end

  def delete_identifier(identifier) do
    # The delete clears `identifier_id` on vars that link to it, so ask first
    linked_from_globals? = Brando.Sites.globals_link_to?(identifier.id)
    linking_block_ids = ContentBlocks.list_block_ids_using_identifier(identifier.id)

    result =
      identifier
      |> Brando.Repo.delete()
      |> Brando.Cache.Query.evict()

    if match?({:ok, _}, result) do
      # Cached link globals hold the identifier
      if linked_from_globals?, do: Brando.Sites.refresh_globals()

      # Entries whose blocks linked to it render again without the link (a
      # card loaded with `get_entry` goes); no cascade finds them once the
      # link is cleared
      linking_block_ids
      |> ContentBlocks.reject_blocks_belonging_to_entry(nil)
      |> ContentBlocks.enqueue_entry_map_for_render()
    end

    result
  end

  def create_identifier(Brando.Images.Image, _entry), do: {:ok, false}

  def create_identifier(module, entry) do
    with {:ok, :has_identifier} <- has_identifier(module),
         {:ok, :persist_identifier} <- persist_identifier(module),
         false <- soft_deleted(entry) do
      new_identifier = render_identifier(module, entry)
      changeset = Ecto.Changeset.change(new_identifier)

      insert_opts = [
        on_conflict: {:replace_all_except, [:id]},
        conflict_target: [:entry_id, :schema],
        returning: true
      ]

      changeset
      |> Brando.Repo.insert(insert_opts)
      |> Brando.Cache.Query.evict()
    else
      _ ->
        {:ok, false}
    end
  end

  defp soft_deleted(%{deleted_at: deleted_at}) when not is_nil(deleted_at), do: true
  defp soft_deleted(_), do: false

  @doc """
  Renders the identifier of `module`'s `entry` with the associations it reads
  loaded (`preload_identifier/2`), passing `opts` to `__identifier__/2`. The
  entry the caller holds is not changed.
  """
  def render_identifier(module, entry, opts \\ []),
    do: module.__identifier__(preload_identifier(module, entry), opts)

  @doc """
  `entries`, an entry of `module` or a list of them, with the associations
  their identifier and its URL read (`__identifier_preloads__/0` and
  `__absolute_url_preloads__/0`) loaded where they live, as the form does:
  one query per association for the whole list, and none when neither reads
  an association. One already loaded is kept: a save that moves a
  `belongs_to` unloads it.

  A list holds entries of one schema from one tenant: it is loaded with the
  first entry's prefix, as Ecto's preload does.
  """
  def preload_identifier(module, entries) do
    case Enum.uniq(module.__identifier_preloads__() ++ module.__absolute_url_preloads__()) do
      [] -> entries
      preloads -> Brando.Repo.preload(entries, preloads, prefix_opts(entries))
    end
  end

  defp prefix_opts([]), do: []
  defp prefix_opts([entry | _]), do: prefix_opts(entry)

  defp prefix_opts(entry) do
    case Ecto.get_meta(entry, :prefix) do
      nil -> []
      prefix -> [prefix: prefix]
    end
  end

  @doc """
  Updates the identifier of `module`'s `entry` from the entry, or creates it.
  When the entry's link destination changes, the stored links to it are
  rewritten (`Brando.Content.Blocks.update_identifier_links_in_rich_text_fields/3`).

  Forms open on the entries rewritten are told once the transaction around
  the update commits. That holds for a transaction begun with
  `Brando.Repo.transaction/1`: in one begun on the application's Ecto repo
  directly, they are told at once, before the commit, and also when it
  rolls back.
  """
  def update_identifier(module, entry) do
    with {:ok, :has_identifier} <- has_identifier(module),
         {:ok, :persist_identifier} <- persist_identifier(module),
         {:ok, identifier} <- get_identifier(module, entry) do
      identifier
      |> identifier_changes(render_identifier(module, entry))
      |> save_identifier_changes()
    else
      {:error, {:identifier, :not_found}} ->
        create_identifier(module, entry)

      _err ->
        {:ok, false}
    end
  end

  @doc """
  Rebuilds the stored identifier of `module`'s `entry`, which has the
  associations its identifier reads loaded (`preload_identifier/2`), as
  `update_identifier/2` does, stored links and all. It creates none.

  Returns `{:ok, identifier}` when the identifier changed, and `{:ok, nil}`
  when it already held what the entry gives, which writes nothing, or when
  the entry has none.
  """
  def rebuild_identifier(module, entry) do
    case get_identifier(module, entry) do
      {:ok, identifier} ->
        changeset = identifier_changes(identifier, module.__identifier__(entry))
        if changeset.changes == %{}, do: {:ok, nil}, else: save_identifier_changes(changeset)

      {:error, {:identifier, :not_found}} ->
        {:ok, nil}
    end
  end

  # The rendered identifier holds each field as the stored one loads it, the
  # language as an atom, so a field that did not change is no change
  defp identifier_changes(identifier, new_identifier) do
    Ecto.Changeset.change(identifier, %{
      title: new_identifier.title,
      language: new_identifier.language,
      status: new_identifier.status,
      cover: new_identifier.cover,
      updated_at: new_identifier.updated_at,
      url: new_identifier.url,
      external_url: new_identifier.external_url
    })
  end

  defp save_identifier_changes(changeset) do
    old_link_url = Identifier.link_url(changeset.data)

    with {:ok, updated_identifier} <- Brando.Repo.update(changeset) do
      Brando.Cache.Query.evict({:ok, updated_identifier})
      new_link_url = Identifier.link_url(updated_identifier)

      # A destination that goes away leaves stored links as they are: an
      # absolute_url that reads an association the entry was loaded without
      # gives nil until the entry is next saved whole.
      moved? = new_link_url && new_link_url != old_link_url
      if moved?, do: update_identifier_links(updated_identifier.id, new_link_url)

      # Cached link globals hold the identifier: its URL, and its title for a
      # link with no text of its own
      if moved? || Ecto.Changeset.changed?(changeset, :title),
        do: Brando.Sites.refresh_globals_for_identifier(updated_identifier.id)

      {:ok, updated_identifier}
    end
  end

  # Stored rich-text links to the entry carry its link destination as `href`,
  # and cached menus hold the identifier.
  defp update_identifier_links(identifier_id, new_url) do
    Brando.Content.Blocks.update_identifier_links_in_refs(identifier_id, new_url)
    Brando.Content.Blocks.update_identifier_links_in_html_vars(identifier_id, new_url)
    Brando.Content.Blocks.update_identifier_links_in_rich_text_fields(identifier_id, new_url)
    Brando.Navigation.refresh_cache_for_identifier(identifier_id)
  end

  def get_identifier(id) do
    query =
      from(t in Brando.Content.Identifier,
        where: t.id == ^id,
        limit: 1
      )

    case query |> Brando.Authorization.Boundary.identifiers() |> Brando.Repo.one() do
      nil ->
        {:error, {:identifier, :not_found}}

      identifier ->
        {:ok, identifier}
    end
  end

  def get_identifier!(id) do
    query =
      from(t in Brando.Content.Identifier,
        where: t.id == ^id,
        limit: 1
      )

    query |> Brando.Authorization.Boundary.identifiers() |> Brando.Repo.one()
  end

  def get_identifier(module, entry) do
    query =
      from(t in Brando.Content.Identifier,
        where: t.schema == ^module and t.entry_id == ^entry.id,
        limit: 1
      )

    case Brando.Repo.one(query) do
      nil ->
        {:error, {:identifier, :not_found}}

      identifier ->
        {:ok, identifier}
    end
  end

  def render_var(%{type: :string, value: value}), do: value
  def render_var(%{type: :text, value: value}), do: value
  def render_var(%{type: :boolean, value_boolean: value}), do: value || false
  # Rich text saved before it was sanitized on save is sanitized here
  def render_var(%{type: type, value: value}) when type in [:rich_text, :html], do: Brando.RichText.render_html(value)
  def render_var(%{type: :color, value: value}), do: value
  def render_var(%{type: :select, value: value, default: default}), do: value || default
  def render_var(%{type: :image, image: image}), do: image
  def render_var(%{type: :file, file: file}), do: file
  def render_var(%{type: :video, video: video}), do: video
  def render_var(%{type: :gallery, gallery: gallery}), do: gallery
  def render_var(%{type: :form, form: form}), do: form

  @max_module_import_bytes 32 * 1_048_576

  @doc """
  Reads modules exported with `serialize_modules/1`.

  The text comes from whoever pastes it, so it is decoded without creating
  atoms or functions, only up to #{div(@max_module_import_bytes, 1_048_576)} MB
  once decompressed, and must decode to a list of modules whose children,
  vars and refs are lists. Returns `{:ok, modules}` or `{:error, :invalid}`.
  """
  @spec deserialize_modules(String.t()) :: {:ok, [Module.t()]} | {:error, :invalid}
  def deserialize_modules(encoded_modules) when is_binary(encoded_modules) do
    with {:ok, binary} <- encoded_modules |> String.trim() |> Base.decode64(),
         true <- import_size(binary) <= @max_module_import_bytes,
         modules <- Brando.Utils.binary_to_term(binary),
         true <- all?(modules, &importable_module?(&1, 1)) do
      {:ok, modules}
    else
      _ -> {:error, :invalid}
    end
  rescue
    ArgumentError -> {:error, :invalid}
  end

  def deserialize_modules(_encoded_modules), do: {:error, :invalid}

  # A compressed term (tag 80) states its decompressed size up front
  defp import_size(<<131, 80, size::32, _::binary>>), do: size
  defp import_size(binary), do: byte_size(binary)

  # Exports carry one level of children
  defp importable_module?(%Module{vars: vars, refs: refs, children: children}, depth) do
    all?(vars, &match?(%Var{}, &1)) and all?(refs, &match?(%Ref{}, &1)) and
      case children do
        %Ecto.Association.NotLoaded{} -> depth == 0
        children when depth > 0 -> all?(children, &importable_module?(&1, depth - 1))
        children -> children == []
      end
  end

  defp importable_module?(_module, _depth), do: false

  # Enum.all?/2 for a proper list; false for anything else
  defp all?([], _fun), do: true
  defp all?([head | tail], fun), do: fun.(head) and all?(tail, fun)
  defp all?(_other, _fun), do: false

  @doc """
  Maps all ids to nil, converts terms to binary and base encodes
  """
  def serialize_modules(modules) do
    modules
    |> Enum.map(&Map.put(&1, :id, nil))
    |> Brando.Utils.term_to_binary()
    |> Base.encode64()
  end

  @doc """
  Prepares modules for export by removing IDs and generating new UIDs for refs.
  Handles child modules recursively.
  """
  def prepare_modules_for_export(modules, current_user_id) do
    Enum.map(modules, fn module ->
      prepare_single_module_for_export(module, current_user_id)
    end)
  end

  defp prepare_single_module_for_export(module, current_user_id) do
    module =
      module
      |> Map.merge(%{
        id: nil,
        # An exported module installs as a new lineage at v1, the same way
        # duplicating one does. Carrying the source installation's `uid` would
        # collide with it on re-import, and its `version`/`source_module_id`
        # describe a history and a shared-library link the destination has no
        # part in. For same-lineage reconciliation, use the separate
        # Brando.Content.Definitions DSL export/import API.
        uid: Brando.Utils.generate_uid(),
        version: 1,
        version_note: nil,
        source_module_id: nil,
        source_version: nil,
        acknowledged_version: nil
      })
      |> put_in([Access.key(:__meta__), Access.key(:state)], :built)

    refs_with_new_uids =
      module.refs
      |> ContentBlocks.remove_pk_from_refs()
      |> Enum.map(&put_in(&1, [Access.key(:uid)], Brando.Utils.generate_uid()))
      |> Enum.map(&put_in(&1, [Access.key(:__meta__), Access.key(:state)], :built))

    vars_without_ids =
      module.vars
      |> ContentBlocks.remove_pk_from_vars()
      |> Enum.map(&put_in(&1, [Access.key(:__meta__), Access.key(:state)], :built))

    prepared_module =
      module
      |> Map.put(:refs, refs_with_new_uids)
      |> Map.put(:vars, vars_without_ids)
      |> prepare_table_template_for_export()

    # Handle child modules if they exist
    if Map.has_key?(prepared_module, :children) && is_list(prepared_module.children) do
      prepared_children =
        Enum.map(prepared_module.children, fn child ->
          child
          |> prepare_single_module_for_export(current_user_id)
          |> Map.put(:parent_id, nil)
        end)

      prepared_module
      |> Map.put(:children, prepared_children)
      |> Map.update!(:media_drop_child, &(&1 && copied_child_uid(&1, prepared_module.children, prepared_children)))
    else
      prepared_module
    end
  end

  defp prepare_table_template_for_export(%{table_template: %TableTemplate{} = tt} = module) do
    prepared_tt =
      tt
      |> Map.merge(%{id: nil, creator_id: nil})
      |> put_in([Access.key(:__meta__), Access.key(:state)], :built)
      |> Map.put(:vars, ContentBlocks.remove_pk_from_vars(tt.vars))

    module
    |> Map.put(:table_template, prepared_tt)
    |> Map.put(:table_template_id, nil)
  end

  defp prepare_table_template_for_export(module), do: module

  @doc """
  Imports `modules` (as `deserialize_modules/1` returns them) with their
  children, in one transaction, on behalf of `user`. Module code runs in the
  server, so only a superuser may: `{:error, :forbidden}` otherwise. A module or
  table template with two vars of one key is refused, with a message, and none
  of `modules` is imported.
  """
  def import_modules(modules, user),
    do: Brando.Authorization.Boundary.run(user, :create, Module, &do_import_modules(modules, &1))

  defp do_import_modules(modules, user) do
    with :ok <- refuse_repeated_keys(modules),
         do: Brando.Repo.transaction(fn -> Enum.map(modules, &do_import_module_with_children(&1, user)) end)
  end

  defp refuse_repeated_keys(modules) do
    modules = Enum.flat_map(modules, &[&1 | if(is_list(&1.children), do: &1.children, else: [])])

    modules
    |> Enum.flat_map(&[&1, &1.table_template])
    |> Enum.find_value(:ok, fn
      %{vars: [_ | _] = vars} ->
        with message when is_binary(message) <- Module.repeated_key_problem(vars), do: {:error, message}

      _ ->
        nil
    end)
  end

  @doc """
  Imports a module with its children, maintaining parent-child relationships.
  Resolves table templates by name to avoid duplicates.
  Should be called within a transaction. Only a superuser (or `:system`) may.
  """
  def import_module_with_children(module, user \\ :system) do
    Brando.Authorization.Boundary.run(user, :create, Module, fn user ->
      with :ok <- refuse_repeated_keys([module]), do: do_import_module_with_children(module, user)
    end)
  end

  defp do_import_module_with_children(module, user) do
    module
    |> resolve_table_template_for_import(user)
    |> resolve_children_table_templates_for_import(user)
    |> Brando.Repo.insert()
  end

  defp resolve_table_template_for_import(%{table_template: %TableTemplate{} = tt} = module, user) do
    table_template_id =
      case get_table_template(%{matches: %{name: tt.name}}) do
        {:ok, existing_tt} ->
          existing_tt.id

        {:error, _} ->
          {:ok, new_tt} = create_table_template(table_template_to_params(tt), user)
          new_tt.id
      end

    module
    |> Map.put(:table_template_id, table_template_id)
    |> Map.put(:table_template, %Ecto.Association.NotLoaded{
      __field__: :table_template,
      __owner__: Module,
      __cardinality__: :one
    })
  end

  defp resolve_table_template_for_import(module, _user), do: module

  defp resolve_children_table_templates_for_import(
         %{children: children} = module,
         user
       )
       when is_list(children) do
    resolved_children = Enum.map(children, &resolve_table_template_for_import(&1, user))
    Map.put(module, :children, resolved_children)
  end

  defp resolve_children_table_templates_for_import(module, _user), do: module

  defp table_template_to_params(%TableTemplate{} = tt) do
    vars =
      (tt.vars || [])
      |> Enum.map(fn var ->
        var
        |> Map.from_struct()
        |> Map.drop([
          :__meta__,
          :id,
          :table_template_id,
          :table_template,
          :table_row_id,
          :table_row,
          :block_id,
          :block,
          :module_id,
          :module,
          :page_id,
          :page,
          :global_set_id,
          :global_set,
          :menu_item_id,
          :menu_item,
          :palette,
          :image,
          :file,
          :identifier
        ])
      end)

    %{name: tt.name, vars: vars}
  end

  # The id and origin the site's blocks hold for a saved module, container or
  # palette. A site's override of a library entry stands in under the library
  # entry's id (`Brando.Content.SharedLibrary`).
  defp rendered_reference(id, nil), do: {id, :local}
  defp rendered_reference(_id, source_id), do: {source_id, :shared}
end
