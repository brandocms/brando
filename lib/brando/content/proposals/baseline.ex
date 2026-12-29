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

    * for each entry the proposal changed, a document (`Brando.EntryDocument`)
      without the fields a Blueprint redacts and passwords. A digest of the
      document and a fingerprint of the entry it was taken from tell whether it
      still is that entry.
    * a fingerprint of every entry the proposal saved, as it saved it
      (`unchanged?/4`), which also covers the lists.
    * the content the environment had (`Brando.Tenant.Registry.content_id/2`).
      The documents name records by their ids, and those are other records once
      another environment's content is copied over it (`same_content?/1`).

  What counts as a difference, for that fingerprint, for what undo puts back and
  for whether it worked, is decided in one place, `Brando.EntryDocument.held/2`.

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
  alias Brando.Content.Definition.Value
  alias Brando.Content.Identifier
  alias Brando.Content.Proposals.{Proposal, Receipt, SetFields, SyncTranslation, Translate}
  alias Brando.Content.Transfer
  alias Brando.Content.Transfer.EntryCodec
  alias Brando.Drafts.Params
  alias Brando.EntryDocument
  alias Brando.Galleries.Gallery
  alias Brando.Repo
  alias Brando.Revisions
  alias Brando.Tenant
  alias Brando.Utils

  @typep undo :: %{
           required(:documents) => %{String.t() => map()},
           required(:saved) => %{String.t() => String.t()},
           optional(:content_id) => Ecto.UUID.t() | nil
         }

  @doc """
  The entry as `snapshot` holds it. `:error` without a snapshot, or if it no
  longer loads into the schema of `entry`.
  """
  @spec load(struct(), map() | nil) :: struct() | :error
  def load(%schema{} = entry, %{} = snapshot) do
    snapshot |> to_struct(schema) |> with_identifiers()
  rescue
    error ->
      Logger.error(
        "The snapshot of #{inspect(schema)} ##{entry.id} in a proposal receipt could not be loaded: " <>
          Exception.message(error)
      )

      :error
  end

  def load(_entry, _snapshot), do: :error

  @doc """
  What undo needs of an entry a proposal changes. Take it from `entry` as it
  is loaded under its lock, before the proposal is saved.
  """
  @spec document(struct()) :: map()
  def document(entry) do
    entry = EntryDocument.complete(entry)
    document = entry |> EntryDocument.own(withhold: true) |> EntryDocument.store(withhold: true)
    %{document: document, digest: digest(document), fingerprint: EntryCodec.fingerprint(entry)}
  end

  @doc """
  A receipt's `undo`: the `documents` of the entries the proposal changed, and
  the fingerprints of the entries it `saved`, both by key, with the content they
  are in. Run it in the transaction that saves the receipt, which holds that
  content until it ends.
  """
  @spec encode(%{String.t() => map()}, %{String.t() => struct()}) :: binary()
  def encode(documents, saved) do
    fingerprints = Map.new(saved, fn {key, entry} -> {key, fingerprint(entry)} end)
    Utils.term_to_binary(%{documents: documents, saved: fingerprints, content_id: content_id()})
  end

  @doc """
  What the receipt keeps for undo: nothing in one from before it kept any, one
  already undone, or one whose bytes are damaged.
  """
  @spec undo(Receipt.t()) :: undo()
  def undo(%Receipt{id: id}) do
    case Repo.one(from(r in Receipt, where: r.id == ^id, select: r.undo)) do
      nil -> %{documents: %{}, saved: %{}}
      undo -> Utils.binary_to_term(undo)
    end
  rescue
    ArgumentError -> %{documents: %{}, saved: %{}}
  end

  @doc """
  Whether the environment still has the content the proposal was applied to. A
  receipt that does not say is not checked.
  """
  @spec same_content?(undo()) :: boolean()
  def same_content?(%{content_id: id}), do: content_id() == id
  def same_content?(_undo), do: true

  # Held until the transaction ends. An environment whose content was never
  # replaced can have none, and without environments it never is.
  defp content_id do
    with prefix when is_binary(prefix) <- Tenant.current_prefix(),
         {:ok, id} <- Tenant.Registry.content_id(prefix, lock: Repo.repo().in_transaction?()) do
      id
    else
      _ -> nil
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
    |> EntryDocument.complete()
    |> EntryDocument.own(withhold: true)
    |> EntryDocument.held(nil)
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
  def unrecorded_rows?(undo, "new:" <> _ = key, entry),
    do: is_nil(undo.saved[key]) and rows?(EntryDocument.complete(entry))

  def unrecorded_rows?(_undo, _key, _entry), do: false

  # Rows embedded in the entry are in its fields; what those own is not
  defp rows?(%schema{} = record) do
    Enum.any?(EntryDocument.content(schema), fn name ->
      rows = List.wrap(Map.get(record, name))
      if name in schema.__schema__(:associations), do: rows != [], else: Enum.any?(rows, &rows?/1)
    end)
  end

  @doc """
  What the entry held before the proposal of `receipt` that it no longer does,
  for `Brando.Revisions.set_entry_to_snapshot/4`, or `:error` when nothing
  stored is certain to be how it was, or `{:error, {:newer_format, _}}` when a
  newer release stored it. `entry` is the entry as the proposal left it. What the
  proposal left alone is not put back, so it stays as it is stored.
  """
  @spec source(undo(), Receipt.t(), String.t(), struct(), [struct()]) ::
          {:ok, struct()} | :error | {:error, EntryDocument.problem()}
  def source(undo, %Receipt{} = receipt, key, %schema{id: id} = entry, operations) do
    before = receipt.before[key] || %{}
    entry = EntryDocument.complete(entry)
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
      {:ok, before} -> {:ok, Map.take(before, [:__struct__, :__meta__, :id | EntryDocument.differing(before, entry)])}
      {:error, _} = error -> error
      _ -> :error
    end
  end

  defp from_document(nil, _entry), do: :error

  defp from_document(%{document: encoded, digest: digest, fingerprint: fingerprint}, %schema{id: id} = entry) do
    with true <- digest(encoded) == digest,
         {:ok, document} <- EntryDocument.decode(encoded, schema, id),
         true <- EntryCodec.fingerprint?(document, fingerprint),
         true <- MapSet.subset?(withheld_rows(document), withheld_rows(entry)) do
      {:ok, document}
    else
      {:error, {:newer_format, _}} = error -> error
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
    with {:ok, {_revision, document}} <- Revisions.get_document(schema, id, number),
         verified = Map.drop(document, Enum.reject(EntryDocument.content(schema), &(&1 in fingerprinted(schema)))),
         true <- Transfer.entry_fingerprint?(verified, fingerprint) do
      held = EntryDocument.own(verified, withhold: true)
      with :error <- certain(held, EntryDocument.differing(held, covered(held)), before, entry), do: :unsure
    else
      _ -> :error
    end
  end

  defp from_revision(_before, _entry), do: :error

  # Embeds are in the entry's fields, and a gallery is in the snapshot
  defp fingerprinted(schema) do
    galleries =
      for name <- schema.__schema__(:associations),
          %{related: Gallery} <- [schema.__schema__(:association, name)],
          do: name

    schema.__schema__(:embeds) ++ galleries
  end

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
    unsure = Enum.filter(unsure ++ EntryDocument.differing(covered(entry), entry), &is_map_key(held, &1))

    if Enum.all?(unsure, &(before["entry"][to_string(&1)] == now[to_string(&1)])),
      do: {:ok, held |> Map.drop(unsure) |> EntryDocument.in_order()},
      else: :error
  end

  # `record` as its snapshot holds it: without the keys of a map, and the fields,
  # that are left out by their names (`updated_at`)
  defp covered(%schema{} = record) do
    snapshot = Params.snapshot(record)
    snapshot |> to_struct(schema) |> only(snapshot) |> EntryDocument.in_order()
  end

  # The fields and associations of `target` the operations may have changed. A
  # translation is saved from its pending version, which can hold any.
  defp changed_fields(operations, {schema, _id} = target) do
    operations
    |> Enum.flat_map(fn
      %SetFields{target: ^target, fields: fields} ->
        Map.keys(fields)

      %type{target: ^target} when type in [Translate, SyncTranslation] ->
        Enum.map(EntryDocument.content(schema), &to_string/1)

      _op ->
        []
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
  def revision_of?(revision, entry),
    do: EntryDocument.differing(EntryDocument.complete(entry), EntryDocument.in_order(revision)) == []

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
