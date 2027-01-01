defmodule Brando.Content.Transfer.Entries do
  use Gettext, backend: Brando.Gettext
  @moduledoc false
  import Ecto.Query, only: [from: 2]
  alias Brando.Activity
  alias Brando.Authorization.Boundary
  alias Brando.Blueprint.ErrorTranslator
  alias Brando.Content.Definition.Value
  alias Brando.Content.Transfer

  alias Brando.Content.Transfer.{
    Catalog,
    Contracts,
    Dependencies,
    EntryCodec,
    Error,
    Media,
    Ownership,
    Portable,
    Receipt,
    Requirements
  }

  alias Brando.Drafts.Params
  alias Brando.Repo
  alias BrandoAdmin.Components.Form.LockedFields
  alias Ecto.Changeset

  def take!(selectors, state) do
    Enum.uniq_by(selectors, &{&1.schema, &1.id})
    |> Enum.map_reduce(state, fn selector, state ->
      entry = EntryCodec.load!(selector.schema, selector.id, state.actor, :export)
      description = Catalog.describe(entry)
      {data, state} = EntryCodec.encode(entry, state)

      {%{
         "key" => description.key,
         "schema" => description.schema,
         "title" => description.title,
         "language" => description.language,
         "hints" => description.hints,
         "data" => data
       }, state}
    end)
  end

  def fields(entries) do
    Enum.flat_map(entries, fn entry ->
      Enum.map(Enum.sort(entry["data"]["blocks"]), fn {name, blocks} ->
        entry
        |> Map.take(~w(schema title language hints))
        |> Map.merge(%{
          "key" => entry["key"] <> ":" <> name,
          "entry_key" => entry["key"],
          "field" => name,
          "blocks" => blocks,
          "fingerprint" => Value.digest(blocks)
        })
      end)
    end)
  end

  def validate!(bundle) do
    entries = bundle["entries"]

    unless is_list(entries) && length(entries) in 1..100,
      do: Error.fail!(dgettext("content_transfer", "An entry bundle must contain 1–100 entries."))

    Enum.each(entries, &validate_entry!(&1, bundle["dependencies"]))
    Value.unique!(Enum.map(entries, & &1["key"]), "entries")
    Enum.each(bundle["dependencies"], fn {_, dep} -> validate_dependency_entry!(entries, dep) end)

    unless fields(entries) == bundle["fields"],
      do: Error.fail!(dgettext("content_transfer", "The entry and field manifests disagree."))

    :ok
  end

  defp validate_entry!(entry, dependencies) do
    Value.keys!(entry, ~w(key schema title language hints data), "entry")
    Enum.each(~w(key schema title), &Value.nonempty!(entry[&1], "entry #{&1}"))

    unless is_map(entry["hints"]) && is_binary(entry["language"]),
      do: Error.fail!(dgettext("content_transfer", "Invalid entry matching hints."))

    EntryCodec.validate!(entry["data"], EntryCodec.schema!(entry["schema"]), dependencies)
    uids = entry["data"] |> EntryCodec.block_fields() |> List.flatten() |> Portable.walk(& &1["uid"])
    Value.unique!(uids, "entry block UIDs")
    if length(uids) > 5_000, do: Error.fail!(dgettext("content_transfer", "An entry exceeds 5,000 blocks."))
  end

  defp validate_dependency_entry!(entries, dep) do
    entry = Enum.find(entries, &(&1["key"] == dep["entry_key"]))

    if entry && not (dep["kind"] in ~w(entry identifier fragment) && dep["schema"] == entry["schema"]),
      do: Error.fail!(dgettext("content_transfer", "An included relationship points to an incompatible entry type."))
  end

  def preview!(archive, targets, actor, opts) do
    Transfer.ensure_scope!(actor)
    bundle = Portable.validate!(archive.bundle)
    operation_id = Keyword.get(opts, :operation_id, Ecto.UUID.generate())

    unless match?({:ok, _}, Ecto.UUID.cast(operation_id)),
      do: Error.fail!(dgettext("content_transfer", "Invalid import operation ID."))

    supplied = Keyword.get(opts, :dependencies, %{})

    entries =
      bundle["entries"]
      |> Enum.map(&if opts[:recovery], do: &1, else: leave_out(&1))
      |> Enum.with_index(1)
      |> Enum.map(fn {source, n} -> preview_entry(source, n, targets, actor) end)
      |> Enum.map(&Map.put(&1, :recovery?, opts[:recovery] == true))
      |> Enum.map(&Map.put(&1, :taken, Map.update!(&1.source, "data", fn data -> taken(data, &1, actor) end)))

    bundled = bundled_bindings(bundle, entries, supplied, :preview)
    # Reused entries only provide an identity. Their incoming fields and media
    # must not require mappings or create unused assets on the destination.
    incoming = for item <- entries, item.mode != "reuse", do: item.taken
    content_bundle = Map.merge(bundle, %{"entries" => incoming, "fields" => fields(incoming)})
    {dependencies, bindings} = Transfer.resolve_dependencies(content_bundle, supplied, archive.files, actor, bundled)
    preview_bindings = Transfer.preview_bindings(bundle, bindings)
    entries = Enum.map(entries, &check_preview_entry(&1, bundle, bindings, preview_bindings, actor))
    issues = preview_issues(entries, dependencies, bundle, supplied)

    fingerprint =
      Value.digest(%{
        "scope" => Transfer.scope(),
        "bundle" => bundle,
        "targets" => targets,
        "supplied" => supplied,
        "entries" => Enum.map(entries, &Map.take(&1, [:mode, :before, :held, :issue, :status])),
        "dependencies" => Enum.map(dependencies, &Map.take(&1, [:token, :id, :fingerprint, :action, :issue]))
      })

    %{
      id: operation_id,
      actor_id: actor_id(actor),
      scope: Transfer.scope(),
      archive: archive,
      targets: targets,
      supplied: supplied,
      entries: entries,
      fields: [],
      dependencies: dependencies,
      bindings: bindings,
      problems: Enum.uniq(issues),
      fingerprint: fingerprint
    }
  end

  # What the Blueprint redacts isn't imported. What a recovery has of it is the entry's own
  defp leave_out(source),
    do: Map.update!(source, "data", &EntryCodec.leave_out(&1, EntryCodec.schema!(source["schema"])))

  defp preview_entry(source, n, targets, actor) do
    candidates =
      case Error.protect(fn -> Catalog.candidates(source, actor) end) do
        {:ok, candidates} -> candidates
        _ -> []
      end

    base = %{
      source: source,
      candidates: candidates,
      issue: nil,
      destination: nil,
      before: nil,
      mode: get_in(targets, [source["key"], "mode"]) || "create",
      entry: nil,
      params: nil,
      changes: [],
      unfilled: [],
      status: nil,
      unique_keys: [],
      incoming_count: source["data"] |> EntryCodec.block_fields() |> List.flatten() |> Portable.count()
    }

    case Error.protect(fn -> target_entry!(base, source, n, targets[source["key"]] || %{}, actor) end) do
      {:ok, item} -> item
      {:error, message} -> %{base | issue: message}
    end
  end

  defp target_entry!(base, source, n, target, actor) do
    schema = EntryCodec.schema!(source["schema"])
    mode = target["mode"] || "create"

    unless mode in ~w(create update reuse),
      do: Error.fail!(dgettext("content_transfer", "Choose Create new, Update existing or Use existing unchanged."))

    if mode == "reuse" do
      entry = EntryCodec.load!(schema, target["id"], actor, :read)

      Map.merge(base, %{
        mode: mode,
        entry: entry,
        data: source["data"],
        stub: entry,
        destination: Catalog.describe(entry),
        before: EntryCodec.fingerprint(entry),
        status: Map.get(entry, :status)
      })
    else
      write_entry!(base, source, n, schema, target, mode, actor)
    end
  end

  defp write_entry!(base, source, n, schema, target, mode, actor) do
    entry = load_target_entry!(schema, target, mode, actor)
    overrides = target["attributes"] || %{}
    Value.keys!(overrides, editable(source), "entry overrides")
    data = put_in(source["data"]["attributes"], Map.merge(source["data"]["attributes"], overrides))["data"]
    publication = target["publication"] || if(mode == "create", do: "draft", else: "preserve")

    unless publication in ~w(draft preserve source),
      do: Error.fail!(dgettext("content_transfer", "Choose how to publish this entry."))

    data =
      data
      |> put_publication_status(publication, entry, source)
      |> put_publication_date(publication, entry)

    stub = Enum.reduce(data["attributes"], %{entry | id: entry.id || -n}, &put_cast_attribute(&2, schema, &1))

    Map.merge(base, %{
      mode: mode,
      entry: entry,
      data: data,
      stub: stub,
      destination: Catalog.describe(stub),
      before: if(mode == "update", do: EntryCodec.fingerprint(entry)),
      held: if(mode == "update", do: held(entry))
    })
  end

  # A fingerprint is of what may be shown. The rest is compared by a keyed digest, which
  # can't be guessed from
  defp held(%schema{id: id} = entry) do
    said = :erlang.term_to_binary({schema, id, EntryCodec.redacted_values(entry)}, [:deterministic])
    said |> Brando.Crypto.hmac("content transfer") |> Base.encode16(case: :lower)
  end

  defp load_target_entry!(schema, target, mode, actor) do
    entry =
      if mode == "update",
        do: EntryCodec.load!(schema, target["id"], actor, :update),
        else: EntryCodec.blank(schema)

    Catalog.authorize!(
      actor,
      if(mode == "create", do: :create, else: :update),
      if(mode == "create", do: schema, else: entry)
    )

    entry
  end

  defp put_publication_status(data, publication, entry, source) do
    if Map.has_key?(data["attributes"], "status") do
      status =
        case publication do
          "draft" -> "draft"
          "preserve" -> to_string(Map.get(entry, :status) || :draft)
          "source" -> source["data"]["attributes"]["status"]
        end

      put_in(data["attributes"]["status"], status)
    else
      data
    end
  end

  # The publishing date and the expiry follow the publication policy alike:
  # a draft has neither, preserve keeps the target's own, source takes the
  # archive's. An expiry from another environment could otherwise take a
  # live entry offline on import.
  defp put_publication_date(data, publication, entry) do
    ~w(publish_at unpublish_at)
    |> Enum.filter(&Map.has_key?(data["attributes"], &1))
    |> Enum.reduce(data, fn field, data ->
      put_in(data["attributes"][field], publication_date(publication, field, data, entry))
    end)
  end

  defp publication_date("draft", _field, _data, _entry), do: nil

  defp publication_date("preserve", field, _data, entry),
    do: Params.snapshot(Map.get(entry, String.to_existing_atom(field)))

  defp publication_date("source", field, data, _entry), do: data["attributes"][field]

  defp put_cast_attribute(stub, schema, {key, value}) do
    field = Enum.find(EntryCodec.attributes(schema), &(to_string(&1) == key))

    case Ecto.Type.cast(schema.__schema__(:type, field), value) do
      {:ok, cast} -> Map.put(stub, field, cast)
      _ -> stub
    end
  end

  defp check_preview_entry(%{mode: "reuse"} = item, _bundle, _bindings, _preview_bindings, _actor), do: item

  defp check_preview_entry(%{issue: nil} = item, bundle, bindings, preview_bindings, actor) do
    case Error.protect(fn ->
           validate_contracts!(item.data, bundle, bindings)
           params = item.data |> taken(item, actor) |> EntryCodec.decode(item.entry.__struct__, preview_bindings, actor)
           cs = changeset!(item, params, actor)

           %{
             item
             | params: params,
               changes: changes(item, cs) ++ lost_values(cs, actor),
               unfilled: unfilled(item, cs),
               status: Changeset.get_field(cs, :status),
               unique_keys: unique_keys(cs)
           }
         end) do
      {:ok, checked} -> checked
      {:error, message} -> %{item | issue: message}
    end
  end

  defp check_preview_entry(item, _bundle, _bindings, _preview_bindings, _actor), do: item

  defp preview_issues(entries, dependencies, bundle, supplied) do
    destination_groups =
      entries
      |> Enum.filter(&(&1.mode in ~w(update reuse) && &1.destination))
      |> Enum.group_by(& &1.destination.key)

    conflicting_destinations? =
      Enum.any?(destination_groups, fn {_, items} ->
        length(items) > 1 && Enum.any?(items, &(&1.mode == "update"))
      end)

    issues = for item <- entries ++ dependencies, item.issue, do: item.issue
    keys = Enum.flat_map(entries, & &1.unique_keys)

    issues =
      if length(keys) != length(Enum.uniq(keys)),
        do: [
          dgettext(
            "content_transfer",
            "Two incoming entries use the same unique key. Choose distinct values before importing."
          )
          | issues
        ],
        else: issues

    issues =
      if conflicting_destinations?,
        do: [
          dgettext("content_transfer", "Two entries point to the same destination. Choose distinct destinations.")
          | issues
        ],
        else: issues

    case Error.protect(fn -> ordered(entries, bundle, supplied) end) do
      {:error, message} -> [message | issues]
      _ -> issues
    end
  end

  def editable(source),
    do:
      Enum.filter(~w(title name uri slug key parent_key language), fn key ->
        attrs = source["data"]["attributes"]
        Map.has_key?(attrs, key) && (is_nil(attrs[key]) || is_binary(attrs[key]))
      end)

  defp changes(item, cs) do
    Enum.map(Enum.sort(item.data["attributes"]), fn {key, incoming} ->
      field = Enum.find(EntryCodec.attributes(item.entry.__struct__), &(to_string(&1) == key))

      %{
        field: key,
        before: Params.snapshot(Map.get(item.entry, field)),
        after: Params.snapshot(Changeset.get_field(cs, field)),
        incoming: incoming
      }
    end)
    |> Enum.filter(&if item.mode == "create", do: &1.after not in [nil, "", [], %{}], else: &1.before != &1.after)
    |> Enum.sort_by(fn change ->
      {Enum.find_index(
         ~w(title name uri slug key language status publish_at meta_title meta_description),
         &(&1 == change.field)
       ) || 99, change.field}
    end)
  end

  # The relations with a new row, that starts without what the bundle leaves out
  defp unfilled(item, cs) do
    for {name, rows} <- Enum.sort(item.source["data"]["owned"]),
        rows |> List.wrap() |> Enum.any?(&(EntryCodec.left_out(&1) != [])),
        {relation, written} <- cs.changes,
        to_string(relation) == name and written |> List.wrap() |> Enum.any?(&match?(%{action: :insert}, &1)),
        do: name
  end

  # What a row has that goes, and that isn't in the bundle or that only a superuser can
  # put in the rows they import: somebody else's value, by its row and its input
  defp lost_values(cs, actor) do
    locked =
      for {field, value} <- if(Boundary.superuser?(actor), do: [], else: LockedFields.lost_values(cs)),
          do: {field, with({:record, id} <- value, do: "##{id}") |> Params.snapshot()}

    redacted = for field <- lost_redacted(cs), do: {field, dgettext("content_transfer", "Not shown")}

    for {field, before} <- Enum.sort_by(locked ++ redacted, fn {{rows, number, _}, _} -> {rows, number} end),
        do: %{field: field, before: before, after: nil, incoming: nil}
  end

  # Of the rows and the maps alone: an attribute of the entry's own stays. One that the
  # Blueprint's changeset writes anew isn't gone
  defp lost_redacted(cs) do
    now =
      for {_, place, value} <- cs |> Changeset.apply_changes() |> EntryCodec.redacted_values(),
          value not in [nil, ""],
          do: place

    before =
      for {{_, _, _}, {schema, _, [name | keys], _}, value} = had <- EntryCodec.redacted_values(cs.data),
          value not in [nil, ""] and (keys != [] or value != Map.get(struct(schema), name)),
          do: had

    # Two items of a list can have the same value, and one of them go
    {lost, _left} =
      Enum.flat_map_reduce(before, Enum.frequencies(now), fn {field, place, _value}, left ->
        if Map.get(left, place, 0) > 0, do: {[], Map.update!(left, place, &(&1 - 1))}, else: {[field], left}
      end)

    lost
  end

  defp changeset!(item, params, actor) do
    cs = held_changeset(item, params, actor) |> Brando.Publisher.maybe_override_status()

    unless cs.valid?,
      do: Error.fail!(dgettext("content_transfer", "Entry validation: %{value1}", value1: validation_errors(cs)))

    unique!(cs)

    if Boundary.change(actor, if(item.mode == "create", do: :create, else: :update), cs) != :ok,
      do: Error.fail!(dgettext("content_transfer", "You do not have permission to save or publish this entry."))

    cs
  end

  # Each field under its label, with its messages: "Key: can't start or end
  # with a space", and a nested record's under the path to it
  defp validation_errors(%Changeset{data: %schema{}} = cs) do
    cs
    |> ErrorTranslator.describe(schema.__form__(), &BrandoAdmin.Components.Form.Primitives.translate_error/1)
    |> Enum.map_join("; ", fn {label, message} -> "#{label}: #{message}" end)
  end

  # A bundle sets no field the forms lock for anyone but a superuser, on an
  # existing entry or a new one: those keep their value, or the input's default
  # or derived slug as a form's new entry has them. An image's `path` has neither,
  # so a new image can't be created this way (dependencies upload its file). Nor does
  # it in a row. An import that is undone gives the rows back as they were.
  defp held_changeset(%{entry: %schema{} = entry} = item, params, actor) do
    cast = &Transfer.field_changeset(entry, &1, actor)
    superuser? = Boundary.superuser?(actor)
    params = EntryCodec.keep_passwords(params, entry)
    params = if item.recovery?, do: params, else: LockedFields.identify_rows(params, schema, entry, superuser?)
    held = &LockedFields.cast_held(&1, schema, entry, cast)

    cond do
      superuser? -> cast.(params)
      item.recovery? -> held.(params)
      true -> params |> LockedFields.hold_rows(schema, nil, entry) |> held.() |> LockedFields.lock_added_rows()
    end
  end

  # What an import takes of an entry's `data`: without what `held_changeset/3` holds, which
  # is no dependency then, and claims no gallery
  defp taken(data, %{entry: %schema{}} = item, actor) do
    if Boundary.superuser?(actor) do
      data
    else
      held = schema |> LockedFields.held_keys(nil) |> Enum.map(&to_string/1)
      in_rows = if item.recovery?, do: [], else: LockedFields.held_in_rows(schema)

      for {relation, name} <- in_rows, reduce: without(data, held) do
        data -> update_in(data, ["owned", relation], &without(&1, [name]))
      end
    end
  end

  # One that couldn't be matched
  defp taken(data, _item, _actor), do: data

  defp without(rows, names) when is_list(rows), do: Enum.map(rows, &without(&1, names))

  defp without(%{} = node, names),
    do: Enum.reduce(~w(attributes references owned), node, &Map.update!(&2, &1, fn said -> Map.drop(said, names) end))

  defp without(nil, _names), do: nil

  @doc """
  Raise if a unique attribute of `cs` is already taken.

  Collision callbacks normally rename a key during insertion. Reviewed writers
  (transfers and content proposals) must save the key that was reviewed, so
  they catch those collisions before any write occurs.
  """
  @spec unique!(Changeset.t()) :: :ok
  def unique!(cs) do
    schema = cs.data.__struct__

    Enum.each(Brando.Blueprint.Attributes.__attributes__(schema), fn attribute ->
      unique = attribute.opts[:unique]
      if unique && Changeset.get_field(cs, attribute.name), do: check_unique!(cs, schema, attribute, unique)
    end)
  end

  defp check_unique!(cs, schema, attribute, unique) do
    scope =
      if unique == true,
        do: [],
        else: Brando.Blueprint.UniqueFields.scope(unique, Keyword.get(unique, :prevent_collision))

    query = Enum.reduce([attribute.name | scope], schema, &unique_field_condition(&2, cs, &1))
    query = if cs.data.id, do: from(e in query, where: e.id != ^cs.data.id), else: query

    if Repo.one(from(e in query, select: e.id, limit: 1)),
      do:
        Error.fail!(
          dgettext(
            "content_transfer",
            "%{value1} is already in use. Update the matching entry or choose another value.",
            value1: Brando.Content.Transfer.Labels.field(attribute.name)
          )
        )
  end

  defp unique_field_condition(query, cs, field) do
    value = Changeset.get_field(cs, field)

    if is_nil(value),
      do: from(e in query, where: false),
      else: from(e in query, where: field(e, ^field) == ^value)
  end

  defp unique_keys(cs) do
    schema = cs.data.__struct__

    for attribute <- Brando.Blueprint.Attributes.__attributes__(schema),
        unique = attribute.opts[:unique],
        fields = Brando.Blueprint.UniqueFields.fields(attribute.name, unique),
        values = Enum.map(fields, &Changeset.get_field(cs, &1)),
        Enum.all?(values, &(!is_nil(&1))),
        do: {schema, fields, values}
  end

  defp validate_contracts!(data, bundle, bindings) do
    data
    |> EntryCodec.block_fields()
    |> List.flatten()
    |> Portable.walk(fn block ->
      if token = block["module_id"], do: validate_module_contract!(block, token, bundle, bindings)
    end)
  end

  defp validate_module_contract!(block, token, bundle, bindings) do
    module =
      bindings[token] ||
        Error.fail!(dgettext("content_transfer", "Resolve the required modules before reviewing content."))

    dep = bundle["dependencies"][token]
    Contracts.check!(block, dep["contract"], module)

    if dep["parent"] && bindings[dep["parent"]] && module.parent_id != bindings[dep["parent"]].id,
      do: Error.fail!(dgettext("content_transfer", "The child module belongs to a different destination parent."))

    if dep["table_template"] && bindings[dep["table_template"]] &&
         module.table_template_id != bindings[dep["table_template"]].id,
       do: Error.fail!(dgettext("content_transfer", "Map the table template used by the destination module."))
  end

  defp bundled_bindings(bundle, entries, supplied, phase) do
    by_key = Map.new(Enum.filter(entries, &(&1.issue == nil)), &{&1.source["key"], &1})

    Enum.reduce(bundle["dependencies"], %{}, fn {token, dep}, acc ->
      item = by_key[dep["entry_key"]]

      if item && supplied[token] in [nil, "bundle"],
        do: Map.put(acc, token, bundled_record(item, dep, phase)),
        else: acc
    end)
  end

  defp bundled_record(item, dep, phase) do
    entry = if phase in [:preview, :reserve], do: item.stub, else: item.entry

    cond do
      dep["kind"] != "identifier" -> entry
      phase == :preview -> preview_identifier!(item, entry)
      true -> persisted_identifier!(entry)
    end
  end

  defp preview_identifier!(item, entry) do
    identifier = Brando.Content.render_identifier(entry.__struct__, entry)

    existing =
      if entry.id > 0, do: Repo.get_by(Brando.Content.Identifier, schema: entry.__struct__, entry_id: entry.id)

    if item.mode == "reuse" && is_nil(existing),
      do:
        Error.fail!(
          dgettext(
            "content_transfer",
            "The existing entry has no saved link identifier. Run Sync identifiers in Utilities, then review the import again."
          )
        )

    %{identifier | id: if(existing, do: existing.id, else: entry.id)}
  end

  defp persisted_identifier!(entry) do
    generated = Brando.Content.render_identifier(entry.__struct__, entry)
    existing = Repo.get_by(Brando.Content.Identifier, schema: entry.__struct__, entry_id: entry.id)

    result =
      if existing,
        do: {:ok, %{generated | id: existing.id}},
        else: Brando.Content.create_identifier(entry.__struct__, entry)

    case result do
      {:ok, %Brando.Content.Identifier{} = identifier} -> identifier
      _ -> Error.fail!(dgettext("content_transfer", "The included entry does not support content links."))
    end
  end

  defp ordered(entries, bundle, supplied) do
    keys = MapSet.new(entries, & &1.source["key"])

    pending =
      Enum.map(entries, fn item ->
        refs = if item.mode == "reuse", do: [], else: Requirements.references(item.taken["data"], bundle["dependencies"])

        required =
          for token <- refs,
              supplied[token] in [nil, "bundle"],
              key = bundle["dependencies"][token]["entry_key"],
              MapSet.member?(keys, key),
              key != item.source["key"],
              bundle["dependencies"][token]["kind"] != "identifier",
              do: key

        {item, MapSet.new(required)}
      end)

    # Existing records already have stable identities, including self-links.
    available = MapSet.new(Enum.filter(entries, &(&1.mode in ~w(update reuse) && &1.destination)), & &1.source["key"])
    sort(pending, available, [])
  end

  defp sort([], _, result), do: result

  defp sort(pending, available, result) do
    {ready, remaining} = Enum.split_with(pending, fn {_, needs} -> MapSet.subset?(needs, available) end)

    if ready == [],
      do:
        Error.fail!(
          dgettext(
            "content_transfer",
            "New entries refer to each other in a cycle. Map one of those references to an existing entry, then review again."
          )
        )

    items = Enum.map(ready, &elem(&1, 0))
    sort(remaining, Enum.reduce(items, available, &MapSet.put(&2, &1.source["key"])), result ++ items)
  end

  def apply!(plan, actor) do
    Transfer.ensure_scope!(actor)
    Transfer.authorize_plan!(plan, actor)

    unless Transfer.applicable?(plan),
      do: Error.fail!(dgettext("content_transfer", "Resolve every blocking problem before importing."))

    case Transfer.receipt(plan.id, actor) do
      %Receipt{} = receipt -> {:ok, receipt}
      nil -> apply_new!(plan, actor)
    end
  end

  defp apply_new!(plan, actor) do
    media =
      for %{action: :create, token: token, dependency: %{"kind" => kind} = dep} <- plan.dependencies,
          kind in ~w(image file),
          into: %{},
          do: {token, dep}

    stage = Media.stage!(media, plan.archive.files, actor, plan.id)

    result =
      try do
        Repo.transaction(fn -> apply_locked!(plan, actor, stage) end)
      rescue
        error ->
          Media.cleanup(stage, false)
          reraise error, __STACKTRACE__
      end

    Media.cleanup(stage, match?({:ok, _}, result))

    case result do
      {:ok, receipt} -> {:ok, Transfer.refresh_receipt(receipt, actor)}
      error -> error
    end
  end

  defp apply_locked!(plan, actor, stage) do
    Ecto.Adapters.SQL.query!(Repo.repo(), "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      "brando-content-transfer:" <> Transfer.scope()
    ])

    if receipt = Transfer.receipt(plan.id, actor) do
      receipt
    else
      import!(plan, actor, stage)
    end
  end

  defp import!(plan, actor, stage) do
    # The page tree before any page, as a save that moves one takes them
    if Enum.any?(plan.entries, &match?(%Brando.Pages.Page{}, &1.entry)), do: Brando.Pages.lock_page_tree()
    # Queues behind a definition apply before it locks the modules the
    # imported blocks use (`Brando.Content.Blocks.lock_block_content_tables/0`)
    Brando.Content.Blocks.lock_block_content_tables()
    Transfer.lock_records!(%{fields: plan.entries, bindings: plan.bindings})
    guard_trashed_modules!(plan, actor)
    current = preview!(plan.archive, plan.targets, actor, dependencies: plan.supplied, operation_id: plan.id)

    unless current.fingerprint == plan.fingerprint && Transfer.applicable?(current),
      do: Error.fail!(dgettext("content_transfer", "The destination changed after preview. Review the import again."))

    before =
      current.entries
      |> Enum.reject(&(&1.mode == "reuse"))
      |> Map.new(&{&1.source["key"], before_snapshot(&1, actor)})

    bindings = Transfer.persist_dependencies!(current, stage, actor)
    {saved, bindings} = persist!(current, bindings, actor)
    update_breadcrumbs!(saved)
    label = plan.archive.bundle["source"]["label"]

    Activity.with_source(:import, fn ->
      Activity.with_batch(plan.id, fn ->
        Enum.each(saved, &Activity.imported(&1.entry, actor, &1.mode, label))
      end)
    end)

    after_entries = Map.new(saved, &{&1.source["key"], after_snapshot(&1, actor)})

    Transfer.insert_receipt!(%Receipt{
      id: plan.id,
      package_id: plan.archive.bundle["id"],
      fingerprint: plan.fingerprint,
      scope: Transfer.scope(),
      actor_id: actor_id(actor),
      before: before,
      after: after_entries,
      mappings: %{
        "version" => 2,
        "source" => plan.archive.bundle["source"]["scope"],
        "targets" => plan.targets,
        "created_order" => Enum.map(Enum.filter(saved, &(&1.mode == "create")), & &1.source["key"]),
        "dependencies" => Map.new(bindings, fn {token, record} -> {token, record.id} end),
        "requirements" => Map.new(plan.archive.bundle["dependencies"], fn {token, dep} -> {token, Value.digest(dep)} end),
        "created_images" =>
          for(
            %{action: :create, token: token, dependency: %{"kind" => "image"}} <- current.dependencies,
            do: bindings[token].id
          ),
        "transferred_media" =>
          for(
            %{action: :create, token: token, dependency: %{"kind" => kind} = dep} <- current.dependencies,
            kind in ~w(image file),
            do: %{"kind" => kind, "id" => bindings[token].id, "sha256" => dep["original"]["sha256"]}
          )
      }
    })
  end

  # A module put in the trash since the preview is refused by name, before
  # the preview is taken again, which would find only that something changed
  defp guard_trashed_modules!(plan, actor) do
    for %{mode: mode} = item <- plan.entries, mode != "reuse" do
      written = item.entry |> Transfer.field_changeset(item.params, actor) |> Changeset.apply_changes()
      Transfer.refuse_trashed_modules!(written, item.entry, item.destination.title, plan.bindings, actor)
    end
  end

  # A page's stored trail is the destination's: its parents and the site's
  # name there. The write skips the `Brando.Pages` mutations that store it.
  defp update_breadcrumbs!(saved) do
    pages = for %{entry: %Brando.Pages.Page{} = page} <- saved, do: page
    Enum.each(pages, fn page -> {:ok, _} = Brando.Pages.update_breadcrumbs(page) end)
    # The pages under them got a new trail too, and no save evicted those
    if pages != [], do: Brando.Cache.Query.evict_all(Brando.Pages.Page)
  end

  defp before_snapshot(%{mode: "update"} = item, actor) do
    state = %{Dependencies.new(actor, media: false) | redacted: true}
    {[source], state} = take!([%{schema: item.entry.__struct__, id: item.entry.id}], state)

    %{
      "entry" => source,
      "dependencies" => state.dependencies,
      "id" => item.entry.id,
      "schema" => to_string(item.entry.__struct__)
    }
  end

  defp before_snapshot(_item, _actor), do: %{"created" => true}

  defp after_snapshot(item, actor) do
    entry = EntryCodec.load!(item.entry.__struct__, item.entry.id, actor)

    %{
      "schema" => to_string(entry.__struct__),
      "id" => entry.id,
      "title" => Catalog.describe(entry).title,
      "fingerprint" => EntryCodec.fingerprint(entry),
      "held" => held(entry)
    }
  end

  defp persist!(plan, bindings, actor) do
    # Replace preview placeholders for existing bundled destinations first.
    existing = Enum.filter(plan.entries, &(&1.mode in ~w(update reuse)))
    bindings = Map.merge(bindings, bundled_bindings(plan.archive.bundle, existing, plan.supplied, :preview))
    # Allocate destination identities inside the transaction before creating
    # their polymorphic identifiers. This supports self-links and mutual entry
    # selections without inserting incomplete entry records.
    reserved = for item <- plan.entries, item.mode == "create", do: reserve_id!(item)
    reserved_ids = Map.new(reserved, &{&1.source["key"], &1.stub.id})
    bindings = Map.merge(bindings, bundled_bindings(plan.archive.bundle, reserved, plan.supplied, :reserve))
    available = MapSet.new(for {_, %Brando.Galleries.Gallery{id: id}} <- bindings, do: id)

    {saved, {bindings, _}} =
      Enum.map_reduce(
        ordered(plan.entries, plan.archive.bundle, plan.supplied) |> Enum.reject(&(&1.mode == "reuse")),
        {bindings, available},
        &persist_entry!(&1, &2, plan, reserved_ids, actor)
      )

    {saved, bindings}
  end

  defp reserve_id!(item) do
    id = Repo.next_id(item.entry.__struct__)

    unless is_integer(id),
      do: Error.fail!(dgettext("content_transfer", "This Blueprint needs a generated integer entry ID."))

    %{item | stub: %{item.stub | id: id}}
  end

  defp persist_entry!(item, {bindings, available}, plan, reserved_ids, actor) do
    validate_contracts!(item.data, plan.archive.bundle, bindings)
    data = taken(item.data, item, actor)
    params = EntryCodec.decode(data, item.entry.__struct__, bindings, actor)
    {params, available} = Ownership.galleries(params, actor, available)
    cs = changeset!(item, params, actor) |> Transfer.stamp_versions(bindings)
    {cs, available} = claim_galleries(cs, data, bindings, actor, available)
    cs = if item.mode == "create", do: Changeset.put_change(cs, :id, reserved_ids[item.source["key"]]), else: cs
    entry = if item.mode == "create", do: Repo.insert!(cs), else: Transfer.update_entry!(cs)

    if is_nil(Repo.get_by(Brando.Content.Identifier, schema: entry.__struct__, entry_id: entry.id)),
      do: Brando.Content.create_identifier(entry.__struct__, entry)

    if Map.has_key?(cs.changes, :publish_at), do: cancel_status_jobs(entry)

    if Map.has_key?(cs.changes, :publish_at) or Map.has_key?(cs.changes, :unpublish_at),
      do: {:ok, _} = Brando.Publisher.schedule_publishing(entry, cs, actor)

    saved = %{item | entry: EntryCodec.preload(entry)}
    bindings = Map.merge(bindings, bundled_bindings(plan.archive.bundle, [saved], plan.supplied, :persist))
    {saved, {bindings, available}}
  end

  defp claim_galleries(cs, node, bindings, actor, available) do
    schema = cs.data.__struct__

    {cs, available} =
      Enum.reduce(EntryCodec.references(schema), {cs, available}, fn
        {name, Brando.Galleries.Gallery, _, _}, acc -> claim_gallery_reference(acc, schema, name, node, bindings, actor)
        _, acc -> acc
      end)

    Enum.reduce(EntryCodec.owned(schema), {cs, available}, fn {name, _, _}, acc ->
      claim_owned_galleries(acc, name, node, bindings, actor)
    end)
  end

  defp claim_gallery_reference({cs, available}, schema, name, node, bindings, actor) do
    token = node["references"][to_string(name)]

    if EntryCodec.gallery_asset?(schema, name) && token do
      gallery = bindings[token]
      {params, available} = Ownership.galleries(%{"gallery_id" => gallery.id}, actor, available)
      gallery = Repo.get!(Brando.Galleries.Gallery, params["gallery_id"])
      {Changeset.put_assoc(cs, name, gallery), available}
    else
      {cs, available}
    end
  end

  defp claim_owned_galleries({cs, available}, name, node, bindings, actor) do
    value = Map.get(cs.changes, name)
    nodes = List.wrap(node["owned"][to_string(name)])

    if value do
      # Replacement changesets also contain old children marked for deletion.
      {children, {available, _}} =
        Enum.map_reduce(List.wrap(value), {available, nodes}, &claim_child_galleries(&1, &2, bindings, actor))

      updated = if is_list(value), do: children, else: List.first(children)
      {%{cs | changes: Map.put(cs.changes, name, updated)}, available}
    else
      {cs, available}
    end
  end

  defp claim_child_galleries(child, {available, remaining}, bindings, actor) do
    if child.action in [:replace, :delete] do
      {child, {available, remaining}}
    else
      [node | rest] = remaining
      {child, available} = claim_galleries(child, node, bindings, actor, available)
      {child, {available, rest}}
    end
  end

  def restore!(receipt, actor) do
    Activity.with_source(:import, fn ->
      Activity.with_batch(receipt.id, fn -> do_restore!(receipt, actor) end)
    end)
  end

  defp do_restore!(receipt, actor) do
    current =
      Map.new(receipt.after, fn {key, expected} ->
        entry = EntryCodec.load!(expected["schema"], expected["id"], actor, :update, lock: true)
        Transfer.lock_records!(%{fields: [%{entry: entry}], bindings: %{}})
        entry = EntryCodec.load!(expected["schema"], expected["id"], actor)

        # A receipt of an older release has no digest
        unless EntryCodec.fingerprint?(entry, expected["fingerprint"]) and expected["held"] in [nil, held(entry)],
          do:
            Error.fail!(
              dgettext(
                "content_transfer",
                "Content changed after this import. Recovery would overwrite newer edits."
              )
            )

        {key, entry}
      end)

    restored =
      Enum.flat_map(receipt.before, fn {key, snapshot} ->
        if snapshot["created"], do: [], else: restore_updated!(snapshot, current[key], actor)
      end)

    # Once every entry has its parent back: a trail follows the parents
    update_breadcrumbs!(restored)

    created = Enum.map(receipt.mappings["created_order"] || [], &current[&1])
    ensure_unused!(created)
    Enum.each(created, &ensure_not_translation_source!/1)
    # Undo creation in reverse dependency order. These rows were created by
    # this operation and have passed the full-entry edit check above.
    Enum.each(Enum.reverse(receipt.mappings["created_order"] || []), fn key ->
      entry = current[key]
      Catalog.authorize!(actor, :delete, entry)
      if Map.get(entry, :status) == :published, do: Catalog.authorize!(actor, :publish, entry)
      cancel_status_jobs(entry)
      delete_owned!(entry)
      Brando.Translations.entries_deleted(entry.__struct__, [entry.id])
      Brando.Drafts.entries_deleted(entry.__struct__, [entry.id])
      Activity.import_undone(entry, actor, :delete)
    end)

    # Delete identifiers after all owned selections. Their FK cascades must not
    # remove another created entry's selections before that entry is recovered.
    Enum.each(created, &Brando.Content.delete_identifier(&1.__struct__, &1))
  end

  defp restore_updated!(snapshot, entry, actor) do
    source = snapshot["entry"]

    bundle = %{
      "format" => "brando-content",
      "version" => 2,
      "id" => Ecto.UUID.generate(),
      "created_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "source" => %{"scope" => Transfer.scope(), "label" => "Recovery"},
      "entries" => [source],
      "fields" => fields([source]),
      "definitions" => nil,
      "dependencies" => snapshot["dependencies"]
    }

    mappings =
      Map.new(bundle["dependencies"], fn {token, dep} ->
        {token, if(dep["kind"] == "gallery", do: "create", else: dep["source_id"])}
      end)

    targets = %{source["key"] => %{"mode" => "update", "id" => entry.id, "publication" => "source"}}
    plan = recovery_plan!(bundle, targets, mappings, actor)
    Transfer.lock_records!(%{fields: plan.entries, bindings: plan.bindings})
    # Its dependencies read again under their locks: one may have gone to the trash
    plan = recovery_plan!(bundle, targets, mappings, actor)
    bindings = Transfer.persist_dependencies!(plan, %{items: %{}}, actor)
    {saved, _bindings} = persist!(plan, bindings, actor)
    Activity.import_undone(entry, actor, :update)
    saved
  end

  defp recovery_plan!(bundle, targets, mappings, actor) do
    plan = preview!(%{bundle: bundle, files: %{}}, targets, actor, dependencies: mappings, recovery: true)

    unless Transfer.applicable?(plan),
      do:
        Error.fail!(
          dgettext("content_transfer", "Recovery needs attention: %{problems}", problems: Enum.join(plan.problems, " "))
        )

    plan
  end

  defp delete_owned!(entry) do
    schema = entry.__struct__

    {before, after_entry} =
      EntryCodec.owned(schema)
      |> Enum.filter(fn {name, _, _} -> name in schema.__schema__(:associations) end)
      |> Enum.split_with(fn {name, _, _} ->
        !match?(%Ecto.Association.BelongsTo{}, schema.__schema__(:association, name))
      end)

    Enum.each(before, fn {name, _, _} -> Enum.each(List.wrap(Map.get(entry, name)), &delete_owned!/1) end)
    Repo.delete!(entry)
    Enum.each(after_entry, fn {name, _, _} -> Enum.each(List.wrap(Map.get(entry, name)), &delete_owned!/1) end)
  end

  # An entry made the source of synchronized translations since the import
  # stays: deleting it would leave them without one.
  defp ensure_not_translation_source!(%schema{} = entry) do
    with {:error, :group_has_synchronized_members} <- Brando.Translations.guard_delete(schema, entry) do
      title = Catalog.describe(entry).title

      Error.fail!(
        if Brando.Translations.trashed_synchronized_targets?(schema, entry.id) do
          dgettext(
            "content_transfer",
            "%{entry} became the source of synchronized translations after this import, and one in the trash counts too. Restore it from the trash, then make it independent or make it the source, before recovering.",
            entry: title
          )
        else
          dgettext(
            "content_transfer",
            "%{entry} became the source of synchronized translations after this import. Make them independent, or make one of them the source, before recovering.",
            entry: title
          )
        end
      )
    end
  end

  defp cancel_status_jobs(entry) do
    args = Brando.Tenant.Job.attach(%{schema: to_string(entry.__struct__), id: entry.id, status: "published"})

    Repo.delete_all(
      from(j in Oban.Job, where: j.worker == "Brando.Worker.EntryPublisher" and fragment("? @> ?", j.args, ^args))
    )
  end

  defp ensure_unused!([]), do: :ok

  defp ensure_unused!(created) do
    prefix = Brando.Tenant.current_prefix() || "public"

    columns =
      Ecto.Adapters.SQL.query!(
        Repo.repo(),
        "SELECT table_schema, table_name, column_name FROM information_schema.columns WHERE table_schema = ANY($1)",
        [Enum.uniq([prefix, "public"])]
      )
      |> Map.fetch!(:rows)
      |> Enum.group_by(fn [prefix, table, _] -> {prefix, table} end, fn [_, _, column] -> column end)

    has_column? = fn schema, name ->
      key = {schema.__schema__(:prefix) || prefix, schema.__schema__(:source)}
      to_string(schema.__schema__(:field_source, name) || name) in (columns[key] || [])
    end

    owned = created |> Enum.flat_map(&EntryCodec.records/1) |> Enum.filter(&(Map.get(&1, :id) != nil))
    allowed = Enum.group_by(owned, & &1.__struct__, & &1.id)
    identifiers = Enum.flat_map(created, &entry_identifier/1)
    schemas = referencing_schemas(owned)

    Enum.each(created ++ identifiers, fn target ->
      Enum.each(schemas, &ensure_unreferenced!(&1, target, allowed, has_column?))
    end)

    Enum.each(identifiers, &ensure_identifier_unused!(&1, allowed, has_column?))
  end

  defp entry_identifier(entry) do
    case Repo.get_by(Brando.Content.Identifier, schema: entry.__struct__, entry_id: entry.id) do
      nil -> []
      identifier -> [identifier]
    end
  end

  defp referencing_schemas(owned) do
    (Brando.Authorization.Catalog.schemas() ++ Enum.map(owned, & &1.__struct__))
    |> then(fn schemas ->
      schemas ++ Enum.flat_map(schemas, fn schema -> Enum.map(EntryCodec.owned(schema), &elem(&1, 1)) end)
    end)
    |> Enum.uniq()
    |> Enum.filter(&(function_exported?(&1, :__schema__, 1) && is_binary(&1.__schema__(:source))))
  end

  defp ensure_unreferenced!(schema, target, allowed, has_column?) do
    Enum.each(schema.__schema__(:associations), fn name ->
      case schema.__schema__(:association, name) do
        %Ecto.Association.BelongsTo{related: related, owner_key: key} when related == target.__struct__ ->
          ensure_not_referenced_by!(schema, key, target, allowed, has_column?)

        _ ->
          :ok
      end
    end)
  end

  defp ensure_not_referenced_by!(schema, key, target, allowed, has_column?) do
    ids = allowed[schema] || []
    query = from(e in schema, where: field(e, ^key) == ^target.id, select: 1, limit: 1)
    query = if :id in schema.__schema__(:fields), do: from(e in query, where: e.id not in ^ids), else: query
    if has_column?.(schema, key) && Repo.one(query), do: used!()
  end

  defp ensure_identifier_unused!(identifier, allowed, has_column?) do
    outside_blocks =
      (Brando.Content.Blocks.list_block_ids_with_identifier_in_refs(identifier.id) ++
         Brando.Content.Blocks.list_block_ids_with_identifier_in_html_vars(identifier.id)) --
        (allowed[Brando.Content.Block] || [])

    if outside_blocks != [], do: used!()

    for schema <- Catalog.entry_schemas(),
        attribute <- Brando.Blueprint.Attributes.__attributes__(schema),
        attribute.type in [:text, :string],
        attribute.name in schema.__schema__(:fields),
        has_column?.(schema, attribute.name) do
      ids = allowed[schema] || []

      query =
        from(e in schema,
          where: e.id not in ^ids and ilike(field(e, ^attribute.name), "%data-identifier-id%"),
          select: field(e, ^attribute.name)
        )

      if Enum.any?(Repo.all(query), &Brando.RichText.contains_identifier?(&1, identifier.id)), do: used!()
    end
  end

  defp used!,
    do:
      Error.fail!(
        dgettext(
          "content_transfer",
          "Other content now references an entry created by this import. Remove those references before recovering."
        )
      )

  defp actor_id(%Brando.Authorization.Scope{user_id: id}), do: id
  defp actor_id(%{id: id}), do: id
end
