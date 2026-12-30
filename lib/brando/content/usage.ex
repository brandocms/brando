defmodule Brando.Content.Usage do
  @moduledoc """
  Where media is used: which entries show an image, a video, a gallery or a
  file — and where a form is, which blocks hold in a form variable. The admin shows it beside each asset so an editor can recognise what
  they are looking at and see what is safe to remove.

  Media is used from:

    * blocks — a block's refs and vars, credited to the entry that owns the
      block (see `Brando.Content.BlockReferences`)
    * page vars and global set vars
    * galleries — the images and videos among a gallery's objects
    * fields — a Blueprint's asset field of the kind, such as `cover_id`

  Lookups take the ids of one page of assets at a time, so a listing costs a
  handful of queries rather than a few per row.

  `list/2`, `list_combined/2` and `put/2` are for showing to someone: with
  group authorization they name only the entries the current scope may read,
  and end the list with `%{hidden: count}` for the others, so the asset still
  reads as used. `labels/1`, `used_ids/1` and `owners/2` are for deciding what
  is used, and answer for every entry. `list_owners/2` is `list/2` with
  `owners/2`'s answer: the entries showing a gallery instead of the gallery.

  A row of a table without an `:id`, as a join of two others, uses its assets
  too. It is `{schema, nil}`, named by its schema and without a link.
  """

  import Ecto.Query

  alias Brando.Authorization.Boundary
  alias Brando.Content.BlockReferences

  @type kind :: :image | :video | :gallery | :file | :form
  @type usage :: %{
          label: String.t(),
          url: String.t() | nil,
          type: String.t(),
          cover: String.t() | nil,
          status: atom() | nil,
          language: atom() | nil
        }
  @type entry :: {module(), integer() | nil}
  @type hidden :: %{hidden: pos_integer()}

  @kinds [:image, :video, :gallery, :file, :form]
  @gallery Module.concat(["Brando", "Galleries", "Gallery"])
  @gallery_object Module.concat(["Brando", "Galleries", "GalleryObject"])
  @page Module.concat(["Brando", "Pages", "Page"])
  @global_set Module.concat(["Brando", "Sites", "GlobalSet"])

  @doc """
  Where each of `ids` is used. Returns `%{id => [usage]}`, sorted by label,
  then `%{hidden: count}` when the viewer may not read some of the entries
  (see the moduledoc). Ids used nowhere are left out.
  """
  @spec list(kind(), [integer()]) :: %{optional(integer()) => [usage() | hidden()]}
  def list(_kind, []), do: %{}

  def list(kind, ids) when kind in @kinds do
    references = references(kind, ids)
    labels = readable_labels(Enum.map(references, &elem(&1, 1)))

    references
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {id, entries} -> {id, shown(entries, labels)} end)
  end

  @doc """
  Where each of `ids` is used, shaped as in `list/2`, but naming the entries
  that show a gallery rather than the gallery, as `owners/3` does.
  """
  @spec list_owners(:image | :video, [integer()]) :: %{optional(integer()) => [usage() | hidden()]}
  def list_owners(kind, ids) when kind in [:image, :video] do
    owners = owners(kind, ids)
    labels = owners |> Map.values() |> List.flatten() |> readable_labels()
    Map.new(owners, fn {id, entries} -> {id, shown(entries, labels)} end)
  end

  @doc """
  Where any of `ids` is used, as one list with each entry once: the same form
  in several languages, for one. Shaped as a list in `list/2`.
  """
  @spec list_combined(kind(), [integer()]) :: [usage() | hidden()]
  def list_combined(_kind, []), do: []

  def list_combined(kind, ids) when kind in @kinds do
    kind |> references(ids) |> Enum.map(&elem(&1, 1)) |> describe()
  end

  @doc """
  What to show of `{schema, entry_id}` entries, each once: shaped as a list
  in `list/2`.
  """
  @spec describe([entry()]) :: [usage() | hidden()]
  def describe(entries) do
    entries = Enum.uniq(entries)
    shown(entries, readable_labels(entries))
  end

  @doc "Splits a list from `list/2` into the entries it names and how many it hides."
  @spec split([usage() | hidden()]) :: {[usage()], non_neg_integer()}
  def split(usages) do
    {hidden, named} = Enum.split_with(usages, &Map.has_key?(&1, :hidden))
    {named, hidden |> Enum.map(& &1.hidden) |> Enum.sum()}
  end

  # What `labels/1` says of the entries the current scope may read.
  defp readable_labels(entries) do
    entries |> Boundary.readable_entries() |> MapSet.to_list() |> labels()
  end

  defp shown(entries, labels) do
    {named, hidden} = Enum.split_with(entries, &Map.has_key?(labels, &1))
    usages = named |> Enum.map(&Map.fetch!(labels, &1)) |> Enum.sort_by(&String.downcase(&1.label))

    if hidden == [], do: usages, else: usages ++ [%{hidden: length(hidden)}]
  end

  @doc """
  Puts each entry's usage in its `:usage` field. A listing's `decorate`, so
  one page costs one lookup.
  """
  @spec put([struct()], kind()) :: [struct()]
  def put(entries, kind) do
    usage = list(kind, Enum.map(entries, & &1.id))
    Enum.map(entries, &Map.put(&1, :usage, Map.get(usage, &1.id, [])))
  end

  @doc """
  The ids of every asset of `kind` that is used somewhere, for listing the
  unused ones, which the libraries offer to delete. It errs towards "used":
  an entry in the trash still uses its assets, so restoring it finds them,
  and so does an editor's unsaved copy of an entry (its recovery draft),
  where a block or field holds the asset, and a module's or table
  template's default value, which every new block copies.
  """
  @spec used_ids(kind()) :: [integer()]
  def used_ids(kind) when kind in @kinds do
    kind
    |> references(:all, include_deleted: true)
    |> Enum.map(&elem(&1, 0))
    |> Kernel.++(in_drafts(kind))
    |> Kernel.++(in_defaults(kind))
    |> Enum.uniq()
  end

  @doc """
  Whether asset `id` of `kind` is used anywhere `used_ids/1` looks: by an
  entry, in the trash too, a gallery, a page or global set variable, a
  recovery draft, or a module's or table template's default. For one asset,
  without listing every used one.
  """
  @spec used?(kind(), integer()) :: boolean()
  def used?(kind, id) when kind in @kinds and is_integer(id) do
    references(kind, [id], include_deleted: true) != [] or in_defaults(kind, [id]) != [] or id in in_drafts(kind)
  end

  @doc """
  Whether anything but one field uses asset `id` of `kind`, for a write that
  deletes the asset with the field. The field is `{schema, foreign_key,
  entry_id}`: another field of the same entry counts, as every other place
  `used?/2` looks but an editor's unsaved copy does.
  """
  @spec used_elsewhere?(kind(), integer(), {module(), atom(), integer()}) :: boolean()
  def used_elsewhere?(kind, id, {_, _, _} = field) when kind in @kinds do
    opts = [include_deleted: true]

    fields =
      for {schema, foreign_key} <- asset_fields(kind),
          {_, entry_id} <- field_references(schema, foreign_key, [id], opts),
          do: {schema, foreign_key, entry_id}

    Enum.any?(fields, &(&1 != field)) or in_blocks(kind, [id], opts) != [] or in_vars(kind, [id], opts) != [] or
      in_galleries(kind, [id]) != [] or in_defaults(kind, [id]) != []
  end

  @doc """
  The entries each of `ids` belongs to, as `%{id => [{schema, entry_id}]}`.
  Unlike `list/2`, a gallery is not an owner: an image or video in one
  belongs to the entries that show the gallery. Ids no entry uses are left
  out. Entries in the trash are left out too, unless `include_deleted: true`.
  """
  @spec owners(kind(), [integer()], keyword()) :: %{optional(integer()) => [entry()]}
  def owners(kind, ids, opts \\ [])
  def owners(_kind, [], _opts), do: %{}

  def owners(kind, ids, opts) when kind in @kinds do
    opts = Keyword.take(opts, [:include_deleted])
    references = references(kind, ids, opts)
    gallery_ids = for {_id, {@gallery, gallery_id}} <- references, uniq: true, do: gallery_id
    gallery_owners = :gallery |> references(gallery_ids, opts) |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    references
    |> Enum.flat_map(fn
      {id, {@gallery, gallery_id}} -> Enum.map(Map.get(gallery_owners, gallery_id, []), &{id, &1})
      reference -> [reference]
    end)
    |> Enum.uniq()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc """
  The entries that hold any of `ids` in a Blueprint asset field of the kind
  (a project's `cover_id`), out of the trash, as `[{schema, entry_id}]`:
  the subset of `owners/2` that other entries may show through the entry's
  identifier.
  """
  @spec field_owners(:image | :video | :gallery | :file, [integer()]) :: [entry()]
  def field_owners(_kind, []), do: []

  def field_owners(kind, ids) when kind in [:image, :video, :gallery, :file] do
    kind |> in_fields(ids, []) |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
  end

  @doc """
  The owners of the videos, keeping the galleries and the entries holding a
  field separate for cache eviction and datasource lookups. Scans each
  Blueprint field once, including gallery fields.
  """
  def video_owners(ids) do
    ids = List.wrap(ids)
    galleries = for {_, gallery} <- in_galleries(:video, ids), uniq: true, do: gallery
    gallery_ids = Enum.map(galleries, &elem(&1, 1))
    fields = field_owners(:video, ids) ++ field_owners(:gallery, gallery_ids)

    entries =
      for {kind, ids} <- [video: ids, gallery: gallery_ids],
          ids != [],
          {_, entry} <- in_blocks(kind, ids, []) ++ in_vars(kind, ids, []),
          do: entry

    %{galleries: galleries, fields: fields, entries: Enum.uniq(entries ++ fields)}
  end

  @doc """
  Entries selecting an identifier through a datasource or a variable,
  including table cells and page variables. A selection can be declared
  on a different schema from the entries it selects.
  """
  def selecting_identifiers([]), do: []

  def selecting_identifiers(ids) do
    selections = by_ids(from(b in "content_block_identifiers"), :identifier, ids)
    blocks = credit_blocks(selections ++ in_block_vars(:identifier, ids), [])
    for {_, entry} <- blocks ++ in_vars(:identifier, ids, []), uniq: true, do: entry
  end

  @doc """
  Where an entry shows each of `ids`, with what the place keeps of its own:

    * `{id, {:ref, data}}` - a block's ref, with its block data as stored
    * `{id, {:gallery, gallery_id}}` - a gallery holding it (images and
      videos), whether or not an entry shows the gallery
    * `{id, :direct}` - a variable or an asset field, which shows the asset
      as it is

  Only blocks, variables and fields of entries out of the trash count, as in
  `list/2`, but for every entry, as `owners/2` does.
  """
  @spec placements(:image | :video | :gallery, [integer()]) :: [
          {integer(), :direct | {:ref, map()} | {:gallery, integer()}}
        ]
  def placements(_kind, []), do: []

  def placements(kind, ids) when kind in [:image, :video, :gallery] do
    refs =
      from(r in "content_refs", where: not is_nil(r.block_id), select: {field(r, ^fk(kind)), r.block_id, r.data})
      |> where_ids(fk(kind), ids)
      |> Brando.Repo.all()

    shown_blocks =
      refs
      |> Enum.map(&elem(&1, 1))
      |> Enum.uniq()
      |> BlockReferences.list_entries_for_block_ids()
      |> Enum.flat_map(fn {block_id, entries} -> if entries == [], do: [], else: [block_id] end)
      |> MapSet.new()

    in_refs = for {id, block_id, data} <- refs, MapSet.member?(shown_blocks, block_id), do: {id, {:ref, data || %{}}}

    direct =
      kind
      |> in_block_vars(ids)
      |> credit_blocks([])
      |> Kernel.++(in_vars(kind, ids, []))
      |> Kernel.++(in_fields(kind, ids, []))
      |> Enum.map(&{elem(&1, 0), :direct})

    galleries = for {id, {@gallery, gallery_id}} <- in_galleries(kind, ids), do: {id, {:gallery, gallery_id}}

    Enum.uniq(in_refs ++ direct ++ galleries)
  end

  @doc """
  What each `{schema, entry_id}`'s label does not say, by key: `%{id,
  language, deleted_at}`, each where its schema has the field. Entries in
  the trash are included; an entry gone, or without an id, is left out.
  """
  @spec states([entry()]) :: %{optional(entry()) => map()}
  def states(entries) do
    entries
    |> with_id()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.flat_map(fn {schema, ids} ->
      fields = Enum.filter([:id, :language, :deleted_at], &(&1 in schema.__schema__(:fields)))

      from(e in schema, where: e.id in ^ids, select: map(e, ^fields))
      |> Brando.Repo.all()
      |> Enum.map(&{{schema, &1.id}, &1})
    end)
    |> Map.new()
  end

  @doc "What to call each `{schema, entry_id}`: its title, admin URL, type, cover and status."
  @spec labels([entry()]) :: %{optional(entry()) => usage()}
  def labels(entries) do
    entries = Enum.uniq(entries)

    identifiers =
      entries
      |> with_id()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.flat_map(fn {schema, ids} ->
        from(i in Brando.Content.Identifier, where: i.schema == ^schema and i.entry_id in ^ids)
        |> Brando.Repo.all()
        |> Enum.map(&{{schema, &1.entry_id}, &1})
      end)
      |> Map.new()

    titles = entries |> with_id() |> Enum.reject(&Map.has_key?(identifiers, &1)) |> titles()

    Map.new(entries, fn entry -> {entry, usage(entry, Map.get(identifiers, entry), Map.get(titles, entry))} end)
  end

  defp with_id(entries), do: Enum.reject(entries, fn {_schema, id} -> is_nil(id) end)

  defp usage({schema, id}, identifier, named) do
    type = singular(schema)

    %{
      label: usage_label(identifier || (named && named.title), type, id),
      url: admin_url(schema, id),
      type: type,
      cover: identifier && identifier.cover,
      status: identifier && identifier.status,
      language: if(identifier, do: identifier.language, else: named && named.language)
    }
  end

  defp usage_label(source, type, id) do
    case source do
      %{title: title} = identifier when is_binary(title) and title != "" ->
        Brando.Content.Identifier.title_text(identifier)

      title when is_binary(title) and title != "" ->
        URI.decode(title)

      _ ->
        placeholder(type, id)
    end
  end

  defp placeholder(type, nil), do: type
  defp placeholder(type, id), do: "#{type} ##{id}"

  @doc """
  Whether `labels/1` named `entry` by its type and id, for want of a title:
  a label that says nothing of what the entry is.
  """
  @spec untitled?(entry(), usage()) :: boolean()
  def untitled?({_schema, id}, %{label: label, type: type}), do: label == placeholder(type, id)

  # {asset_id, {schema, entry_id}} for every place the assets are used.
  # `include_deleted: true` counts entries in the trash as users too.
  defp references(kind, ids, opts \\ [])
  defp references(_kind, [], _opts), do: []

  defp references(kind, ids, opts) do
    Enum.uniq(
      in_blocks(kind, ids, opts) ++ in_vars(kind, ids, opts) ++ in_galleries(kind, ids) ++ in_fields(kind, ids, opts)
    )
  end

  # A form is only ever in a variable, of a block or of a block's table row.
  defp in_blocks(:form, ids, opts) do
    :form |> in_block_vars(ids) |> Enum.uniq() |> credit_blocks(opts)
  end

  defp in_blocks(kind, ids, opts) do
    (by_ids(from(r in "content_refs", where: not is_nil(r.block_id)), kind, ids) ++ in_block_vars(kind, ids))
    |> Enum.uniq()
    |> credit_blocks(opts)
  end

  # {id, block_id} for each variable of a block, or of a row of a table
  # block, holding the asset: a "Downloads" table's files are in its rows.
  defp in_block_vars(kind, ids) do
    from(v in "content_vars",
      left_join: row in "content_table_rows",
      on: row.id == v.table_row_id,
      where: not is_nil(v.block_id) or not is_nil(row.block_id),
      select: {field(v, ^fk(kind)), coalesce(v.block_id, row.block_id)}
    )
    |> where_ids(fk(kind), ids)
    |> Brando.Repo.all()
  end

  # {id, block_id} to {id, entry}, for the entries owning the blocks.
  defp credit_blocks(rows, opts) do
    entries =
      rows
      |> Enum.map(&elem(&1, 1))
      |> Enum.uniq()
      |> BlockReferences.list_entries_for_block_ids(include_deleted: opts[:include_deleted] == true)

    for {id, block_id} <- rows, entry <- Map.get(entries, block_id, []), do: {id, entry}
  end

  # Ids of `kind` in the current site's unsaved work (`Brando.Drafts`: whole
  # copies, and the edits of open drafts with what goes with them): any
  # `<kind>_id` key, as block refs and variables have, or the foreign key of
  # a Blueprint field of the kind. One strict walk of each stored map; the
  # keys are field names, safe in a regex.
  defp in_drafts(kind) do
    keys = Enum.uniq([to_string(fk(kind)) | Enum.map(asset_fields(kind), &to_string(elem(&1, 1)))])

    path =
      ~s{strict $.** ? (@.type() == "object").keyvalue() ? (@.key like_regex "^(#{Enum.join(keys, "|")})$").value}

    # Shared tables: every site's work is in `public`, told apart by scope
    scope = Brando.Drafts.scope()

    copies =
      from(d in "entry_drafts",
        where: d.scope == ^scope and is_nil(d.discarded_at) and is_nil(d.resolved_at),
        select: %{held: d.payload}
      )

    open = from(d in "entry_recovery_drafts", where: d.scope == ^scope and d.status == "open")
    payloads = from(d in open, select: %{held: d.payload})
    edits = from(e in "entry_recovery_edits", join: d in ^open, on: d.id == e.draft_id, select: %{held: e.value})
    held = copies |> union_all(^payloads) |> union_all(^edits)

    from(h in subquery(held),
      select: fragment("jsonb_path_query(?, (?::text)::jsonpath) #>> '{}'", h.held, ^path),
      distinct: true
    )
    |> Brando.Repo.all(prefix: "public")
    |> Enum.flat_map(&draft_id/1)
  end

  # Ids of `kind` set as a default: on a module's variables or refs, or a
  # table template's variables. Not entries, so not in "Used in".
  defp in_defaults(kind, ids \\ :all) do
    vars =
      from(v in "content_vars",
        where: not is_nil(v.module_id) or not is_nil(v.table_template_id),
        select: field(v, ^fk(kind))
      )

    refs =
      if kind in [:image, :video, :file, :gallery],
        do: [from(r in "content_refs", where: not is_nil(r.module_id), select: field(r, ^fk(kind)))],
        else: []

    [vars | refs]
    |> Enum.flat_map(&(&1 |> where_ids(fk(kind), ids) |> Brando.Repo.all()))
  end

  defp in_vars(kind, ids, opts) do
    pages = by_ids(from(v in "content_vars", where: not is_nil(v.page_id)), kind, ids, :page_id)
    pages = if opts[:include_deleted], do: pages, else: out_of_trash(pages)
    sets = by_ids(from(v in "content_vars", where: not is_nil(v.global_set_id)), kind, ids, :global_set_id)

    Enum.map(pages, fn {id, page_id} -> {id, {@page, page_id}} end) ++
      Enum.map(sets, fn {id, set_id} -> {id, {@global_set, set_id}} end)
  end

  # The {id, page_id} rows whose page is not in the trash.
  defp out_of_trash([]), do: []

  defp out_of_trash(rows) do
    page_ids = rows |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    kept =
      from(p in "pages", where: p.id in ^page_ids and is_nil(p.deleted_at), select: p.id)
      |> Brando.Repo.all()
      |> MapSet.new()

    Enum.filter(rows, &MapSet.member?(kept, elem(&1, 1)))
  end

  defp in_galleries(kind, ids) when kind in [:image, :video] do
    from(o in @gallery_object, select: {field(o, ^fk(kind)), o.gallery_id}, distinct: true)
    |> where_ids(fk(kind), ids)
    |> Brando.Repo.all()
    |> Enum.map(fn {id, gallery_id} -> {id, {@gallery, gallery_id}} end)
  end

  defp in_galleries(_kind, _ids), do: []

  defp draft_id(value) do
    case value && Integer.parse(value) do
      {id, ""} -> [id]
      _ -> []
    end
  end

  defp in_fields(kind, ids, opts) do
    for {schema, foreign_key} <- asset_fields(kind),
        {id, entry_id} <- field_references(schema, foreign_key, ids, opts),
        do: {id, {schema, entry_id}}
  end

  defp field_references(schema, foreign_key, ids, opts) do
    fields = schema.__schema__(:fields)

    query =
      if :id in fields,
        do: from(e in schema, select: {field(e, ^foreign_key), e.id}),
        else: from(e in schema, select: {field(e, ^foreign_key), nil})

    query =
      if :deleted_at in fields and !opts[:include_deleted],
        do: where(query, [e], is_nil(e.deleted_at)),
        else: query

    query |> where_ids(foreign_key, ids) |> Brando.Repo.all()
  end

  # Every Blueprint field holding an asset of `kind`, as {schema, foreign_key}.
  # Blueprints do not change while the system runs, so this is worked out
  # once per schema prefix: a site's environment has its own tables, and its
  # migrations can run ahead of or behind `public`'s.
  defp asset_fields(kind) do
    key = {__MODULE__, :asset_fields, Brando.Tenant.current_prefix()}

    fields =
      case :persistent_term.get(key, nil) do
        nil ->
          fields = collect_asset_fields()
          :persistent_term.put(key, fields)
          fields

        fields ->
          fields
      end

    Map.get(fields, kind, [])
  end

  defp collect_asset_fields do
    (Brando.Blueprint.app_blueprints(Brando.RuntimeConfig.get(:otp_app)) ++ Brando.Blueprint.brando_blueprints())
    |> Enum.uniq()
    |> Enum.filter(&is_binary(&1.__schema__(:source)))
    |> Enum.flat_map(fn schema ->
      for asset <- Brando.Blueprint.Assets.__assets__(schema),
          asset.type in @kinds,
          foreign_key = :"#{asset.name}_id",
          foreign_key in schema.__schema__(:fields),
          do: {asset.type, {schema, foreign_key}}
    end)
    |> only_existing_columns()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  # A Blueprint can declare a field its table does not have yet (a pending
  # migration); asking for that column would fail the whole lookup. Each
  # table is checked where `Brando.Repo` will query it: the current tenant's
  # schema, or `public` for a shared table and without tenancy.
  defp only_existing_columns(fields) do
    prefix = Brando.Tenant.current_prefix()

    existing =
      Ecto.Adapters.SQL.query!(
        Brando.RuntimeConfig.get(:repo_module),
        """
        SELECT table_schema, table_name, column_name FROM information_schema.columns
        WHERE table_schema IN (current_schema(), 'public', coalesce($1::text, current_schema()))
        """,
        [prefix]
      ).rows
      |> MapSet.new(fn [table_schema, table, column] -> {table_schema, table, column} end)

    {:ok, %{rows: [[current]]}} =
      Ecto.Adapters.SQL.query(Brando.RuntimeConfig.get(:repo_module), "SELECT current_schema()", [])

    Enum.filter(fields, fn {_kind, {schema, foreign_key}} ->
      table_schema = if schema.__schema__(:prefix) == "public", do: "public", else: prefix || current
      MapSet.member?(existing, {table_schema, schema.__schema__(:source), to_string(foreign_key)})
    end)
  end

  defp by_ids(query, kind, ids, via \\ :block_id) do
    query
    |> select([q], {field(q, ^fk(kind)), field(q, ^via)})
    |> where_ids(fk(kind), ids)
    |> Brando.Repo.all()
  end

  defp where_ids(query, foreign_key, :all), do: where(query, [q], not is_nil(field(q, ^foreign_key)))
  defp where_ids(query, foreign_key, ids), do: where(query, [q], field(q, ^foreign_key) in ^ids)

  defp fk(kind), do: :"#{kind}_id"

  # An entry without an identifier is named by its title field (a video), or
  # its label when it has no title (a global set), in its language if it has one.
  defp titles(entries) do
    entries
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.flat_map(fn {schema, ids} ->
      case Enum.find([:title, :label], &(schema.__schema__(:type, &1) in [:string, :text])) do
        nil -> []
        title -> named(schema, ids, title)
      end
    end)
    |> Map.new()
  end

  defp named(schema, ids, title) do
    language = if :language in schema.__schema__(:fields), do: [:language], else: []

    from(e in schema, where: e.id in ^ids, select: map(e, ^[:id, title | language]))
    |> Brando.Repo.all()
    |> Enum.map(&{{schema, &1.id}, %{title: Map.fetch!(&1, title), language: &1[:language]}})
  end

  defp singular(schema) do
    Brando.Blueprint.get_singular(schema)
  rescue
    _ -> schema |> Module.split() |> List.last()
  end

  defp admin_url(_schema, nil), do: nil

  defp admin_url(schema, id) do
    schema.__admin_route__(:update, [id])
  rescue
    _ -> nil
  end
end
