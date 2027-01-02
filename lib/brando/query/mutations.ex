defmodule Brando.Query.Mutations do
  use Gettext, backend: Brando.Gettext
  use Brando.Tracing.Decorator

  import Ecto.Query, only: [from: 2]

  alias Brando.Activity
  alias Brando.Authorization.Boundary
  alias Brando.Blueprint.Unique
  alias Brando.Content
  alias Brando.Content.BlockPreloads
  alias Brando.Content.Blocks, as: ContentBlocks
  alias Brando.Content.RenderState
  alias Brando.Datasource
  alias Brando.Notifications
  alias Brando.Publisher
  alias Brando.Query
  alias Brando.Repo
  alias Brando.Revisions
  alias Brando.Tenant
  alias Brando.Tenant.Job
  alias Brando.Tracing
  alias Brando.Trait
  alias Brando.Trait.Meta.ContentModified
  alias Brando.Utils

  @decorate span("brando.query.create", schema: :module)
  def create(module, params, user, callback_block, opts) do
    Boundary.run(user, :create, module, &do_create(module, params, &1, callback_block, opts))
  end

  defp do_create(module, params, user, callback_block, opts) do
    {preloads, opts} = Keyword.pop(opts, :preloads)
    {custom_changeset, opts} = Keyword.pop(opts, :changeset)
    changeset_fun = custom_changeset || (&module.changeset/5)
    notify? = Keyword.get(opts, :notify?, true)
    pubsub? = Keyword.get(opts, :pubsub?, true)

    changeset =
      module
      |> struct()
      |> changeset_fun.(params, user, nil, opts)
      |> Publisher.maybe_override_status()
      |> ContentModified.stamp(user)

    result = with :ok <- Boundary.change(user, :create, changeset), do: Query.insert(changeset)

    case result do
      {:ok, entry} ->
        Tracing.set_attributes(%{"brando.entry_id": entry.id})
        {:ok, entry} = maybe_preload(entry, preloads)
        {:ok, identifier_result} = Content.create_identifier(module, entry)
        {:ok, _} = Publisher.schedule_publishing(entry, changeset, user)

        # Enqueue async cascade (merged datasource + identifier)
        identifier_id = get_identifier_id(identifier_result)
        enqueue_entry_cascade(module, entry, identifier_id)

        # Revision capture must happen before another save can replace the
        # persisted state this mutation represents.
        revisioned? = module.__trait__(Trait.Revisioned)
        {:ok, revision} = maybe_create_revision(entry, user, revisioned?)
        Activity.saved(changeset, entry, user, revision_number(revision))
        sync_translations(entry, opts)
        maybe_notify(entry, "created", user, notify?)
        maybe_broadcast(module, entry, :created, pubsub?)

        callback_block.(entry)

      err ->
        err
    end
  end

  @decorate span("brando.query.create", schema: :module)
  def create_with_changeset(module, changeset, user, callback_block, opts) do
    if changeset.data.__struct__ == module do
      Boundary.run(
        user,
        :create,
        module,
        atomically(&do_create_with_changeset(module, changeset, &1, callback_block, opts))
      )
    else
      {:error, :forbidden}
    end
  end

  defp do_create_with_changeset(module, changeset, user, callback_block, opts) do
    {preloads, _opts} = Keyword.pop(opts, :preloads)
    notify? = Keyword.get(opts, :notify?, true)
    pubsub? = Keyword.get(opts, :pubsub?, true)

    with changeset <- Publisher.maybe_override_status(changeset),
         changeset <- ContentModified.stamp(changeset, user),
         changeset <- set_action(changeset, :insert),
         :ok <- Boundary.change(user, :create, changeset),
         :ok <- ContentBlocks.guard_added_modules(changeset),
         changeset <- ContentBlocks.sync_written_blocks(changeset),
         {:ok, entry} <- Query.insert(changeset),
         {:ok, entry} <- maybe_preload(entry, preloads),
         {:ok, identifier_result} <- Content.create_identifier(module, entry),
         {:ok, _} <- Publisher.schedule_publishing(entry, changeset, user) do
      Tracing.set_attributes(%{"brando.entry_id": entry.id})

      # Enqueue async cascade (merged datasource + identifier)
      identifier_id = get_identifier_id(identifier_result)
      enqueue_entry_cascade(module, entry, identifier_id)

      # Capture the exact state from this mutation synchronously.
      revisioned? = module.__trait__(Trait.Revisioned)
      {:ok, revision} = maybe_create_revision(entry, user, revisioned?)
      Activity.saved(changeset, entry, user, revision_number(revision))
      sync_translations(entry, opts)
      maybe_notify(entry, "created", user, notify?)
      maybe_broadcast(module, entry, :created, pubsub?)

      callback_block.(entry)
    end
  end

  # A saved source of synchronized translations queues their sync; a saved
  # synchronized translation queues the recompute of its pending version.
  # `minor: true` marks a save of minor text corrections, which raises no new
  # review work. `editor_review: true` comes from the admin form, which
  # recomputes a reviewed translation itself (`Brando.Translations.target_saved/3`)
  # right after the save; a queued recompute could run first and replace the
  # version the editor reviewed.
  defp sync_translations(entry, opts) do
    Brando.Translations.source_saved(entry,
      minor: Keyword.get(opts, :minor, false),
      resync: not Keyword.get(opts, :editor_review, false)
    )
  end

  defp maybe_preload(entry, nil), do: {:ok, entry}
  defp maybe_preload(entry, preloads), do: {:ok, entry |> Brando.Repo.preload(preloads)}

  @decorate span("brando.query.update", schema: :module, entry_id: :id)
  def update(context, module, name, id, params, opts) do
    user = Keyword.fetch!(opts, :user)
    mutation = &do_update(context, module, name, id, params, Keyword.put(opts, :user, &1))
    Boundary.run(user, :update, module, in_own_or_callers_transaction(mutation))
  end

  defp do_update(context, module, name, id, params, opts) do
    user = Keyword.fetch!(opts, :user)
    preloads = Keyword.get(opts, :preloads)
    callback = Keyword.get(opts, :callback, &{:ok, &1})
    custom_changeset = Keyword.get(opts, :changeset)
    notify? = Keyword.get(opts, :notify?, true)

    changeset_fun = custom_changeset || (&module.changeset/5)

    get_opts =
      if preloads do
        %{matches: %{id: id}, preload: preloads}
      else
        %{matches: %{id: id}}
      end

    lock_page_tree(module, params)
    lock_row(module, id)

    with {:ok, entry} <- apply(context, :"get_#{name}", [get_opts]),
         changeset <- changeset_fun.(entry, params, user, nil, []),
         rendered_status = status(changeset),
         changeset <- Publisher.maybe_override_status(changeset),
         changeset <- ContentModified.stamp(changeset, user),
         changeset <- set_action(changeset, :update),
         :ok <- Boundary.change(user, :update, changeset),
         {:ok, entry} <- Query.update(changeset),
         {:ok, identifier_result} <- Content.update_identifier(module, entry),
         {:ok, _} <- Publisher.schedule_publishing(entry, changeset, user) do
      if has_changes(changeset) do
        # Enqueue async cascade (merged datasource + identifier)
        identifier_id = get_identifier_id(identifier_result)

        enqueue_entry_cascade(module, entry, identifier_id,
          render_entry: render_entry?(module, changeset, rendered_status)
        )

        # Capture the exact state from this mutation synchronously.
        revisioned? = module.__trait__(Trait.Revisioned)
        {:ok, revision} = maybe_create_revision(entry, user, revisioned?)
        Activity.saved(changeset, entry, user, revision_number(revision))
        sync_translations(entry, opts)
        maybe_notify(entry, "updated", user, notify? and Activity.changed_fields(changeset) != [])

        run_update_callback(callback, entry, changeset)
      else
        {:ok, entry}
      end
    end
  end

  # `opts[:action]` is the permission the save takes, `:update` unless a
  # narrower one is named, such as `:update_values` (`Boundary.change/3`).
  @decorate span("brando.query.update", schema: :module, entry_id: [:changeset, :data, :id])
  def update_with_changeset(module, changeset, user, preloads, callback_block, opts) do
    if changeset.data.__struct__ == module do
      Boundary.run(
        user,
        Keyword.get(opts, :action, :update),
        module,
        atomically(&do_update_with_changeset(module, changeset, &1, preloads, callback_block, opts))
      )
    else
      {:error, :forbidden}
    end
  end

  defp do_update_with_changeset(module, changeset, user, preloads, callback_block, opts) do
    notify? = Keyword.get(opts, :show_notification, true)
    pubsub? = Keyword.get(opts, :pubsub, true)
    # The status a changeset rendered by its caller was rendered with
    rendered_status = status(changeset)
    lock_page_tree(module, changeset.changes)

    with changeset <- Publisher.maybe_override_status(changeset),
         changeset <- ContentModified.stamp(changeset, user),
         changeset <- set_action(changeset, :update),
         :ok <- Boundary.change(user, Keyword.get(opts, :action, :update), changeset),
         :ok <- ContentBlocks.guard_added_modules(changeset),
         # The entry before its blocks, as whatever else writes both
         lock_row(module, changeset.data.id),
         {changeset, resynced?} = sync_written_blocks(changeset),
         {:ok, entry} <- Query.update(changeset),
         stored = stored_entry(module, entry.id, preloads),
         {entry, changeset} = with_saved_publishing(entry, changeset, stored),
         {:ok, entry} <- maybe_preload(entry, preloads),
         {:ok, identifier_result} <- Content.update_identifier(module, stored),
         {:ok, _} <- Publisher.schedule_publishing(entry, changeset, user) do
      if has_changes(changeset) do
        # Enqueue async cascade (merged datasource + identifier)
        identifier_id = get_identifier_id(identifier_result)
        RenderState.saved(entry, changeset)
        render_entry? = render_entry?(module, changeset, rendered_status)
        enqueue_entry_cascade(module, entry, identifier_id, render_entry: render_entry?)
        maybe_render_after_commit(module, entry, resynced?)

        # Capture the exact state from this mutation synchronously.
        revisioned? = module.__trait__(Trait.Revisioned)
        {:ok, revision} = maybe_create_revision(stored, user, revisioned?)
        Activity.saved(changeset, entry, user, revision_number(revision))
        sync_translations(entry, opts)
        maybe_notify(entry, "updated", user, notify? and Activity.changed_fields(changeset) != [])
        maybe_broadcast(module, entry, :updated, pubsub?)

        run_update_callback(callback_block, entry, changeset)
      else
        {:ok, entry}
      end
    else
      {:error, :forbidden} = err ->
        err

      {:error, {:module_in_trash, _}} = err ->
        err

      err ->
        require Logger

        Logger.error("""

        update_with_changeset failed with error:
        #{inspect(without_changes(err), pretty: true)}

        """)

        err
    end
  end

  # An update holds the entry from before it reads it until its identifier
  # and revision are written, and a save of a changeset from before its
  # write: one that changes only the entry's rows may not write the entry
  # itself. NO KEY UPDATE, as the update takes: FOR UPDATE would also wait
  # for rows that refer to the entry.
  defp lock_row(module, id),
    do: Repo.one(from(e in module, where: e.id == ^id, select: e.id, lock: "FOR NO KEY UPDATE"))

  # A page that gets a parent takes the page tree's lock before any row, as a
  # delete does (`Brando.Pages`): waiting for it with the page locked would
  # deadlock with a delete or a move above that page, which writes its trail.
  # A page moved to the top can't close a cycle, and takes no such lock.
  defp lock_page_tree(Brando.Pages.Page, %{parent_id: parent_id}) when parent_id not in [nil, ""],
    do: Brando.Pages.lock_page_tree()

  defp lock_page_tree(Brando.Pages.Page, %{"parent_id" => parent_id}) when parent_id not in [nil, ""],
    do: Brando.Pages.lock_page_tree()

  defp lock_page_tree(_module, _params), do: :ok

  # The entry as it is saved. The changeset may have been loaded long before
  # it is saved (a form holds one while it is open), and what was saved
  # elsewhere since is in the database, not in the entry its update returns:
  # the identifier and the revision are taken from here.
  defp stored_entry(module, id, preloads) do
    module
    |> Repo.get!(id)
    |> Repo.preload(Brando.Blueprint.preloads_for(module, skip_blocks: true))
    |> Repo.preload(preloads || [])
  end

  # A status or publishing date the save leaves alone may have changed since
  # `changeset` was loaded (the entry was published in the listing while its
  # form was open): Activity and the caller get it as it is saved.
  defp with_saved_publishing(entry, changeset, stored) do
    saved = stored |> Map.take([:status, :publish_at, :unpublish_at]) |> Map.drop(Map.keys(changeset.changes))
    {struct(entry, saved), %{changeset | data: struct(changeset.data, saved)}}
  end

  # One transaction, as group authorization runs a save already: the entry,
  # its identifier, revision and Activity are written together, so a save
  # Postgres cancels at any step has written nothing and can be saved again.
  # A module's delete too: the lock `Content.guard_delete/2` takes holds
  # until the module is in the trash. `mutation` takes the user
  # `Boundary.run/4` hands it.
  defp atomically(mutation), do: &in_transaction(mutation, &1)

  # The same for an update by params, so another save waits until the entry's
  # revision is written too. Inside a caller's transaction it is part of that
  # one: a refusal returned there must not end it, as rolling back would
  # (`Brando.Worker.EntryPublisher` clears the date of an entry whose update
  # was refused).
  defp in_own_or_callers_transaction(mutation) do
    fn user ->
      if Repo.repo().in_transaction?(), do: mutation.(user), else: in_transaction(mutation, user)
    end
  end

  defp in_transaction(mutation, user) do
    case Repo.transaction(fn -> commit_or_rollback(mutation.(user)) end) do
      {:ok, value} -> value
      error -> error
    end
  end

  defp commit_or_rollback({:error, reason}), do: Repo.rollback(reason)
  defp commit_or_rollback(value), do: value

  # An update's callback may take the changeset as well, which holds the
  # record as it was before the save (`changeset.data`).
  defp run_update_callback(callback, entry, _changeset) when is_function(callback, 1), do: callback.(entry)
  defp run_update_callback(callback, entry, changeset) when is_function(callback, 2), do: callback.(entry, changeset)

  @decorate span("brando.query.duplicate", schema: :module, entry_id: :id)
  def duplicate(context, module, name, id, opts) do
    user = Keyword.fetch!(opts, :user)
    Boundary.run(user, :duplicate, module, &do_duplicate(context, module, name, id, Keyword.put(opts, :user, &1)))
  end

  defp do_duplicate(context, module, name, id, opts) do
    user = Keyword.fetch!(opts, :user)
    duplicate_opts = Keyword.get(opts, :duplicate_opts, [])
    override_opts = Keyword.get(opts, :override_opts, []) |> Enum.into(%{})
    preloads = Keyword.get(duplicate_opts, :preload) || Brando.Blueprint.preloads_for(module)
    callback = Keyword.get(opts, :callback, &{:ok, &1})

    with {:ok, entry} <- apply(context, :"get_#{name}", [%{matches: %{id: id}, preload: preloads}]),
         :ok <- Boundary.authorize(user, :read, entry),
         :ok <- Boundary.authorize(user, :duplicate, entry),
         :ok <- Boundary.authorize(user, :create, module) do
      merged_opts =
        duplicate_opts
        |> Enum.into(%{})
        |> Map.merge(override_opts)
        |> maybe_merge_change_fields(duplicate_opts, override_opts)

      has_blocks? = module.has_trait(Trait.Blocks)

      # The copy is a draft before its change fields run, so one that looks
      # for a free value (a slug unique per status) looks among drafts, and
      # again after them, so none can leave it published.
      cloned_entry =
        entry
        |> maybe_set_status()
        |> maybe_change_fields(merged_opts)
        |> maybe_delete_fields(merged_opts)
        |> maybe_set_status()
        |> maybe_duplicate_blocks(module, has_blocks?, Map.get(merged_opts, :keep_sync_uid, false))
        |> maybe_merge_fields(merged_opts)
        |> maybe_put_creator(user)
        |> detach_children(module, copy_opts(merged_opts))
        |> drop_fields()
        |> update_meta()

      with :ok <- Boundary.change(user, :create, copy_changeset(entry, cloned_entry)),
           {:ok, copy} <- insert_copy(cloned_entry, module, user) do
        Activity.duplicated(copy, entry, user)
        callback.(copy)
      end
    end
  end

  # What a copy changes, as `Boundary.change/3` sees it: nothing it copies,
  # but a superuser's field (a fragment's `wrapper`) its options set to
  # something other than the original's.
  defp copy_changeset(entry, cloned_entry) do
    fields = Brando.Authorization.Catalog.superuser_only_fields(cloned_entry)
    original = Enum.reduce(fields, cloned_entry, &Map.put(&2, &1, Map.get(entry, &1)))
    Ecto.Changeset.change(original, Map.take(cloned_entry, fields))
  end

  # The copy is inserted through a changeset that knows the schema's unique
  # constraints, so a value another entry holds (a page's URI in the copy's
  # language) comes back as `{:error, changeset}` instead of raising. Its
  # galleries are cloned in the same transaction: a copy that can't be saved
  # leaves none behind. A copy that would bring a module in the trash back
  # into use, at any level, is refused: the check reads the tree as it is
  # inserted, under the lock it takes.
  defp insert_copy(cloned_entry, module, user) do
    Repo.transaction(fn ->
      with :ok <- ContentBlocks.guard_written_modules(cloned_entry),
           {:ok, cloned_entry} <- clone_galleries(cloned_entry, module, user),
           {:ok, copy} <-
             cloned_entry
             |> Ecto.Changeset.change()
             |> Unique.put_unique_constraints(module)
             |> Repo.insert() do
        copy
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  # How the copy's rows are made: `keep_sync_uid` for their blocks, and
  # `map_entries`, a function over an `:entries` relation's join rows (a
  # translation points them at its language's versions), for every such
  # relation at any depth but one the entry's own `change_fields` name.
  defp copy_opts(merged_opts) do
    %{
      keep_sync_uid?: Map.get(merged_opts, :keep_sync_uid, false),
      map_entries: Map.get(merged_opts, :map_entries),
      changed: merged_opts |> Map.get(:change_fields, []) |> Enum.map(&change_field_name/1)
    }
  end

  # A loaded `has_many` or `has_one` row that still has its id would be
  # re-pointed at the copy on insert — the original entry loses it. Rows the
  # entry owns (subform relations with `cast: true`, and the join rows of an
  # `:entries` relation) are copied, keeping everything but their id and
  # foreign key, so a row `uid` still pairs it with the original. A copied
  # row's own rows and blocks are copied the same way, at any depth. Rows it
  # merely links to, like alternates, are dropped. Rows a `change_fields`
  # handler has already built (nil id) are left alone. A `belongs_to` keeps its
  # foreign key on the copy and stays shared.
  defp detach_children(entry, module, opts) do
    owned = owned_relations(module)
    entries = entries_relations(module)

    Enum.reduce(module.__schema__(:associations), entry, fn name, acc ->
      case {module.__schema__(:association, name), Map.get(acc, name)} do
        {%Ecto.Association.Has{cardinality: :many, related_key: related_key}, rows} when is_list(rows) ->
          rows = map_entries(rows, name, entries, opts)
          Map.put(acc, name, detach_rows(rows, related_key, name in owned, opts))

        {%Ecto.Association.Has{cardinality: :one, related_key: related_key}, %{__meta__: _} = row} ->
          Map.put(acc, name, [row] |> detach_rows(related_key, name in owned, opts) |> List.first())

        {%Ecto.Association.HasThrough{cardinality: :many}, rows} when is_list(rows) ->
          Map.put(acc, name, [])

        _ ->
          acc
      end
    end)
  end

  defp owned_relations(module) do
    for %{type: type, name: name, opts: opts} <- Brando.Blueprint.Relations.__relations__(module),
        type == :entries or (type in [:has_many, :has_one] and Map.get(opts, :cast) == true),
        do: name
  end

  defp entries_relations(module) do
    for %{type: :entries, name: name} <- Brando.Blueprint.Relations.__relations__(module), do: name
  end

  defp map_entries(rows, name, entries, %{map_entries: fun, changed: changed}) when is_function(fun, 1) do
    if name in entries and name not in changed, do: fun.(rows), else: rows
  end

  defp map_entries(rows, _name, _entries, _opts), do: rows

  defp detach_rows(rows, related_key, owned?, opts) do
    rows = if owned?, do: load_for_copy(rows), else: rows

    Enum.flat_map(rows, fn
      %{id: nil} = row -> [row]
      row when owned? -> [copy_row(row, related_key, opts)]
      _row -> []
    end)
  end

  # The entry's preloads reach one level into its subforms: a saved row's own
  # rows and blocks are loaded here, so the copy can have them too.
  defp load_for_copy([%module{} | _] = rows) do
    if Brando.Blueprint.blueprint?(module) do
      preloads = owned_relations(module) ++ BlockPreloads.for_schema(module)
      loaded = rows |> Enum.reject(&is_nil(&1.id)) |> Repo.preload(preloads) |> Map.new(&{&1.id, &1})
      Enum.map(rows, &Map.get(loaded, &1.id, &1))
    else
      rows
    end
  end

  defp load_for_copy(rows), do: rows

  # A row's `change_fields` are the entry's, so they name none of its relations.
  defp copy_row(%module{} = row, related_key, opts) do
    copy = row |> Map.merge(%{:id => nil, related_key => nil}) |> clear_timestamps() |> update_meta()

    if Brando.Blueprint.blueprint?(module) do
      copy
      |> maybe_duplicate_blocks(module, module.has_trait(Trait.Blocks), opts.keep_sync_uid?)
      |> detach_children(module, %{opts | changed: []})
    else
      copy
    end
  end

  # A gallery belongs to the ref, var or asset that points at it — see
  # `Brando.Content.Blocks.duplicate_ref/2`. A copy that kept the original's
  # `gallery_id` would edit the original's gallery, and for a translation that
  # means changing a published page behind the editor's back.
  defp clone_galleries(entry, module, user) do
    gallery_ids = entry |> gallery_ids(module) |> Enum.uniq()

    Enum.reduce_while(gallery_ids, {:ok, %{}}, fn gallery_id, {:ok, clones} ->
      case Brando.Galleries.duplicate_gallery(gallery_id, user) do
        {:ok, gallery} -> {:cont, {:ok, Map.put(clones, gallery_id, gallery)}}
        {:error, reason} -> {:halt, {:error, {:gallery, gallery_id, reason}}}
      end
    end)
    |> case do
      {:ok, clones} when map_size(clones) == 0 -> {:ok, entry}
      {:ok, clones} -> {:ok, put_galleries(entry, module, clones)}
      error -> error
    end
  end

  defp gallery_ids(entry, module) do
    asset_ids = for name <- gallery_assets(module), id = Map.get(entry, :"#{name}_id"), do: id
    row_ids = for %row_module{} = row <- new_rows(entry, module), id <- gallery_ids(row, row_module), do: id
    asset_ids ++ Enum.flat_map(gallery_holders(entry, module), &holder_gallery_ids/1) ++ row_ids
  end

  defp holder_gallery_ids(%{gallery_id: id}) when not is_nil(id), do: [id]
  defp holder_gallery_ids(_), do: []

  defp put_galleries(entry, module, clones) do
    entry =
      Enum.reduce(gallery_assets(module), entry, fn name, acc ->
        case clones[Map.get(acc, :"#{name}_id")] do
          nil -> acc
          gallery -> acc |> Map.put(:"#{name}_id", gallery.id) |> Map.put(name, gallery)
        end
      end)

    entry
    |> map_gallery_holders(module, fn
      %{gallery_id: id} = holder when is_map_key(clones, id) ->
        %{holder | gallery_id: clones[id].id, gallery: clones[id]}

      holder ->
        holder
    end)
    |> map_new_rows(module, fn %row_module{} = row -> put_galleries(row, row_module, clones) end)
  end

  # The rows the copy inserts, whose galleries are the copy's own as well:
  # its subform rows (`detach_children/3` copied them) and the rows a
  # `change_fields` handler built, like a page's fragments and child pages.
  defp new_rows(entry, module) do
    for name <- has_relations(module), row <- List.wrap(Map.get(entry, name)), new_row?(row), do: row
  end

  defp map_new_rows(entry, module, fun) do
    Enum.reduce(has_relations(module), entry, fn name, acc -> Map.update!(acc, name, &map_new_row(&1, fun)) end)
  end

  defp has_relations(module) do
    for name <- module.__schema__(:associations),
        match?(%Ecto.Association.Has{}, module.__schema__(:association, name)),
        do: name
  end

  defp map_new_row(rows, fun) when is_list(rows), do: Enum.map(rows, &map_new_row(&1, fun))
  defp map_new_row(row, fun), do: if(new_row?(row), do: fun.(row), else: row)

  defp new_row?(%module{id: nil, __meta__: _}), do: Brando.Blueprint.blueprint?(module)
  defp new_row?(_row), do: false

  defp gallery_assets(module) do
    for %{type: :gallery, name: name} <- Brando.Blueprint.Assets.__assets__(module), do: name
  end

  # Refs and vars inside blocks, table rows and entry-level var relations.
  defp gallery_holders(entry, module) do
    {_, holders} = map_gallery_holders(entry, module, fn holder -> holder end, [])
    holders
  end

  defp map_gallery_holders(entry, module, fun) do
    {entry, _} = map_gallery_holders(entry, module, fun, [])
    entry
  end

  defp map_gallery_holders(entry, module, fun, acc) do
    block_fields =
      if module.has_trait(Trait.Blocks), do: Enum.map(module.__blocks_fields__(), &:"entry_#{&1.name}"), else: []

    var_fields =
      for %{type: :has_many, name: name, opts: %{module: Brando.Content.Var}} <-
            Brando.Blueprint.Relations.__relations__(module),
          do: name

    {entry, acc} =
      Enum.reduce(block_fields, {entry, acc}, fn field, {entry, acc} ->
        {joins, acc} =
          Enum.map_reduce(loaded_list(Map.get(entry, field)), acc, fn join, acc ->
            {block, acc} = map_block_galleries(join.block, fun, acc)
            {%{join | block: block}, acc}
          end)

        {Map.put(entry, field, joins), acc}
      end)

    Enum.reduce(var_fields, {entry, acc}, fn field, {entry, acc} ->
      {vars, acc} = map_holders(Map.get(entry, field), fun, acc)
      {Map.put(entry, field, vars), acc}
    end)
  end

  defp map_block_galleries(block, fun, acc) do
    {refs, acc} = map_holders(block.refs, fun, acc)
    {vars, acc} = map_holders(block.vars, fun, acc)

    {rows, acc} =
      Enum.map_reduce(loaded_list(block.table_rows), acc, fn row, acc ->
        {vars, acc} = map_holders(row.vars, fun, acc)
        {%{row | vars: vars}, acc}
      end)

    {children, acc} = Enum.map_reduce(loaded_list(block.children), acc, &map_block_galleries(&1, fun, &2))
    {%{block | refs: refs, vars: vars, table_rows: rows, children: children}, acc}
  end

  defp map_holders(holders, fun, acc) do
    Enum.map_reduce(loaded_list(holders), acc, fn holder, acc -> {fun.(holder), [holder | acc]} end)
  end

  defp loaded_list(list) when is_list(list), do: list
  defp loaded_list(_), do: []

  # Override `change_fields` replace the context's by default. With
  # `merge_change_fields: true` the context's handlers are kept for every field
  # the override does not name — a copy that must still clone its subform rows.
  defp maybe_merge_change_fields(merged, duplicate_opts, %{merge_change_fields: true, change_fields: overrides}) do
    overridden = Enum.map(overrides, &change_field_name/1)

    kept =
      duplicate_opts
      |> Map.new()
      |> Map.get(:change_fields, [])
      |> Enum.reject(&(change_field_name(&1) in overridden))

    Map.put(merged, :change_fields, kept ++ overrides)
  end

  defp maybe_merge_change_fields(merged, _duplicate_opts, _override_opts), do: merged

  defp change_field_name({name, _}), do: name
  defp change_field_name(name), do: name

  defp maybe_put_creator(%{creator_id: _} = entry, %{id: user_id}) do
    Map.put(entry, :creator_id, user_id)
  end

  defp maybe_put_creator(entry, _user), do: entry

  # Ecto stamps only the timestamps an insert leaves nil.
  defp clear_timestamps(row) do
    Enum.reduce([:inserted_at, :updated_at], row, fn key, acc ->
      if Map.has_key?(acc, key), do: Map.put(acc, key, nil), else: acc
    end)
  end

  defp update_meta(struct) do
    put_in(struct, [Access.key(:__meta__), Access.key(:state)], :built)
  end

  defp drop_fields(%{id: _} = entry) do
    entry
    |> Utils.nilify_fields([:id, :inserted_at, :updated_at])
    |> drop_dates()
    |> restamp_content_modified()
  end

  defp drop_fields(entry), do: entry

  # A copy is a draft with no jobs of its own: an expiry it carried would
  # never run, and a publication date would be the original's, which the
  # sweep takes once the copy is pending. It gets its own when it is scheduled
  # or published.
  defp drop_dates(entry) do
    Enum.reduce([:publish_at, :unpublish_at], entry, fn field, entry ->
      if Map.has_key?(entry, field), do: Map.put(entry, field, nil), else: entry
    end)
  end

  # A copy is new content as of now, like any other insert.
  defp restamp_content_modified(%{content_modified_at: _} = entry),
    do: %{entry | content_modified_at: DateTime.truncate(DateTime.utc_now(), :second)}

  defp restamp_content_modified(entry), do: entry

  defp maybe_set_status(%{status: _} = entry), do: Map.put(entry, :status, :draft)
  defp maybe_set_status(entry), do: entry

  # `keep_sync_uid: true` makes the copy a synchronized translation of the
  # original (`Brando.Translations.create_target/4`): each block and table row
  # keeps the identity that pairs it with its source counterpart. An ordinary
  # duplicate is independent and gets fresh identities.
  defp maybe_duplicate_blocks(entry, module, true, keep_sync_uid?) do
    block_fields = Enum.map(module.__blocks_fields__(), &:"entry_#{&1.name}")

    updated_entry =
      Enum.reduce(block_fields, entry, fn field, acc ->
        blocks = Map.get(acc, field)

        duplicated_blocks =
          Enum.map(blocks, fn entry_block ->
            entry_block = %{entry_block | id: nil, entry_id: nil, block_id: nil}
            entry_block = update_meta(entry_block)
            updated_block = duplicate_block(entry_block.block, keep_sync_uid?)
            %{entry_block | block: updated_block}
          end)

        Map.put(acc, field, duplicated_blocks)
      end)

    updated_entry
  end

  defp maybe_duplicate_blocks(entry, _module, false, _keep_sync_uid?), do: entry

  @doc false
  def duplicate_block(block, keep_sync_uid?) do
    %{
      block
      | id: nil,
        uid: Brando.Utils.generate_uid(),
        sync_uid: if(keep_sync_uid?, do: block.sync_uid || block.uid),
        vars: Enum.map(block.vars || [], &duplicate_var/1),
        table_rows: Enum.map(block.table_rows || [], &duplicate_table_row(&1, keep_sync_uid?)),
        block_identifiers: Enum.map(block.block_identifiers || [], &duplicate_block_identifiers/1),
        children: Enum.map(block.children || [], &duplicate_block(&1, keep_sync_uid?)),
        refs: duplicate_refs(block.refs || []),
        creator: nil,
        fragment: nil,
        module: nil,
        identifiers: nil
    }
    |> update_meta()
  end

  defp duplicate_table_row(table_row, keep_sync_uid?) do
    sync_uid = if keep_sync_uid? && table_row.sync_uid, do: table_row.sync_uid, else: Brando.Utils.generate_uid()

    %{table_row | id: nil, sync_uid: sync_uid, vars: Enum.map(table_row.vars || [], &duplicate_var/1)}
    |> update_meta()
  end

  defp duplicate_block_identifiers(block_identifier) do
    %{block_identifier | id: nil, block_id: nil}
    |> update_meta()
  end

  defp duplicate_var(var) do
    %{var | id: nil}
    |> update_meta()
  end

  defp duplicate_refs(refs) do
    Enum.map(refs, fn ref ->
      ref
      |> Map.merge(%{
        id: nil,
        block_id: nil,
        uid: Brando.Utils.generate_uid(),
        inserted_at: nil,
        updated_at: nil
      })
      |> update_meta()
    end)
  end

  defp maybe_change_fields(entry, %{change_fields: change_fields}) do
    Enum.reduce(change_fields, entry, fn
      {f, new_value_fun}, updated_entry when is_function(new_value_fun) ->
        current_value = Map.get(updated_entry, f)
        Map.put(updated_entry, f, new_value_fun.(updated_entry, current_value))

      {f, new_value}, updated_entry ->
        Map.put(updated_entry, f, new_value)

      f, updated_entry ->
        Map.update(updated_entry, f, nil, &copy_value(updated_entry, f, &1))
    end)
  end

  defp maybe_change_fields(entry, _), do: entry

  # A copy's title gets " (copy)"; its slug (or a page's URI) gets "-copy",
  # numbered when that's taken, so the copy's public URL reads as one.
  defp copy_value(_entry, _field, nil), do: nil

  defp copy_value(%module{}, field, value) when is_binary(value) do
    if slug_field?(module, field),
      do: free_slug(module, field, "#{value}-copy", 1),
      else: "#{value} #{gettext("(copy)")}"
  end

  defp copy_value(_entry, _field, value), do: value

  defp slug_field?(_module, field) when field in [:slug, :uri], do: true

  defp slug_field?(module, field) do
    function_exported?(module, :__attributes__, 0) and
      Enum.any?(module.__attributes__(), &(&1.name == field and &1.type == :slug))
  end

  defp free_slug(module, field, base, n) do
    candidate = if n == 1, do: base, else: "#{base}-#{n}"

    taken = Brando.Repo.aggregate(from(q in module, where: field(q, ^field) == ^candidate), :count) > 0

    if taken,
      do: free_slug(module, field, base, n + 1),
      else: candidate
  end

  defp maybe_delete_fields(entry, %{delete_fields: delete_fields}) do
    unless is_list(delete_fields) do
      raise ArgumentError, message: "delete_fields must be a list"
    end

    Utils.nilify_fields(entry, delete_fields)
  end

  defp maybe_delete_fields(entry, _), do: entry

  defp maybe_merge_fields(entry, %{merge_fields: merge_fields}) do
    unless is_map(merge_fields) do
      raise ArgumentError, message: "merge_fields must be a map"
    end

    Map.merge(entry, merge_fields)
  end

  defp maybe_merge_fields(entry, _), do: entry

  defp set_action(changeset, action), do: %{changeset | action: action}

  @decorate span("brando.query.delete", schema: :module, entry_id: :id)
  def delete(context, module, name, id, opts) do
    user = Keyword.get(opts, :user, :system)
    mutation = &do_delete(context, module, name, id, Keyword.put(opts, :user, &1))
    Boundary.run(user, :delete, module, if(module == Content.Module, do: atomically(mutation), else: mutation))
  end

  defp do_delete(context, module, name, id, opts) do
    user = Keyword.get(opts, :user, :system)
    preloads = Keyword.get(opts, :preloads)
    callback = Keyword.get(opts, :callback, &{:ok, &1})

    get_opts = (preloads && %{matches: %{id: id}, preload: preloads}) || %{matches: %{id: id}}

    with {:ok, entry} <- apply(context, :"get_#{name}", [get_opts]),
         :ok <- Boundary.authorize(user, :delete, entry),
         :ok <- authorize_deletion(user, entry),
         :ok <- Brando.Translations.guard_delete(module, entry),
         :ok <- Content.guard_delete(module, entry),
         soft_deletable? = module.__trait__(Trait.SoftDelete),
         {:ok, entry} <-
           if(soft_deletable?,
             do: Brando.Repo.soft_delete(entry),
             else: Query.delete(entry)
           ) do
      RenderState.deleted(entry)
      Content.delete_identifier(module, entry)
      Datasource.update_datasource(module, entry)

      if !soft_deletable? and module.__trait__(Trait.Revisioned) do
        Revisions.delete_entry_revisions(module, entry.id)
      end

      if !soft_deletable? do
        Brando.Content.Proposals.Baseline.forget(module, [entry.id])
        Brando.Translations.entries_deleted(module, [entry.id])
      end

      Activity.deleted(entry, user, soft_deletable?)
      Brando.Notes.entry_deleted(module, entry, soft_deletable?)

      maybe_notify(entry, "deleted", user, true)
      maybe_broadcast(module, entry, :deleted, true)
      name = if match?(%{name: _}, user), do: user.name
      Brando.EditSession.tell_deleted(entry, %{name: name, for_good?: !soft_deletable?})

      callback.(entry)
    end
  end

  # The changes hold what was typed, email addresses and the like.
  defp without_changes({:error, %Ecto.Changeset{errors: errors}}), do: {:error, errors}
  defp without_changes(err), do: err

  defp authorize_deletion(:system, _), do: :ok

  defp authorize_deletion(user, %{__struct__: Brando.Users.User} = entry) do
    if Brando.Authorization.enabled?(), do: Brando.Authorization.Groups.protect_account!(entry.id)
    Boundary.authorize(user, :delete, entry)
  end

  defp authorize_deletion(user, %{status: :published} = entry), do: Boundary.authorize(user, :publish, entry)
  defp authorize_deletion(_user, _entry), do: :ok

  defp has_changes(%Ecto.Changeset{changes: changes}) when map_size(changes) > 0, do: true
  defp has_changes(_), do: false

  # Post-mutation effect helpers with pattern matching to avoid nesting
  # Note: __trait__ returns false if not present, or opts list (possibly []) if present

  defp maybe_create_revision(entry, user, false) do
    Brando.MarkdownSources.Publication.entry_saved(entry, user)
    {:ok, nil}
  end

  defp maybe_create_revision(entry, user, _trait_opts) do
    with {:ok, revision} <- Revisions.create_revision(entry, user) do
      Brando.MarkdownSources.Publication.entry_saved(entry, user)
      {:ok, revision}
    end
  end

  defp revision_number(%{revision: number}), do: number
  defp revision_number(_), do: nil

  defp maybe_notify(_entry, _action, _user, false), do: :ok

  # Once the save has committed, as `maybe_broadcast/4`: a save its callback
  # rolls back was never saved. The toast is for the write's environment,
  # taken now.
  defp maybe_notify(%module{} = entry, action, user, true) do
    if function_exported?(module, :__identifier__, 1) do
      notify_after_commit(action, Content.render_identifier(module, entry), user)
    else
      :ok
    end
  end

  defp notify_after_commit(message, identifier, user) do
    prefix = Brando.Tenant.current_prefix()
    push = fn -> Notifications.push_mutation(message, identifier, user) end
    Repo.after_commit(fn -> Brando.Tenant.with_prefix(prefix, push) end)
  end

  defp maybe_broadcast(_module, _entry, _action, false), do: :ok

  # Once the save has committed (with group authorization it runs in a
  # transaction): a listener that reads the entry when told finds it saved,
  # and cannot cache the old row after the save's cache eviction. The topic
  # is the write's environment, taken now.
  defp maybe_broadcast(module, entry, action, true) do
    topic = Brando.Tenant.Topic.scoped("brando:mutations:#{inspect(module)}")
    Repo.after_commit(fn -> Phoenix.PubSub.broadcast(Brando.pubsub(), topic, {:mutation, module, entry, action}) end)
  end

  # Whether the save writes blocks other than as its caller sent them,
  # rendered or not (`Brando.Content.Blocks.sync_written_blocks/1`)
  defp sync_written_blocks(changeset) do
    synced = ContentBlocks.sync_written_blocks(changeset)
    {synced, synced != changeset}
  end

  # A save that rebuilt a stale block from its saved rows stored the HTML
  # its caller rendered from its own copy: the entry renders from what it
  # wrote once that has committed
  defp maybe_render_after_commit(_module, _entry, false), do: :ok

  defp maybe_render_after_commit(module, entry, true) do
    args = %{schema: to_string(module), entry_id: entry.id}
    Repo.after_commit(fn -> ContentBlocks.enqueue_entry_for_render(args) end)
  end

  # A status change shows or hides the entry where its own blocks load it
  # (`get_entry`), and the cascade renders the entry after a save that changed
  # it without rendering all its block fields (a named form may hold only
  # some). A save that rendered them all, the form's, did so with the status
  # it had before the dates adjusted it here (`rendered_status`): a
  # `publish_at` that passed while it rendered may have moved the status since,
  # back to the stored one too.
  defp render_entry?(module, changeset, rendered_status) do
    if RenderState.rendered?(module, changeset),
      do: status(changeset) != rendered_status,
      else: Map.has_key?(changeset.changes, :status)
  end

  defp status(changeset), do: Map.get(changeset.changes, :status, Map.get(changeset.data, :status))

  # A shared preview is a snapshot no content references: no identifier, no datasource
  defp enqueue_entry_cascade(module, entry, identifier_id, opts \\ [])
  defp enqueue_entry_cascade(Brando.Sites.Preview, _entry, _identifier_id, _opts), do: :ok

  defp enqueue_entry_cascade(module, entry, identifier_id, opts) do
    # Shared records can be referenced by content in any environment. At initial
    # account setup there may be no environments yet, so there is nothing to render.
    if Tenant.enabled?() && module.__schema__(:prefix) == "public" do
      Job.each_active_environment(:all, fn ->
        ContentBlocks.enqueue_entry_cascade(module, entry, identifier_id, opts)
      end)
    else
      ContentBlocks.enqueue_entry_cascade(module, entry, identifier_id, opts)
    end
  end

  defp get_identifier_id(%Brando.Content.Identifier{id: id}), do: id
  defp get_identifier_id(_), do: nil
end
