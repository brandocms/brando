defmodule Brando.Drafts.Restore do
  @moduledoc """
  Builds the changesets that put unsaved content on an entry, without writing any:
  a recovery copy's (`prepare_copy/5`) and a pending version's (`prepare_version/5`).
  """
  alias Brando.Content.BlockIdentity
  alias Brando.Drafts.Media
  alias Brando.Drafts.Modules
  alias Brando.Drafts.Params
  alias Brando.EntryDocument
  alias Brando.Galleries.GalleryObject
  alias BrandoAdmin.Components.Form.Drafts, as: FormDrafts
  alias Ecto.Changeset

  @doc """
  The changeset that restores the recovery copy `draft` on `entry`, once it is
  compared with the entry and with the blocks' modules as they are now, with the
  locations of media that is gone.
  """
  def prepare_copy(draft, entry, schema, user, opts \\ []) do
    with :ok <- format(draft),
         :ok <- schema_version(draft, schema) do
      {blocks, issues} =
        Modules.check(draft.payload["blocks"] || %{}, draft.payload["modules"] || %{}, copy_positions: true)

      conflict? = draft.base_fingerprint != Brando.Drafts.fingerprint(entry)

      cond do
        conflict? && !opts[:accept_conflict] ->
          {:review, :entry_changed, issues}

        issues != [] && !opts[:compatible_only] ->
          {:review, :modules_changed, issues}

        true ->
          params = Map.merge(draft.payload["main"], draft.payload["transformers"] || %{})
          {params, blocks, unavailable} = available(entry, params, blocks, draft)
          {:ok, build_changeset(params, entry, schema, user, blocks, []), issues, unavailable}
      end
    end
  rescue
    _ -> {:error, "This recovery copy could not be applied. Its contents are still available below."}
  end

  @doc """
  The changeset that puts `version` on `entry`: what a pending version decides
  there (`Brando.Translations.pending_content/2`), in the fields and block fields
  the form `blueprint` shows. A block field `version` does not have loaded stays
  as it is.

  A block whose module no longer fits it (a leftover variable or ref, one of
  another type) can't be taken from the version. It stays as `entry` has it, and
  has an issue: only the blocks the version itself leaves out go.

  `load_entry_relations: true` is for a changeset that is rendered as it is
  (`load_moved_relations/2`).
  """
  @spec prepare_version(struct(), struct(), struct(), term(), keyword()) :: {:ok, Changeset.t(), [map()]} | :error
  def prepare_version(version, %schema{} = entry, blueprint, user, opts \\ []) do
    params = FormDrafts.main_params(schema, blueprint, Changeset.change(version))

    {blocks, issues} = blocks_of(version, Enum.map(blueprint.blocks, & &1.name))
    {:ok, build_changeset(params, entry, schema, user, blocks, opts), issues}
  rescue
    _ -> :error
  end

  @doc """
  The changesets that put the block `fields` of `version` on `entry`, by field, as
  `prepare_version/5` puts all of it, and as nobody's work. Without a field that
  `version` does not have loaded, and without any that can't be made.
  """
  @spec version_blocks(struct(), struct(), [atom()]) :: %{optional(atom()) => [Changeset.t()]}
  def version_blocks(version, %schema{} = entry, fields) do
    {blocks, _issues} = blocks_of(version, fields)
    changeset = Changeset.change(entry)

    for field <- fields, rows = blocks[to_string(field)], into: %{} do
      changeset = put_block_field(changeset, field, rows, entry, schema, %{id: :system})
      {field, Changeset.get_assoc(changeset, :"entry_#{field}")}
    end
  rescue
    _ -> %{}
  end

  # What is taken from a version of the block `fields`, as params
  defp blocks_of(version, fields) do
    blocks =
      for name <- fields, key = :"entry_#{name}", EntryDocument.held?(version, key), into: %{} do
        {to_string(name), version |> Map.get(key) |> Params.snapshot()}
      end

    Modules.check(blocks, Modules.manifest(blocks), keep_saved: true)
  end

  defp available(%schema{} = entry, params, blocks, draft) do
    name = Map.get(draft, :form_name, "default")
    form = Enum.find(schema.__forms__(), &(to_string(&1.name) == name))
    transformers = if form, do: form.transformers, else: []
    fields = Map.new(blocks, fn {field, rows} -> {"entry_#{field}", rows} end)
    {filtered, unavailable} = Media.filter(entry, Map.merge(params, fields), transformers)
    blocks = Map.new(blocks, fn {field, _rows} -> {field, filtered["entry_#{field}"]} end)
    {Map.drop(filtered, Map.keys(fields)), blocks, unavailable}
  end

  defp build_changeset(params, entry, schema, user, blocks, opts) do
    params = reconcile(params, entry) |> Map.drop(["id", "creator_id", "deleted_at"])
    changeset = schema.changeset(entry, params, user)

    blocks
    |> Map.keys()
    |> Enum.reduce(changeset, &put_block_field(&2, &1, blocks[&1], entry, schema, user))
    |> load_moved_relations(opts[:load_entry_relations])
  end

  # Each row is cast onto the saved row it restores, which keeps that row's
  # loaded relations: a var whose `identifier_id` the copy points at another
  # entry still holds the identifier it was saved with, and a render reads
  # that. A relation whose key the changeset changes is loaded again, at the
  # new key, with the preloads its schema declares (`Var.preloads/0`,
  # `Ref.preloads/0`), or as deep as the saved one was loaded: those of the
  # same relation and preloads in one query.
  #
  # The entry's own relations are loaded too only with `load_entry_relations:
  # true`, for a changeset rendered as it is. The form leaves them as they
  # are: it merges the ones its changeset moves over the entry it casts each
  # edit onto (`rebuild_preview_relations/1` in the form), which needs them
  # unmoved.
  defp load_moved_relations(changeset, entry?) do
    moved = if entry?, do: moved_tree(changeset), else: moved_below(changeset)

    loaded =
      moved
      |> Enum.reject(&is_nil(elem(&1, 4)))
      |> Enum.group_by(&Tuple.delete_at(&1, 4), &elem(&1, 4))
      |> Enum.flat_map(fn {relation, ids} -> load_relations(relation, Enum.uniq(ids)) end)
      |> Map.new()

    if entry?, do: put_moved(changeset, loaded), else: put_moved_below(changeset, loaded)
  end

  # Read from the schema (tenant prefix) of the rows they belong to
  defp load_relations({schema, name, preloads, prefix} = relation, ids) do
    key = schema.__schema__(:association, name).owner_key
    owner = Ecto.put_meta(struct(schema), prefix: prefix)

    ids
    |> Enum.map(&Map.put(owner, key, &1))
    |> Brando.Repo.preload([{name, preloads}])
    |> Enum.map(&{Tuple.insert_at(relation, 4, Map.get(&1, key)), Map.get(&1, name)})
  end

  # `{schema, name, preloads, prefix, new key}` for each relation `changeset`
  # moves
  defp moved(%Changeset{data: %schema{} = data, changes: changes}) do
    for name <- schema.__schema__(:associations),
        %Ecto.Association.BelongsTo{owner_key: key, related_key: related_key} <-
          [schema.__schema__(:association, name)],
        Map.has_key?(changes, key),
        loaded <- [Map.get(data, name)],
        not match?(%Ecto.Association.NotLoaded{}, loaded),
        (loaded && Map.get(loaded, related_key)) != changes[key],
        do: {schema, name, relation_preloads(schema, name, loaded), Ecto.get_meta(data, :prefix), changes[key]}
  end

  defp moved_below(%Changeset{changes: changes}), do: changes |> Map.values() |> Enum.flat_map(&moved_tree/1)

  defp moved_tree(%Changeset{} = changeset), do: moved(changeset) ++ moved_below(changeset)
  defp moved_tree(changesets) when is_list(changesets), do: Enum.flat_map(changesets, &moved_tree/1)
  defp moved_tree(_value), do: []

  defp put_moved_below(%Changeset{changes: changes} = changeset, loaded),
    do: %{changeset | changes: Map.new(changes, fn {field, value} -> {field, put_moved(value, loaded)} end)}

  defp put_moved(%Changeset{data: data} = changeset, loaded) do
    data =
      Enum.reduce(moved(changeset), data, fn {_schema, name, _preloads, _prefix, id} = moved, data ->
        Map.put(data, name, id && Map.fetch!(loaded, moved))
      end)

    put_moved_below(%{changeset | data: data}, loaded)
  end

  defp put_moved(changesets, loaded) when is_list(changesets), do: Enum.map(changesets, &put_moved(&1, loaded))
  defp put_moved(value, _loaded), do: value

  defp relation_preloads(schema, name, loaded) do
    declared = if function_exported?(schema, :preloads, 0), do: schema.preloads(), else: []

    Enum.find_value(declared, fn
      ^name -> []
      {^name, preloads} -> preloads
      _ -> nil
    end) || loaded_shape(loaded)
  end

  # The relations `struct` has loaded, as a preload list
  defp loaded_shape(%{__meta__: _} = struct) do
    %schema{} = struct

    for name <- schema.__schema__(:associations),
        value = Map.get(struct, name),
        not match?(%Ecto.Association.NotLoaded{}, value),
        do: {name, value |> List.wrap() |> Enum.find(&is_struct/1) |> loaded_shape()}
  end

  defp loaded_shape(_value), do: []

  defp put_block_field(changeset, field, block_rows, entry, schema, user) do
    assoc =
      Enum.find(schema.__schema__(:associations), &(to_string(&1) == "entry_#{field}")) ||
        raise "Unknown block field"

    join_schema = schema.__schema__(:association, assoc).queryable
    existing = Map.get(entry, assoc) || []
    identities = BlockIdentity.index(existing)

    rows =
      block_rows
      |> Enum.reject(&(Modules.kept?(&1) and is_nil(saved_row(existing, &1))))
      |> Enum.map(fn row ->
        # The editor snapshots the cast before replaying it. A moved child
        # needs its original row identities in that snapshot.
        row
        |> block_row_changeset(existing, join_schema, user)
        |> BlockIdentity.keep_entry_block(identities)
      end)

    Changeset.put_assoc(changeset, assoc, rows)
  end

  # A block `Modules.check/3` kept as it is saved stays only where the entry
  # has it: the same row, holding the same block.
  defp saved_row(existing, row) do
    Enum.find(existing, fn saved ->
      to_string(saved.id) == to_string(row["id"]) and
        (not Modules.kept?(row) or saved_block?(Map.get(saved, :block), row["block"] || row))
    end)
  end

  defp saved_block?(%{id: id, uid: uid}, params), do: to_string(id) == to_string(params["id"]) and uid == params["uid"]
  defp saved_block?(_block, _params), do: false

  defp block_row_changeset(row, existing, join_schema, user) do
    base = saved_row(existing, row) || struct(join_schema)
    row = reconcile(row, base, block_tree: true)
    row = Map.put(row, "block", put_source(row["block"], join_schema))
    join_schema.changeset(base, row, user.id, true)
  end

  defp format(%{format_version: 1, payload: %{"main" => main, "blocks" => blocks}}) when is_map(main) and is_map(blocks),
    do: :ok

  defp format(_), do: {:error, "This recovery copy uses an unsupported format. Its contents are still available below."}

  defp schema_version(draft, schema) do
    if draft.schema_version == Brando.Blueprint.Snapshot.get_current_version(schema),
      do: :ok,
      else:
        {:error,
         "The entry schema changed since this copy was saved. You can copy its contents below or open a clean editor."}
  end

  # Only identities that still belong to the current association may survive.
  # Removed rows become new rows; owner FKs and migration stamps are server-owned.
  # In a block field's rows (`block_tree: true`) `module_id`, `block_id` and
  # `table_row_id` are owners (a var's module or block, a join row's block)
  # except on the block itself; elsewhere they can be what a row holds, such
  # as the module a module set picks.
  def reconcile(params, base, opts \\ [])

  def reconcile(params, %schema{} = base, opts) when is_map(params) do
    owners =
      if opts[:block_tree] && schema != Brando.Content.Block, do: ["module_id", "block_id", "table_row_id"], else: []

    associations = schema.__schema__(:associations)
    embeds = schema.__schema__(:embeds)
    fields = schema.__schema__(:fields) ++ schema.__schema__(:virtual_fields) ++ associations
    allowed = Enum.map(fields, &to_string/1)

    params
    |> Map.take(allowed)
    |> Map.drop(owners)
    |> Map.drop([
      "creator_id",
      "parent_id",
      "entry_id",
      "module_version",
      "source",
      "deleted_at",
      "password",
      "password_confirmation",
      "password_hash"
    ])
    |> Enum.reduce(%{}, fn {key, value}, acc ->
      field = Enum.find(fields, &(to_string(&1) == key))

      value =
        cond do
          field in associations ->
            reconcile_relation(value, Map.get(base, field), schema.__schema__(:association, field), opts)

          field in embeds ->
            value

          key == "id" ->
            base.id

          true ->
            value
        end

      Map.put(acc, key, value)
    end)
  end

  # Unresolved ids retained by Params.preserve_invalid/2 are still ids.
  defp reconcile_relation(ids, _current, %Ecto.Association.ManyToMany{}, _opts), do: ids

  defp reconcile_relation(rows, current, %{queryable: schema}, opts) when is_list(rows) do
    current = if is_list(current), do: current, else: []

    Enum.flat_map(rows, fn params ->
      base = Enum.find(current, &(Map.get(&1, :id) && to_string(&1.id) == to_string(params["id"])))

      # a block kept as it is saved (`Modules.check/3`) only where the base holds it
      if Modules.kept?(params) and not saved_block?(base, params),
        do: [],
        else: [params |> named(schema, base) |> reconcile(base || struct(schema), opts)]
    end)
  end

  defp reconcile_relation(params, current, %{queryable: schema}, opts) when is_map(params) do
    base = if is_struct(current, schema), do: current, else: struct(schema)
    reconcile(params, base, opts)
  end

  defp reconcile_relation(value, _current, _schema, _opts), do: value

  # A picture whose row is gone comes back under the name it had
  defp named(params, GalleryObject, nil), do: Map.put(params, "uid", GalleryObject.name(params))
  defp named(params, _schema, _base), do: params

  # A block kept as it is saved (`Modules.check/3`) has no children in its
  # params, and gets none: an empty list would replace its saved subtree.
  defp put_source(block, source) do
    block = Map.put(block, "source", to_string(source))

    case block do
      %{"children" => children} when is_list(children) ->
        Map.put(block, "children", Enum.map(children, &put_source(&1, source)))

      _ ->
        block
    end
  end
end
