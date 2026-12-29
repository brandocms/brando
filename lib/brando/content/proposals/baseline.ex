defmodule Brando.Content.Proposals.Baseline do
  @moduledoc """
  The entries of an applied proposal as they were before it was applied.

  When `Brando.Content.Proposals.apply/4` saves a proposal, its receipt keeps
  each entry it changed as it loaded it, in `Brando.Drafts.Params.snapshot/1`
  form. `load/2` turns that snapshot back into the entry, with its blocks, so
  an applied or undone proposal is reviewed against the content it was
  applied to. Reviewed against the entry as it is now, each change would show
  again on top of its own result: a copied block twice, a setting's new value
  as its old one, a removed block as "a block".

  ## For undo

  That snapshot leaves out what a review does not read, such as the rows of a
  list. For undo the receipt keeps more, in its `undo` (`encode/2`):

    * for each entry the proposal changed, a document: the entry with
      everything it owns, encoded as a revision stores it, but without fields
      a Blueprint redacts, passwords, or the records it only refers to. A
      digest of the document and a fingerprint of the entry it was taken from
      tell whether it still is that entry.
    * a fingerprint of every entry the proposal saved, as it saved it
      (`unchanged?/4`), which also covers the lists.

  What counts as a difference, for that fingerprint, for what undo puts back and
  for whether it worked, is decided in one place, `held/2`.

  `source/5` gives the entry to put back. A receipt from before `brando_260`
  has the revision that was active and the snapshot. Each is used only if it
  has the fingerprint of the entry the proposal was applied to: the active
  revision can be older than the entry, after an import for one. Neither
  fingerprint speaks for what the snapshot leaves out, so an undo that needs
  it is refused, and so is one that would delete a created entry with rows in it
  (`unrecorded_rows?/3`).

  The release before `brando_260` undoes from the revision a receipt names,
  whatever it holds. A receipt names one only if it is the entry as it was
  (`revision_of?/2`).
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Brando.Blueprint.Sensitive
  alias Brando.Captions
  alias Brando.Content.Definition.Value
  alias Brando.Content.Identifier
  alias Brando.Content.Proposals.{Proposal, Receipt, SetFields, SyncTranslation, Translate}
  alias Brando.Content.Transfer
  alias Brando.Content.Transfer.EntryCodec
  alias Brando.Content.Var
  alias Brando.Drafts.Params
  alias Brando.Galleries.Gallery
  alias Brando.HTML.Tree
  alias Brando.Repo
  alias Brando.Revisions
  alias Brando.RichText
  alias Brando.Utils
  alias Brando.Villain.Blocks

  @typep undo :: %{documents: %{String.t() => map()}, saved: %{String.t() => String.t()}}

  @doc """
  The entry as `snapshot` holds it. Without a snapshot, or if it no longer
  loads into the schema, the saved `entry` is used.
  """
  @spec load(struct(), map() | nil) :: struct()
  def load(%schema{} = entry, %{} = snapshot) do
    snapshot |> to_struct(schema) |> with_identifiers()
  rescue
    error ->
      Logger.error(
        "The snapshot of #{inspect(schema)} ##{entry.id} in a proposal receipt could not be loaded: " <>
          Exception.message(error)
      )

      entry
  end

  def load(entry, _snapshot), do: entry

  @doc """
  What undo needs of an entry a proposal changes. Take it from `entry` as it
  is loaded under its lock, before the proposal is saved.
  """
  @spec document(struct()) :: map()
  def document(entry) do
    entry = complete(entry)
    document = entry |> restorable() |> Revisions.encode_snapshot()
    %{document: document, digest: digest(document), fingerprint: EntryCodec.fingerprint(entry)}
  end

  @doc """
  A receipt's `undo`: the `documents` of the entries the proposal changed, and
  the fingerprints of the entries it `saved`, both by key.
  """
  @spec encode(%{String.t() => map()}, %{String.t() => struct()}) :: binary()
  def encode(documents, saved) do
    fingerprints = Map.new(saved, fn {key, entry} -> {key, fingerprint(entry)} end)
    Utils.term_to_binary(%{documents: documents, saved: fingerprints})
  end

  @doc "What the receipt keeps for undo: nothing in one from before it kept any, or one already undone."
  @spec undo(Receipt.t()) :: undo()
  def undo(%Receipt{id: id}) do
    case Repo.one(from(r in Receipt, where: r.id == ^id, select: r.undo)) do
      nil -> %{documents: %{}, saved: %{}}
      undo -> Utils.binary_to_term(undo)
    end
  end

  @doc """
  Clears what receipts keep for undo of the entries `ids` of `schema`, deleted
  for good: a proposal that changed one has no undo.
  """
  @spec forget(module(), [integer()]) :: :ok
  def forget(schema, ids) do
    keys = Enum.map(ids, &Proposal.key({schema, &1}))

    Repo.update_all(
      from(r in Receipt,
        where:
          r.scope == ^Transfer.scope() and not is_nil(r.undo) and
            fragment("jsonb_exists_any(?, ?)", r.after, type(^keys, {:array, :string}))
      ),
      set: [undo: nil]
    )

    :ok
  end

  @doc """
  Whether `entry`, saved under `key`, is as the proposal of `receipt` left it,
  lists included. A receipt from before `brando_260` does not say of the lists:
  see `unrecorded_rows?/3`.
  """
  @spec unchanged?(undo(), Receipt.t(), String.t(), struct()) :: boolean()
  def unchanged?(undo, %Receipt{} = receipt, key, entry) do
    Transfer.entry_fingerprint?(entry, receipt.after[key]["fingerprint"]) and
      case undo.saved[key] do
        nil -> true
        fingerprint -> fingerprint(entry) == fingerprint
      end
  end

  # Of what undo would write over: an edit of that changes it
  defp fingerprint(entry) do
    entry
    |> complete()
    |> restorable()
    |> held(nil)
    |> untagged()
    |> EntryCodec.without_derived(entry)
    |> Value.digest()
  end

  defp untagged({:row, held}), do: Map.new(held, fn {name, value} -> {to_string(name), untagged(value)} end)
  defp untagged(list) when is_list(list), do: Enum.map(list, &untagged/1)
  defp untagged(value), do: value

  @doc """
  Whether `entry`, which the proposal created, holds rows the receipt does not
  cover (`unchanged?/4`): they can be later work, which deleting it would take.
  """
  @spec unrecorded_rows?(undo(), String.t(), struct()) :: boolean()
  def unrecorded_rows?(undo, "new:" <> _ = key, entry), do: is_nil(undo.saved[key]) and rows?(complete(entry))
  def unrecorded_rows?(_undo, _key, _entry), do: false

  # Rows embedded in the entry are in its fields; what those own is not
  defp rows?(%schema{} = record) do
    Enum.any?(content(schema), fn name ->
      rows = List.wrap(Map.get(record, name))
      if name in schema.__schema__(:associations), do: rows != [], else: Enum.any?(rows, &rows?/1)
    end)
  end

  @doc """
  What the entry held before the proposal of `receipt` that it no longer does,
  for `Brando.Revisions.set_entry_to_snapshot/4`, or `:error` when nothing
  stored is certain to be how it was. `entry` is the entry as the proposal left
  it. What the proposal left alone is not put back, so it stays as it is stored.
  """
  @spec source(undo(), Receipt.t(), String.t(), struct(), [struct()]) :: {:ok, struct()} | :error
  def source(undo, %Receipt{} = receipt, key, %schema{id: id} = entry, operations) do
    before = receipt.before[key] || %{}
    entry = complete(entry)
    fields = changed_fields(operations, {schema, id})

    source =
      with false <- Enum.any?(fields, &sensitive?(schema, &1)),
           :error <- from_document(undo.documents[key], entry),
           # The revision and the snapshot are checked against a fingerprint of
           # what the snapshot holds. A list it leaves out is anyone's guess, also
           # when the revision and the entry agree on it.
           true <- Enum.all?(fields, &is_map_key(before["entry"] || %{}, &1)),
           do: from_older(before, entry)

    case source do
      {:ok, before} -> {:ok, Map.take(before, [:__struct__, :__meta__, :id | differing(before, entry)])}
      _ -> :error
    end
  end

  defp from_document(nil, _entry), do: :error

  defp from_document(%{document: encoded, digest: digest, fingerprint: fingerprint}, %schema{id: id} = entry) do
    with true <- digest(encoded) == digest,
         {:ok, document} <- Revisions.decode_snapshot(encoded, schema, id),
         true <- EntryCodec.fingerprint?(document, fingerprint),
         true <- MapSet.subset?(withheld_rows(document), withheld_rows(entry)) do
      {:ok, document}
    else
      _ -> :error
    end
  end

  # The rows with a field the document leaves out. One the proposal removed
  # would come back without it.
  defp withheld_rows(entry) do
    for %schema{} = row <- EntryCodec.records(entry),
        Enum.any?(schema.__schema__(:fields), &Sensitive.field?(schema, &1)),
        into: MapSet.new(),
        do: {schema, Map.get(row, :id)}
  end

  defp from_older(before, %schema{} = entry) do
    with :error <- from_revision(before, entry), do: from_snapshot(before, entry)
  rescue
    error ->
      Logger.warning(
        "The snapshot of #{inspect(schema)} in a proposal receipt does not load: #{inspect(error.__struct__)}"
      )

      :error
  end

  # What the revision holds past what is fingerprinted may be older than the entry
  # was. A list is left out, and so is a field the revision holds more in than the
  # fingerprint covers. If the proposal changed that one, the snapshot does not
  # say what it was either.
  defp from_revision(%{"revision" => number, "fingerprint" => fingerprint} = before, %schema{id: id} = entry)
       when is_integer(number) do
    with {:ok, {_revision, {_number, revision}}} <- Revisions.get_revision(schema, id, number),
         verified =
           Map.drop(revision, schema.__schema__(:associations) -- (block_associations(schema) ++ galleries(schema))),
         true <- Transfer.entry_fingerprint?(verified, fingerprint) do
      held = restorable(verified)
      with :error <- certain(held, differing(held, covered(held)), before, entry), do: :unsure
    else
      _ -> :error
    end
  end

  defp from_revision(_before, _entry), do: :error

  defp from_snapshot(%{"entry" => %{} = snapshot, "fingerprint" => fingerprint} = before, %schema{} = entry) do
    held = snapshot |> to_struct(schema) |> only(snapshot)
    if Transfer.entry_fingerprint?(held, fingerprint), do: certain(held, [], before, entry), else: :error
  end

  defp from_snapshot(_before, _entry), do: :error

  # `held` without what a snapshot, and so a fingerprint, does not hold in full:
  # the `unsure` fields, and those of the entry now. None of them is put back, and
  # none can be if the proposal changed it.
  defp certain(held, unsure, before, entry) do
    now = Params.snapshot(entry)
    unsure = Enum.filter(unsure ++ differing(covered(entry), entry), &is_map_key(held, &1))

    if Enum.all?(unsure, &(before["entry"][to_string(&1)] == now[to_string(&1)])),
      do: {:ok, held |> Map.drop(unsure) |> in_order()},
      else: :error
  end

  # `record` as its snapshot holds it: without the keys of a map, and the fields,
  # that are left out by their names (`updated_at`)
  defp covered(%schema{} = record) do
    snapshot = Params.snapshot(record)
    snapshot |> to_struct(schema) |> only(snapshot) |> in_order()
  end

  # The fields and associations of `target` the operations may have changed. A
  # translation is saved from its pending version, which can hold any.
  defp changed_fields(operations, {schema, _id} = target) do
    operations
    |> Enum.flat_map(fn
      %SetFields{target: ^target, fields: fields} -> Map.keys(fields)
      %type{target: ^target} when type in [Translate, SyncTranslation] -> Enum.map(content(schema), &to_string/1)
      _op -> []
    end)
    |> Enum.uniq()
  end

  # Changed fields are named by strings, and may name no field
  defp sensitive?(schema, name),
    do: Enum.any?(schema.__schema__(:fields), &(to_string(&1) == name and Sensitive.field?(schema, &1)))

  @doc """
  Whether `revision` is `entry` as it is, with everything the entry owns: the
  active revision can be older, or hold less.
  """
  @spec revision_of?(struct(), struct()) :: boolean()
  def revision_of?(revision, entry), do: differing(complete(entry), in_order(revision)) == []

  @doc """
  The fields and associations of `entry` that are neither as `snapshot` holds
  them nor, where it holds none, as they were `before`.
  """
  @spec unexpected(struct(), struct(), struct()) :: [atom()]
  def unexpected(%schema{} = entry, snapshot, before) do
    names = [:__struct__ | schema.__schema__(:fields) ++ content(schema) ++ block_associations(schema)]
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
      for {name, value} <- expected, not same?({:row, %{name => value}}, {:row, held}), do: {to_string(name), name}

    differing |> Map.new() |> EntryCodec.without_derived(entry) |> Map.values()
  end

  defp same?({:row, expected}, {:row, held}),
    do: Enum.all?(expected, fn {name, value} -> is_map_key(held, name) and same?(value, held[name]) end)

  defp same?([_ | _] = expected, [_ | _] = held),
    do: length(expected) == length(held) and expected |> Enum.zip(held) |> Enum.all?(fn {a, b} -> same?(a, b) end)

  defp same?(expected, held), do: expected == held

  # What `record`, a row of the association `holder`, holds. It decides what undo
  # puts back, whether that worked, and whether the entry was changed since. A
  # difference in what is left out is never told to anyone, and a value read more
  # strictly than a save writes it refuses an undo for nothing. Everything stored
  # counts, except:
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
  defp held(%schema{} = record, holder) do
    rows = Enum.filter(schema.__schema__(:associations), &restored?(schema, &1, Map.get(record, &1, :missing)))

    keys =
      for name <- rows,
          %Ecto.Association.BelongsTo{owner_key: key} <- [schema.__schema__(:association, name)],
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
  defp given?(schema, :uid), do: trait?(schema, Brando.Trait.EnsureUID)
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

  @doc """
  `entry` with everything it owns loaded, in a stable order: rows without an
  order of their own come back from the database in any. The records of a
  many-to-many are named by their ids: they are no content of the entry.
  """
  @spec complete(struct()) :: struct()
  def complete(entry), do: entry |> EntryCodec.preload() |> in_order()

  defp in_order(%schema{} = record) do
    collections =
      for {name, _related, _key, :many} <- EntryCodec.references(schema),
          records when is_list(records) <- [Map.get(record, name)],
          into: %{},
          do: {name, records |> Enum.map(&%{id: &1.id}) |> Enum.sort()}

    Enum.reduce(content(schema), Map.merge(record, collections), fn name, record ->
      case Map.get(record, name) do
        [%_{} | _] = rows -> Map.put(record, name, rows |> Enum.map(&in_order/1) |> sorted(schema, name))
        %{__struct__: related} = row when related != Ecto.Association.NotLoaded -> Map.put(record, name, in_order(row))
        _ -> record
      end
    end)
  end

  defp sorted(rows, schema, name) do
    case schema.__schema__(:association, name) do
      # Embedded rows are stored in their order
      nil -> rows
      %{preload_order: [_ | _] = order} when order != [asc: :sequence] -> rows
      _ -> Enum.sort_by(rows, &{Map.get(&1, :sequence), Map.get(&1, :id)})
    end
  end

  # What an entry holds beside its own fields and its blocks
  defp content(schema) do
    owned = for {name, _related, _key} <- EntryCodec.owned(schema), do: name
    collections = for {name, _related, _key, :many} <- EntryCodec.references(schema), do: name
    Enum.uniq(owned ++ collections ++ galleries(schema))
  end

  defp galleries(schema), do: Enum.filter(schema.__schema__(:associations), &(related(schema, &1) == Gallery))

  defp related(schema, name), do: Map.get(schema.__schema__(:association, name), :related)

  defp block_associations(schema), do: Enum.map(schema.__blocks_fields__(), &:"entry_#{&1.name}")

  # `record` as a restore reads it: without the fields a recovery copy leaves
  # out too, what is not loaded, and the records it only refers to by id (a
  # block's module, a picture's image).
  defp restorable(%schema{} = record) do
    if schema?(schema) do
      fields = Enum.filter(Map.keys(record), &Sensitive.field?(schema, &1))
      left_out = Enum.reject(schema.__schema__(:associations), &restored?(schema, &1, Map.get(record, &1)))
      :maps.map(fn _key, value -> restorable(value) end, Map.drop(record, fields ++ left_out))
    else
      record
    end
  end

  defp restorable(list) when is_list(list), do: Enum.map(list, &restorable/1)
  defp restorable(value), do: value

  # Not loaded, or not in what a receipt holds
  defp restored?(_schema, _name, %Ecto.Association.NotLoaded{}), do: false
  defp restored?(_schema, _name, :missing), do: false

  defp restored?(schema, name, _value) do
    case schema.__schema__(:association, name) do
      %Ecto.Association.BelongsTo{related: related} ->
        name == :block or related == Gallery or List.keymember?(EntryCodec.owned(schema), name, 0)

      _ ->
        true
    end
  end

  defp schema?(module), do: function_exported?(module, :__schema__, 1)

  defp digest(document), do: :sha256 |> :crypto.hash(document) |> Base.encode16(case: :lower)

  # `loaded` with only what `params` name: a field its schema has got since is
  # left out, so that restoring keeps it, not empty.
  defp only(%schema{} = loaded, %{} = params) do
    named =
      loaded
      |> Map.filter(fn {key, _} -> key in [:__struct__, :__meta__] or is_map_key(params, to_string(key)) end)
      |> Map.merge(no_galleries(schema, params))

    Enum.reduce(schema.__schema__(:associations) ++ schema.__schema__(:embeds), named, fn name, named ->
      if is_map_key(named, name), do: Map.update!(named, name, &only(&1, params[to_string(name)])), else: named
    end)
  end

  defp only(rows, params) when is_list(rows) and is_list(params), do: Enum.zip_with(rows, params, &only/2)
  defp only(value, _params), do: value

  # A snapshot names a gallery that is none by its empty key alone
  defp no_galleries(schema, params) do
    for name <- schema.__schema__(:associations),
        %{related: Gallery, owner_key: key} <- [schema.__schema__(:association, name)],
        Map.fetch(params, to_string(key)) == {:ok, nil},
        into: %{},
        do: {name, nil}
  end

  # Fields and embeds load as from JSON; the associations the snapshot holds,
  # one level at a time.
  defp to_struct(params, schema) do
    loaded = schema |> Ecto.embedded_load(params, :json) |> Ecto.put_meta(state: :loaded)

    Enum.reduce(schema.__schema__(:associations), loaded, fn name, struct ->
      case {schema.__schema__(:association, name), Map.fetch(params, to_string(name))} do
        {%{cardinality: :many, related: related}, {:ok, items}} when is_list(items) ->
          Map.put(struct, name, Enum.map(items, &to_struct(&1, related)))

        {%{related: related}, {:ok, %{} = item}} ->
          Map.put(struct, name, to_struct(item, related))

        _ ->
          struct
      end
    end)
  end

  # A snapshot leaves out the entries that link variables and selections
  # point to; the review names a block by them.
  defp with_identifiers(entry) do
    ids = entry |> identifier_ids([]) |> Enum.uniq()

    identifiers =
      if ids == [],
        do: %{},
        else: Map.new(Repo.all(from(i in Identifier, where: i.id in ^ids)), &{&1.id, &1})

    put_identifiers(entry, identifiers)
  end

  defp identifier_ids(list, acc) when is_list(list), do: Enum.reduce(list, acc, &identifier_ids/2)

  defp identifier_ids(%{__meta__: _} = struct, acc) do
    acc = if links?(struct), do: [struct.identifier_id | acc], else: acc
    struct |> associations() |> Enum.reduce(acc, fn {_name, value}, acc -> identifier_ids(value, acc) end)
  end

  defp identifier_ids(_value, acc), do: acc

  defp put_identifiers(list, identifiers) when is_list(list), do: Enum.map(list, &put_identifiers(&1, identifiers))

  defp put_identifiers(%{__meta__: _} = struct, identifiers) do
    struct = if links?(struct), do: %{struct | identifier: identifiers[struct.identifier_id]}, else: struct

    struct
    |> associations()
    |> Enum.reduce(struct, fn {name, value}, struct -> Map.put(struct, name, put_identifiers(value, identifiers)) end)
  end

  defp put_identifiers(value, _identifiers), do: value

  defp links?(%{identifier_id: id, identifier: %Ecto.Association.NotLoaded{}}) when is_integer(id), do: true
  defp links?(_struct), do: false

  defp associations(%schema{} = struct) do
    for name <- schema.__schema__(:associations),
        value = Map.get(struct, name),
        is_list(value) or (is_map(value) and not is_struct(value, Ecto.Association.NotLoaded)),
        do: {name, value}
  end
end
