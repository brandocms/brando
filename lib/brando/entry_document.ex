defmodule Brando.EntryDocument do
  @moduledoc """
  A stored version of an entry: a revision, a synchronized translation's
  pending version, or what an applied proposal replaced. Only this module
  writes and reads them.

  A document is the entry's own structs, holding what the entry owns: its
  fields, its rows and galleries, and its blocks. A record it only refers to (a
  block's module, a picture's image, another entry) is in it by its id, and
  `with_references/1` loads those as they are now.

  ## What a document says of a key

    * Without the key it says nothing: the schema got the field or the list
      after the version was stored. A restore keeps what the entry has, and a
      comparison leaves it out. A relation of the entry's own that is
      `Ecto.Association.NotLoaded` (only in a version from before documents)
      says as little of that record, and nothing of the others of its schema. One
      whose key is nil is read as `nil`: the version says that there was none.
    * `nil` and `[]` say that the entry had none. A restore clears it.
    * A value its field no longer takes, such as an option removed since, is as
      it was stored. The cast refuses it and names the field.

  So read one with `Map.get/2` or `Map.fetch/2`: dot access on a key it does not
  have raises. A key whose field is gone is ignored.

  ## Bytes

      "brando:entry" <> <<1>> <> sha256(term) <> term

  `term` is the document as a compressed Erlang term: its values stay as they
  are, so a decimal keeps its scale and a tuple stays one. A release from before
  documents cannot decode the prefix, and refuses the version as unreadable. One
  that meets a later format than it knows answers
  `{:error, {:newer_format, version}}`.

  Versions from before documents are plain terms, with every record they refer
  to embedded. They are read as documents too, and never written again.

  `store/2` still writes those plain terms, unless `config :brando,
  store_entry_documents: true` is set. Every node, worker and importer has to
  run a release that reads documents before one of them writes any: see "The
  stored format" in the revisions guide.
  """

  alias Brando.Blueprint.Sensitive
  alias Brando.Captions
  alias Brando.Content.Block
  alias Brando.Content.TableRow
  alias Brando.Content.Transfer.EntryCodec
  alias Brando.Content.Var
  alias Brando.Drafts.Params
  alias Brando.EntryDocument.References
  alias Brando.Galleries.Gallery
  alias Brando.Galleries.GalleryObject
  alias Brando.HTML.Tree
  alias Brando.RichText
  alias Brando.Utils
  alias Brando.Villain.Blocks
  alias Ecto.Association.BelongsTo
  alias Ecto.Association.ManyToMany
  alias Ecto.Association.NotLoaded

  @prefix "brando:entry"
  @format 1

  # In front of a version from another installation that could not be rewritten.
  # No release has read it: it is no term, and has no format.
  @foreign "brando:foreign"

  # What a term may grow to when it is decoded with names this release lacks
  @max_term_bytes 64 * 1024 * 1024

  @type problem :: :invalid_snapshot | :foreign | {:newer_format, pos_integer()}

  @doc """
  Turns `entry` into the bytes a revision, a pending version or a receipt keeps, and
  a list of entries of one schema into those of each, with their rows read together.

  A document (`encode/2`, with `opts`) when the site writes them, else a plain term
  of the entry as it is given, or as `own/2` has it with `withhold: true`.
  """
  @spec store(struct(), keyword()) :: binary()
  @spec store([struct()], keyword()) :: [binary()]
  def store(entry, opts \\ [])

  def store(entries, opts) when is_list(entries) do
    entries = if documents?(), do: EntryCodec.preload(entries), else: entries
    Enum.map(entries, &store(&1, opts))
  end

  def store(%_{} = entry, opts) do
    cond do
      documents?() -> encode(entry, opts)
      opts[:withhold] -> entry |> own(opts) |> Utils.term_to_binary()
      true -> Utils.term_to_binary(entry)
    end
  end

  defp documents?, do: Brando.config(:store_entry_documents) == true

  @doc """
  Encodes `entry` as a document. What it owns and does not have loaded is
  loaded; the records it refers to are left out.

  With `withhold: true` it leaves out the fields a Blueprint redacts, and
  passwords.

  Raises `ArgumentError` for a value that is not data (a function, a pid or a
  reference in a type of the site's own), naming its field.
  """
  @spec encode(struct(), keyword()) :: binary()
  def encode(%_{} = entry, opts \\ []) do
    document = entry |> EntryCodec.preload() |> own(opts)

    if path = path_to_live_value(document) do
      raise ArgumentError, "#{Enum.join(path, ".")} of #{inspect(entry.__struct__)} holds a value that cannot be stored"
    end

    pack(document, @format)
  end

  # Every other term is read back as it was written. A pid is the same when it is
  # decoded here and now, and means nothing later.
  defp path_to_live_value(value) when is_function(value) or is_pid(value) or is_reference(value) or is_port(value),
    do: []

  defp path_to_live_value(%_{} = struct), do: struct |> Map.from_struct() |> path_to_live_value()

  defp path_to_live_value(map) when is_map(map),
    do: Enum.find_value(map, fn {key, value} -> live_under(value, key) || live_under(key, key) end)

  defp path_to_live_value([head | tail]), do: path_to_live_value(head) || path_to_live_value(tail)
  defp path_to_live_value(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> path_to_live_value()
  defp path_to_live_value(_value), do: nil

  defp live_under(value, key), do: with(path when is_list(path) <- path_to_live_value(value), do: [inspect(key) | path])

  @doc """
  Reads the document stored for the entry `id` of `schema`, or without those,
  whichever entry's it is.

  `:invalid_snapshot` for bytes that are damaged or another entry's, `:foreign` for
  a version an import could not make this installation's (`seal/1`).
  """
  @spec decode(binary()) :: {:ok, struct()} | {:error, problem()}
  def decode(binary) do
    case read(binary) do
      {:ok, _format, %_{} = term} -> {:ok, own(term)}
      {:ok, _format, _term} -> {:error, :invalid_snapshot}
      {:error, problem} -> {:error, problem}
    end
  end

  @spec decode(binary(), module() | String.t(), term()) :: {:ok, struct()} | {:error, problem()}
  def decode(binary, schema, id) do
    case decode(binary) do
      {:ok, %{__struct__: module, id: ^id} = document} ->
        if to_string(module) == to_string(schema), do: {:ok, document}, else: {:error, :invalid_snapshot}

      {:ok, _document} ->
        {:error, :invalid_snapshot}

      {:error, problem} ->
        {:error, problem}
    end
  end

  @doc """
  The term in `binary` as it was written, with its format: `0` for one from before
  documents, with the records it embeds. For what goes through every stored
  version, whatever is in it; anyone else decodes the document.

  A term names the fields and options of its time, and those a later release
  removed are no atoms there. They are created, for a term this installation
  stored. Bytes from elsewhere are read with `trusted: false`, which refuses them.
  """
  @spec read(binary(), keyword()) :: {:ok, non_neg_integer(), term()} | {:error, problem()}
  def read(binary, opts \\ [])

  def read(<<@prefix, @format, digest::binary-size(32), term::binary>>, opts) do
    if :crypto.hash(:sha256, term) == digest, do: decode_term(term, @format, opts), else: {:error, :invalid_snapshot}
  end

  def read(<<@prefix, format, _rest::binary>>, _opts) when format > @format, do: {:error, {:newer_format, format}}
  def read(<<131, _rest::binary>> = term, opts), do: decode_term(term, 0, opts)
  def read(<<@foreign, _rest::binary>>, _opts), do: {:error, :foreign}
  def read(_binary, _opts), do: {:error, :invalid_snapshot}

  defp decode_term(term, format, opts) do
    if Keyword.get(opts, :trusted, true),
      do: {:ok, format, decode_own(term)},
      else: {:ok, format, Utils.binary_to_term(term)}
  rescue
    ArgumentError -> {:error, :invalid_snapshot}
  end

  defp decode_own(term) do
    :erlang.binary_to_term(term, [:safe])
  rescue
    error in ArgumentError ->
      if decoded_size(term) <= @max_term_bytes,
        do: Plug.Crypto.non_executable_binary_to_term(term),
        else: reraise(error, __STACKTRACE__)
  end

  # A compressed term (tag 80) says how large it is
  defp decoded_size(<<131, 80, size::32, _rest::binary>>), do: size
  defp decoded_size(term), do: byte_size(term)

  @doc """
  `binary`, from another installation, with what `fun` returns for the term it
  holds, in the format it was written in. The same bytes if that is no other term.

  One it cannot read is not one of this installation's either: store `seal/1` of
  it, or it is read as such later.
  """
  @spec rewrite(binary(), (term() -> term())) :: {:ok, binary()} | {:error, problem()}
  def rewrite(binary, fun) do
    with {:ok, format, term} <- read(binary, trusted: false) do
      case fun.(term) do
        ^term -> {:ok, binary}
        changed -> {:ok, pack(changed, format)}
      end
    end
  end

  @doc """
  `binary`, from another installation, as every reader refuses it for good
  (`:foreign`), also one that would trust what is stored here, and one of a later
  release. The bytes follow the mark, unread.
  """
  @spec seal(binary()) :: binary()
  def seal(<<@foreign, _rest::binary>> = binary), do: binary
  def seal(binary), do: @foreign <> binary

  defp pack(term, 0), do: Utils.term_to_binary(term)

  defp pack(document, format) do
    term = Utils.term_to_binary(document)
    <<@prefix, format, :crypto.hash(:sha256, term)::binary, term::binary>>
  end

  @doc """
  `entry` as a document holds it: without the records it refers to. A variable
  typed `html`, as before 0.55, is `rich_text`, and a gallery that wasn't loaded
  where the record names none is `nil`. Variables that had the key of another one
  in their block or table row have the one that `brando_262` gave them.
  `withhold: true` as `encode/2`.
  """
  @spec own(struct(), keyword()) :: struct()
  def own(%schema{} = record, opts \\ []), do: own(record, opts, shapes(schema, opts, %{}))

  defp own(%schema{} = record, opts, shapes) do
    case Map.get_lazy(shapes, schema, fn -> shape(schema, opts) end) do
      nil ->
        record

      shape ->
        own = if shape.blueprint?, do: shape.relations, else: own_relations(record)

        record
        |> Map.drop(shape.withheld ++ (shape.associations -- own))
        |> Map.merge(for {name, key} <- shape.parents, names_none?(record, name, key), into: %{}, do: {name, nil})
        |> map_values(&own_value(&1, opts, shapes))
        |> name_collections(shape.collections)
        |> name_repeated_keys()
        |> rename_html()
    end
  end

  # What `own/3` asks of each schema a record of `schema` can own, once for all of
  # their records
  defp shapes(schema, _opts, shapes) when is_map_key(shapes, schema), do: shapes

  defp shapes(schema, opts, shapes) do
    shape = shape(schema, opts)

    related =
      if shape, do: Enum.map(shape.relations ++ schema.__schema__(:embeds), &relation(schema, &1).related), else: []

    Enum.reduce(related, Map.put(shapes, schema, shape), &shapes(&1, opts, &2))
  end

  defp shape(schema, opts) do
    if schema?(schema) do
      relations = relations(schema)
      keys = if opts[:withhold], do: schema |> struct() |> Map.keys(), else: []

      %{
        blueprint?: Brando.Blueprint.blueprint?(schema),
        associations: schema.__schema__(:associations),
        relations: relations,
        parents: for(name <- relations, %BelongsTo{owner_key: key} <- [relation(schema, name)], do: {name, key}),
        collections: collections(schema),
        withheld: Enum.filter(keys, &Sensitive.field?(schema, &1))
      }
    end
  end

  # A module's refs are put in a new block without their galleries loaded
  # (`Blocks.new_module_refs/1`), and a save that inserts one doesn't load them
  defp names_none?(record, name, key), do: match?(%{^name => %NotLoaded{}, ^key => nil}, record)

  defp own_value([%_{} | _] = rows, opts, shapes), do: Enum.map(rows, &own(&1, opts, shapes))
  defp own_value(%_{} = value, opts, shapes), do: own(value, opts, shapes)
  defp own_value(value, _opts, _shapes), do: value

  # Of the variables with one key the last one prints, and keeps it
  defp name_repeated_keys(%schema{vars: [_, _ | _] = vars} = record) when schema in [Block, TableRow] do
    keys = Enum.map(vars, & &1.key)

    if Enum.uniq(keys) == keys,
      do: record,
      else: %{record | vars: vars |> Enum.reverse() |> Enum.reduce([], &with_own_key(&1, &2, keys))}
  end

  defp name_repeated_keys(record), do: record

  defp with_own_key(%{key: key} = var, after_it, keys) do
    taken = Enum.map(after_it, & &1.key)
    if key && key in taken, do: [%{var | key: free_key(key, keys ++ taken)} | after_it], else: [var | after_it]
  end

  defp free_key(key, taken), do: hd(Enum.map(2..(length(taken) + 2), &"#{key}__#{&1}") -- taken)

  defp rename_html(%Var{type: :html} = var), do: %{var | type: :rich_text}
  defp rename_html(record), do: record

  defp collections(schema),
    do: Enum.filter(relations(schema), &is_struct(schema.__schema__(:association, &1), ManyToMany))

  # The records of a many-to-many are no content of the entry: their ids are
  defp name_collections(record, names) do
    ids = &(&1 |> Enum.map(fn %{id: id} -> %{id: id} end) |> Enum.sort())

    named =
      for name <- names, records when is_list(records) <- [Map.get(record, name)], into: %{}, do: {name, ids.(records)}

    Map.merge(record, named)
  end

  @doc """
  Names the relations that are an entry's own content: rows, galleries, blocks,
  and the ids of a many-to-many. The others of `schema` are records of their own.
  """
  @spec relations(module()) :: [atom()]
  def relations(schema) do
    associations = schema.__schema__(:associations)
    content = content(schema)
    Enum.filter(associations, &(&1 in content)) ++ block_relations(schema, associations)
  end

  defp block_relations(Block, _associations), do: [:children]

  defp block_relations(schema, associations) do
    cond do
      function_exported?(schema, :__blocks_fields__, 0) -> Enum.map(schema.__blocks_fields__(), &:"entry_#{&1.name}")
      # The row that places a block in an entry
      :block in associations and :entry in associations -> [:block]
      true -> []
    end
  end

  @doc """
  The `relations/1` of `record`'s schema. A schema that is no Blueprint does not
  say which of its lists it owns: those it has loaded.
  """
  @spec own_relations(struct()) :: [atom()]
  def own_relations(%schema{} = record) do
    relations = relations(schema)

    if Brando.Blueprint.blueprint?(schema),
      do: relations,
      else: relations ++ Enum.filter(schema.__schema__(:associations) -- relations, &loaded_list?(record, &1))
  end

  defp loaded_list?(%schema{} = record, name),
    do: held?(record, name) and not is_struct(schema.__schema__(:association, name), BelongsTo)

  defp held_relations(record), do: Enum.filter(own_relations(record), &held?(record, &1))

  @doc "Whether `document` says anything of `key`."
  @spec held?(struct(), atom()) :: boolean()
  def held?(document, key) do
    case document do
      %{^key => %NotLoaded{}} -> false
      %{^key => _value} -> true
      _ -> false
    end
  end

  @doc "The fields and relations of its schema that `document` says nothing of (`held?/2`): the entry got them since."
  @spec unsaid(struct()) :: [atom()]
  def unsaid(%schema{} = document),
    do: Enum.reject(schema.__schema__(:fields) ++ relations(schema), &held?(document, &1))

  @doc """
  Whether `document`, a block in one or the params that restore it
  (`Brando.Revisions.restore_params/4`) say anything of what is at `address`:
  names of fields, each row in them as `{name, value}`, a column that names it
  (`{:id, "7"}`, `{"uid", "note"}`). What is restored from it leaves the rest as
  the entry has it. A row that a list lacks is said to be gone, with all there is
  in it, and so is a field of another kind of record than the one it has: a slot
  with a video in it says that there is no picture.
  """
  @spec says?(term(), [atom() | String.t() | {atom() | String.t(), term()}]) :: boolean()
  def says?(rows, [{name, value} | address]) when is_list(rows) do
    row = Enum.find(rows, &(is_map(&1) and value != nil and to_string(Map.get(&1, key(&1, name))) == to_string(value)))
    says?(row, address)
  end

  # A one-to-one field has one row, whatever its id
  def says?(%{} = row, [{_name, _value} | address]), do: says?(row, address)

  def says?(%{} = record, [name | address]) do
    case key(record, name) do
      nil -> of_another_kind?(record, name)
      key -> held?(record, key) and value_says?(Map.get(record, key), address)
    end
  end

  def says?(_value, _address), do: true

  # A map under a field is one value, and none of its keys is a field
  defp value_says?(%{} = map, [name | _address]) when not is_struct(map) and not is_tuple(name), do: true
  defp value_says?(value, address), do: says?(value, address)

  defp of_another_kind?(%schema{}, name), do: not (schema?(schema) and key(struct(schema), name) != nil)
  defp of_another_kind?(_params, _name), do: false

  defp key(record, name), do: record |> Map.keys() |> Enum.find(&(to_string(&1) == to_string(name)))

  @doc """
  `document` as params for a changeset of `entry`: maps with atom keys and the
  values as they are. Without what it does not say (`held?/2`), and without the
  lists `entry` does not have loaded, which nothing can be cast onto.
  """
  @spec to_params(struct(), struct()) :: map()
  def to_params(document, entry), do: document |> own() |> castable(entry) |> Utils.map_from_struct()

  defp castable(%_{} = record, entry) do
    for {key, value} <- Map.from_struct(record),
        held?(record, key) and not match?(%{^key => %NotLoaded{}}, entry),
        into: %{},
        do: {key, castable_rows(value, entry && Map.get(entry, key))}
  end

  defp castable_rows([%_{} | _] = rows, saved), do: Enum.map(rows, &castable_rows(&1, saved))

  defp castable_rows(%schema{} = row, saved) do
    saved = saved_row(row, List.wrap(saved))

    cond do
      not schema?(schema) -> row
      # A picture whose row is gone comes back under the name it had
      schema == GalleryObject and saved == nil -> row |> GalleryObject.named() |> castable(nil)
      true -> castable(row, saved)
    end
  end

  defp castable_rows(value, _saved), do: value

  @doc """
  `record` with the records it only has the id of, and the lists of other
  entries, that a load of the entry has (`Brando.Blueprint.preloads_for/1`), as
  they are now.

  They are read as the viewer may (`Brando.Authorization.Boundary.readable_entries/1`),
  those a record of the entry refers to in turn too, in as many queries however
  many rows have the relation.
  One that is gone, or that the viewer may not read, is `nil`, and its id stays.
  A loaded record that is the one its key names is kept. What a document does
  not say is not added.
  """
  @spec with_references(struct()) :: struct()
  defdelegate with_references(record), to: References, as: :load

  @doc """
  `record` without the loaded records its keys no longer name, once those are
  changed: `with_references/1` loads the ones they do.
  """
  @spec unload_moved(struct()) :: struct()
  defdelegate unload_moved(record), to: References

  @doc """
  `documents` with only what all of them say something of, so that comparing them
  shows no difference where one is from before a field or a list. A key one lacks
  goes from every record of that schema, and a relation that wasn't loaded in one
  from that record, in all of them.
  """
  @spec comparable([struct()]) :: [struct()]
  def comparable(documents) do
    unsaid =
      for %schema{} = record <- Enum.flat_map(documents, &records/1),
          key <- unsaid(record),
          of <- if(is_map_key(record, key), do: names(record), else: [schema]),
          uniq: true,
          do: {of, key}

    unsaid = Enum.group_by(unsaid, &elem(&1, 0), &elem(&1, 1))
    Enum.map(documents, &without_unsaid(&1, unsaid))
  end

  # What a row is found again by, as `saved_row/2` does
  defp names(%schema{} = record), do: for(key <- [:uid, :id], name = Map.get(record, key), do: {schema, key, name})

  # The document and every row and embed in it
  defp records(%schema{} = record) do
    if schema?(schema), do: [record | record |> Map.values() |> Enum.flat_map(&records/1)], else: []
  end

  defp records([%_{} | _] = rows), do: Enum.flat_map(rows, &records/1)
  defp records(_value), do: []

  defp without_unsaid(%schema{} = record, unsaid) do
    record
    |> Map.drop(Enum.flat_map([schema | names(record)], &Map.get(unsaid, &1, [])))
    |> map_values(&without_unsaid(&1, unsaid))
  end

  defp without_unsaid([%_{} | _] = rows, unsaid), do: Enum.map(rows, &without_unsaid(&1, unsaid))
  defp without_unsaid(value, _unsaid), do: value

  @doc """
  `document` with every key of its schemas: what it does not say is as `entry`
  has it, in the row with the same uid or id, and without one as a new record
  has it.
  """
  @spec fill(struct(), struct() | nil) :: struct()
  def fill(%schema{} = document, entry \\ nil) do
    if schema?(schema) do
      entry = if is_struct(entry, schema), do: entry, else: struct(schema, blank(schema))

      rows =
        for name <- relations(schema) ++ schema.__schema__(:embeds), held?(document, name), into: %{} do
          {name, fill_rows(Map.get(document, name), List.wrap(Map.get(entry, name)))}
        end

      entry |> Map.merge(Map.filter(document, fn {key, _value} -> held?(document, key) end)) |> Map.merge(rows)
    else
      document
    end
  end

  defp blank(schema) do
    for name <- relations(schema),
        do: {name, if(match?(%{cardinality: :many}, schema.__schema__(:association, name)), do: [])}
  end

  defp fill_rows([%_{} | _] = rows, saved), do: Enum.map(rows, &fill(&1, saved_row(&1, saved)))
  defp fill_rows(%_{} = row, saved), do: fill(row, saved_row(row, saved))
  defp fill_rows(value, _saved), do: value

  # A block put under another parent is a new row, with the uid it had
  defp saved_row(row, saved), do: Enum.find(saved, &same?(row, &1, :uid)) || Enum.find(saved, &same?(row, &1, :id))

  defp same?(row, saved, key), do: not is_nil(Map.get(row, key)) and Map.get(row, key) == Map.get(saved, key)

  @doc """
  `entry` with everything it owns loaded, in a stable order: rows without an
  order of their own come back from the database in any. The records of a
  many-to-many are named by their ids: they are no content of the entry.
  """
  @spec complete(struct()) :: struct()
  def complete(entry), do: entry |> EntryCodec.preload() |> in_order()

  @doc "`record` with its rows in the order `complete/1` gives them."
  @spec in_order(struct()) :: struct()
  def in_order(%schema{} = record) do
    if schema?(schema),
      do: Enum.reduce(content(schema), name_collections(record, collections(schema)), &order_rows(&2, &1)),
      else: record
  end

  defp order_rows(%schema{} = record, name) do
    case Map.get(record, name) do
      [%_{} | _] = rows -> Map.put(record, name, rows |> Enum.map(&in_order/1) |> sorted(schema, name))
      %_{} = row when not is_struct(row, NotLoaded) -> Map.put(record, name, in_order(row))
      _ -> record
    end
  end

  defp sorted(rows, schema, name) do
    case schema.__schema__(:association, name) do
      # Embedded rows are stored in their order
      nil -> rows
      %{preload_order: [_ | _] = order} when order != [asc: :sequence] -> rows
      _ -> Enum.sort_by(rows, &{Map.get(&1, :sequence), Map.get(&1, :id)})
    end
  end

  @doc "What an entry of `schema` owns beside its fields and its blocks: `relations/1` and embeds."
  @spec content(module()) :: [atom()]
  def content(schema) do
    owned = for {name, _related, _key} <- EntryCodec.owned(schema), do: name
    collections = for {name, _related, _key, :many} <- EntryCodec.references(schema), do: name
    Enum.uniq(owned ++ collections ++ galleries(schema))
  end

  # The gallery an object is in holds it
  defp galleries(GalleryObject), do: []
  defp galleries(schema), do: Enum.filter(schema.__schema__(:associations), &(related(schema, &1) == Gallery))

  defp related(schema, name), do: Map.get(schema.__schema__(:association, name), :related)

  @doc """
  The fields and associations of `entry` that are neither as `snapshot` holds
  them nor, where it holds none, as they were `before`.
  """
  @spec unexpected(struct(), struct(), struct()) :: [atom()]
  def unexpected(%schema{} = entry, snapshot, before) do
    names = [:__struct__ | schema.__schema__(:fields) ++ relations(schema)]
    before |> complete() |> Map.take(names) |> Map.merge(snapshot) |> differing(complete(entry))
  end

  @doc """
  The fields and associations of `expected` that `entry` (`complete/1`) holds
  something else in. What `expected` does not hold is not compared. Rows are, by
  their place and what they hold: one put back is a new row, with new ids.
  """
  @spec differing(struct(), struct()) :: [atom()]
  def differing(%schema{} = expected, %schema{} = entry) do
    {:row, expected} = held(expected, nil)
    {:row, held} = held(entry, nil)

    differing =
      for {name, value} <- expected, not equal?({:row, %{name => value}}, {:row, held}), do: {to_string(name), name}

    differing |> Map.new() |> EntryCodec.without_derived(entry) |> Map.values()
  end

  defp equal?({:row, expected}, {:row, held}),
    do: Enum.all?(expected, fn {name, value} -> is_map_key(held, name) and equal?(value, held[name]) end)

  defp equal?([_ | _] = expected, [_ | _] = held),
    do: length(expected) == length(held) and expected |> Enum.zip(held) |> Enum.all?(fn {a, b} -> equal?(a, b) end)

  defp equal?(expected, held), do: expected == held

  @doc """
  What `record`, a row of the association `holder`, holds, for a comparison: its
  fields and rows by name, tagged `:row`.
  """
  # It decides what undo puts back, whether that worked, and whether the entry was
  # changed since. A difference in what is left out is never told to anyone, and a
  # value read more strictly than a save writes it refuses an undo for nothing.
  # Everything stored counts, except:
  #
  #   * the id of a row and its key to the record that holds it: a row put back
  #     is a new one, in a record that can be new.
  #   * a key to a record that is itself compared, such as a gallery.
  #   * `sequence`, in a list compared in its order: the numbers can differ.
  #   * what each save writes: when and by whom, and who made a record without one
  #     to name (`stamps/1`).
  #   * a `uid` or `sync_uid` it did not have: a save gives it one.
  #   * the HTML a block or a block field is rendered to.
  #   * a block's `datasource`: no save writes it, and nothing reads it.
  #   * how an old value was written, where a save writes it another way
  #     (`written/4`).
  #   * a page's trail (`EntryCodec.without_derived/2`), and all but the ids of
  #     many-to-many records (`complete/1`).
  #
  # A redacted field or a password is not in what a receipt keeps, so undo leaves
  # it as it is, and `source/5` refuses when the proposal changed one. No other
  # field is left out for its name alone, and nothing in a map is: the `id` of a
  # heading and a value called `password` are content.
  @spec held(struct(), term()) :: {:row, map()}
  def held(%schema{} = record, holder) do
    rows = held_relations(record)

    keys =
      for name <- rows,
          %BelongsTo{owner_key: key} <- [schema.__schema__(:association, name)],
          do: key

    left_out = keys ++ place(schema, holder) ++ stamps(schema) ++ unread(schema)

    held =
      for {name, value} <- Map.take(record, (schema.__schema__(:fields) ++ rows) -- left_out),
          not (is_nil(value) and given?(schema, name)),
          into: %{},
          do: {name, record |> written(name, value, holder) |> value(relation(schema, name))}

    {:row, held}
  end

  defp value([%_{} | _] = rows, relation), do: Enum.map(rows, &value(&1, relation))
  defp value(%type{} = value, relation), do: if(schema?(type), do: held(value, relation), else: data(value))
  defp value(value, _relation), do: data(value)

  # As a snapshot holds it, but with every key of a map
  defp data(value) when is_list(value), do: Enum.map(value, &data/1)
  defp data(value) when is_non_struct_map(value), do: Map.new(value, fn {key, value} -> {to_string(key), data(value)} end)
  defp data(value), do: Params.snapshot(value)

  defp relation(schema, name), do: schema.__schema__(:association, name) || schema.__schema__(:embed, name)

  # Which row a record is, where, and which in the order
  defp place(schema, holder) do
    id = with {field, _source, _type} <- schema.__schema__(:autogenerate_id), do: field

    case holder do
      %Ecto.Association.Has{related_key: key} -> if by_sequence?(holder), do: [id, key, :sequence], else: [id, key]
      _ -> [id]
    end
  end

  # Whether the rows are in the order of their `sequence`, as the database gives
  # them or `sorted/3` puts them
  defp by_sequence?(%{cardinality: :one}), do: false
  defp by_sequence?(%{preload_order: [first | _]}), do: first in [:sequence, asc: :sequence]
  defp by_sequence?(_holder), do: true

  defp stamps(schema) do
    creator = if trait?(schema, Brando.Trait.Creator), do: ~w(creator_id updated_by_id edited_at)a, else: []
    meta = if trait?(schema, Brando.Trait.Meta), do: [:content_modified_at], else: []
    [:inserted_at, :updated_at | creator ++ meta]
  end

  defp unread(Brando.Content.Block), do: ~w(rendered_html rendered_at datasource)a

  defp unread(schema) do
    if function_exported?(schema, :__blocks_fields__, 0),
      do: Enum.flat_map(schema.__blocks_fields__(), &[:"rendered_#{&1.name}", :"rendered_#{&1.name}_at"]),
      else: []
  end

  # Whether a save gives a record without a `field` one
  defp given?(schema, :uid), do: schema == GalleryObject or trait?(schema, Brando.Trait.EnsureUID)
  defp given?(schema, :sync_uid), do: schema in [Brando.Content.Block, Brando.Content.TableRow]
  defp given?(_schema, _field), do: false

  defp trait?(schema, trait), do: function_exported?(schema, :has_trait, 1) and schema.has_trait(trait)

  # `value` as a save writes it, read the same from both. Undo writes only what
  # the proposal changed, but an old value among that would never come back as it
  # was stored:
  #
  #   * an empty text becomes the field's default, mostly none.
  #   * a caption without a text becomes none.
  #   * rich text is stored as browsers read it: `&` as `&amp;`, `<br/>` as `<br>`.
  #   * a link to an address lets go of the entry it pointed to.
  #   * an empty text extension goes, and one that is none is every one.
  defp written(%schema{} = record, name, value, holder) when is_binary(value) do
    caption? = name == :title and schema in [Blocks.PictureBlock.Data, Blocks.VideoBlock.Data]

    cond do
      String.trim(value) == "" -> Map.get(struct(schema), name)
      caption? and not Captions.present?(value) -> nil
      caption? or rich_text?(record, name, holder) -> value |> Tree.parse_fragment() |> Tree.to_html()
      true -> value
    end
  end

  defp written(%{type: :link, link_type: :url} = var, :identifier_id, _id, _holder) when is_struct(var, Var), do: nil

  defp written(%Blocks.TextBlock.Data{}, :extensions, extensions, _holder) when is_list(extensions),
    do: for(extension <- extensions, extension != "", do: extension || "all")

  defp written(_record, _name, value, _holder), do: value

  defp rich_text?(%{type: type} = var, name, _holder) when is_struct(var, Var), do: type == :rich_text and name == :value
  defp rich_text?(text, name, _holder) when is_struct(text, Blocks.TextBlock.Data), do: name == :text

  # A row's are given by the form of the record it is in
  defp rich_text?(%schema{}, name, holder) do
    (function_exported?(schema, :__rich_text_fields__, 0) and name in schema.__rich_text_fields__()) or
      (is_map(holder) and name in (RichText.row_fields_for_printing(holder.owner, holder.field) || []))
  end

  defp map_values(record, fun), do: :maps.map(fn _key, value -> fun.(value) end, record)

  defp schema?(module), do: Code.ensure_loaded?(module) and function_exported?(module, :__schema__, 1)
end
