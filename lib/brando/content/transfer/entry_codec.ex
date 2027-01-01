defmodule Brando.Content.Transfer.EntryCodec do
  use Gettext, backend: Brando.Gettext
  @moduledoc false
  import Ecto.Query, only: [from: 2]
  alias Brando.Blueprint.{Attributes, Relations, Sensitive}
  alias Brando.Content.Definition.Value
  alias Brando.Content.Transfer.{Catalog, Dependencies, Error, Portable}
  alias Brando.Drafts.Params
  alias Brando.Repo
  alias Ecto.Association.NotLoaded

  @system ~w(id uid creator_id updated_by_id inserted_at updated_at edited_at content_modified_at deleted_at marked_as_deleted password password_confirmation password_hash)a
  @media %{
    Brando.Images.Image => "image",
    Brando.Files.File => "file",
    Brando.Videos.Video => "video",
    Brando.Galleries.Gallery => "gallery",
    Brando.Content.Identifier => "identifier",
    Brando.Content.Palette => "palette",
    Brando.Content.Module => "module",
    Brando.Content.ModuleSet => "module_set",
    Brando.Content.TableTemplate => "table_template",
    Brando.Pages.Fragment => "fragment"
  }

  def schema!(name) do
    schema =
      Brando.Authorization.Catalog.schema(name) ||
        Error.fail!(dgettext("content_transfer", "The entry's Blueprint is not registered on this site."))

    unless is_binary(schema.__schema__(:source)) && function_exported?(schema, :changeset, 5),
      do: Error.fail!(dgettext("content_transfer", "Only saved Blueprint entries can be transferred."))

    schema
  end

  def load!(name, id, actor, action \\ :read, opts \\ []) do
    schema = schema!(name)
    query = from(e in schema, where: e.id == ^Catalog.id!(id)) |> Catalog.scoped_query(schema, actor, action)
    query = if opts[:lock], do: from(e in query, lock: "FOR UPDATE"), else: query

    entry =
      Repo.one(query) || Error.fail!(dgettext("content_transfer", "The entry is no longer available in this workspace."))

    if Map.get(entry, :deleted_at), do: Error.fail!(dgettext("content_transfer", "The entry has been deleted."))
    Catalog.authorize!(actor, action, entry)
    preload(entry)
  end

  @doc """
  `entry` with everything it owns, as deep as that goes: its blocks, its galleries
  and its rows, and the records of a many-to-many. A relation is read once for all
  the rows of a level that have it, however many they are.

  What is loaded stays as it is. A stored version can lack a relation its schema has
  got since (`Brando.EntryDocument`): that has nothing to load. Takes a list of
  entries of one schema too.
  """
  def preload(entries) when is_list(entries), do: preload_rows(entries, 0)
  def preload(entry), do: [entry] |> preload_rows(0) |> hd()

  defp preload_rows([], _depth), do: []

  defp preload_rows(_rows, depth) when depth > 20,
    do: Error.fail!(dgettext("content_transfer", "Owned entry content exceeds 20 nested levels."))

  defp preload_rows([%schema{} | _] = rows, depth) do
    associations = schema.__schema__(:associations)
    owned = for {name, _related, _owner_key} <- owned(schema), do: name
    collections = for {name, _, _, :many} <- references(schema), do: name

    galleries =
      Enum.filter(associations, &(Map.get(schema.__schema__(:association, &1), :related) == Brando.Galleries.Gallery))

    blocks =
      if function_exported?(schema, :__blocks_fields__, 0), do: Brando.Content.BlockPreloads.for_schema(schema), else: []

    relations = blocks ++ galleries ++ collections ++ Enum.filter(owned, &(&1 in associations))
    rows = Enum.reduce(relations, rows, &load(&2, &1))
    rows = Enum.reduce(galleries, rows, &map_rows(&2, &1, fn galleries -> load(galleries, :gallery_objects) end))
    Enum.reduce(owned, rows, &map_rows(&2, &1, fn rows -> preload_rows(rows, depth + 1) end))
  end

  defp load([], _preload), do: []

  # Only for the rows that don't have it: in a list, Ecto gives what one row has
  # loaded to the others with the same key, and to all without one, which new rows
  # are. It reads all of them from where the first one is, so each site's go by
  # themselves.
  defp load(rows, preload) do
    name = with {name, _query} <- preload, do: name
    preload = with name when is_atom(name) <- preload, do: in_order(hd(rows), name)

    loaded =
      rows
      |> Enum.filter(&match?(%{^name => %NotLoaded{}}, &1))
      |> Enum.chunk_by(&prefix/1)
      |> Enum.flat_map(&Repo.preload(&1, [preload]))

    {rows, []} =
      Enum.map_reduce(rows, loaded, fn
        %{^name => %NotLoaded{}}, [row | loaded] -> {row, loaded}
        row, loaded -> {row, loaded}
      end)

    rows
  end

  defp prefix(%{__meta__: %{prefix: prefix}}), do: prefix
  defp prefix(_embed), do: nil

  # One query reads the rows of many records, and gives those of each in any order
  # where the relation names none (as `EntryDocument.complete/1` sorts them)
  defp in_order(%schema{}, name) do
    case schema.__schema__(:association, name) do
      %{cardinality: :many, preload_order: order, queryable: queryable, related: related}
      when order in [[], [asc: :sequence]] ->
        order = Enum.filter([:sequence], &(&1 in related.__schema__(:fields))) ++ related.__schema__(:primary_key)
        {name, from(row in queryable, order_by: ^order)}

      _ ->
        name
    end
  end

  @doc """
  `records` with what `fun` makes of all the rows they have in `name`, given to it
  as one list. Records without the key, or that don't have it loaded, stay.
  """
  @spec map_rows([struct()], atom(), ([struct()] -> [struct()])) :: [struct()]
  def map_rows(records, name, fun) do
    rows = records |> Enum.flat_map(&List.wrap(rows(&1, name))) |> fun.()

    {records, []} =
      Enum.map_reduce(records, rows, fn record, rows ->
        case rows(record, name) do
          nil ->
            {record, rows}

          held when is_list(held) ->
            {held, rows} = Enum.split(rows, length(held))
            {Map.put(record, name, held), rows}

          _row ->
            {Map.put(record, name, hd(rows)), tl(rows)}
        end
      end)

    records
  end

  defp rows(record, name) do
    case record do
      %{^name => %NotLoaded{}} -> nil
      %{^name => rows} -> rows
      _ -> nil
    end
  end

  def blank(schema) do
    Enum.reduce(schema.__schema__(:associations), struct(schema), fn name, entry ->
      assoc = schema.__schema__(:association, name)
      Map.put(entry, name, if(assoc.cardinality == :many, do: [], else: nil))
    end)
  end

  def attributes(schema, owner_key \\ nil) do
    fields =
      if function_exported?(schema, :__naming__, 0),
        do: Enum.map(Attributes.__attributes__(schema), & &1.name),
        else: schema.__schema__(:fields)

    foreign_keys =
      for name <- schema.__schema__(:associations),
          %Ecto.Association.BelongsTo{owner_key: key} <- [schema.__schema__(:association, name)],
          do: key

    Enum.reject(
      fields,
      &(&1 in (@system ++ foreign_keys ++ schema.__schema__(:embeds) ++ [owner_key]) ||
          &1 in schema.__schema__(:virtual_fields) || String.starts_with?(to_string(&1), "rendered_"))
    )
  end

  @doc "The `attributes/2` that the Blueprint redacts, or that are named as a password: a bundle has none of them."
  def redacted(schema), do: schema |> attributes() |> Enum.filter(&Sensitive.field?(schema, &1))

  @doc """
  What `entry` and the rows it owns have in what a bundle leaves out: what is `redacted/1`,
  and what is named as a password in a map. Of each: what `Labels.field/1` calls it, where
  it is, and the value. Not for anybody to see.

  Where it is has its schema, the id of its record and its name. A record without an id,
  and an item of a list in a map, can only be told by what they have: with the value.
  """
  @spec redacted_values(struct()) :: [{term(), {module(), [term()], [term()], term()}, term()}]
  def redacted_values(%schema{} = entry) do
    id = Enum.map(schema.__schema__(:primary_key), &Map.get(entry, &1))
    redacted = redacted(schema)

    own =
      for field <- redacted,
          do: {field, {schema, id, [field], if(id == [], do: entry |> Map.get(field))}, Map.get(entry, field)}

    in_maps =
      for field <- attributes(schema) -- redacted, {keys, value} <- passwords(Map.get(entry, field), []) do
        told = if id == [] or :item in keys, do: value
        {called([field | keys]), {schema, id, [field | keys], told}, value}
      end

    in_rows =
      for {name, _related, _key} <- owned(schema),
          rows = rows(entry, name),
          {row, number} <- rows |> List.wrap() |> Enum.with_index(1),
          {field, place, value} <- redacted_values(row),
          do: {{name, if(is_list(rows), do: number), field}, place, value}

    own ++ in_maps ++ in_rows
  end

  # What is named as a password in a map, with the keys that lead to it
  defp passwords(map, keys) when is_map(map) and not is_struct(map) do
    Enum.flat_map(map, fn {key, value} ->
      if Sensitive.password?(key),
        do: [{keys ++ [to_string(key)], value}],
        else: passwords(value, keys ++ [to_string(key)])
    end)
  end

  defp passwords(list, keys) when is_list(list), do: Enum.flat_map(list, &passwords(&1, keys ++ [:item]))
  defp passwords(_value, _keys), do: []

  defp called([name]), do: name
  defp called([:item | keys]), do: called(keys)
  defp called([name | keys]), do: {name, nil, called(keys)}

  @doc "`value`, an attribute's, without what is named as a password in the maps in it."
  def without_passwords(map) when is_map(map) and not is_struct(map),
    do: for({key, value} <- map, not Sensitive.password?(key), into: %{}, do: {key, without_passwords(value)})

  def without_passwords(list) when is_list(list), do: Enum.map(list, &without_passwords/1)
  def without_passwords(value), do: value

  @doc """
  `params` of `entry`, or of a row, that a bundle has, with the passwords that the maps in
  it have. An item of a list in one is the stored item when it has the same but for those.
  """
  @spec keep_passwords(map(), struct()) :: map()
  def keep_passwords(params, %schema{} = entry) do
    for field <- attributes(schema), key = to_string(field), is_map_key(params, key), reduce: params do
      params -> Map.update!(params, key, &with_passwords(&1, entry |> Map.get(field) |> data()))
    end
  end

  defp with_passwords(new, stored) when is_map(new) and is_map(stored) do
    passwords = Map.filter(stored, fn {key, _value} -> Sensitive.password?(key) end)
    Map.merge(passwords, Map.new(new, fn {key, value} -> {key, with_passwords(value, stored[key])} end))
  end

  defp with_passwords(new, stored) when is_list(new) and is_list(stored) do
    {items, _left} =
      Enum.map_reduce(new, stored, fn item, left ->
        alike = Enum.find(left, &(without_passwords(&1) == item))
        {with_passwords(item, alike), List.delete(left, alike)}
      end)

    items
  end

  defp with_passwords(new, _stored), do: new

  # An attribute with all that is in its maps, whatever that is called
  defp data(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), data(value)} end)

  defp data(list) when is_list(list), do: Enum.map(list, &data/1)
  defp data(value), do: Params.snapshot(value)

  @doc "What was left out of `node`, an entry's data in a bundle, and of its rows, as `Labels.field/1` names it."
  @spec left_out(map()) :: [String.t() | {String.t(), nil, term()}]
  def left_out(node) do
    own = for name <- Map.get(node, "left_out", []), do: name |> List.wrap() |> called()

    in_rows =
      for {name, rows} <- Enum.sort(node["owned"]), row <- List.wrap(rows), left_out <- left_out(row), uniq: true do
        {name, nil, left_out}
      end

    own ++ in_rows
  end

  @doc """
  `node`, an entry's data in a bundle, without what is left out of one. A bundle from
  before this has such values. They are in `left_out/1` then.
  """
  @spec leave_out(map(), module()) :: map()
  def leave_out(node, schema) do
    owned =
      for {name, related, _key} <- owned(schema), key = to_string(name), into: %{} do
        rows = node["owned"][key]
        {key, if(is_list(rows), do: Enum.map(rows, &leave_out(&1, related)), else: rows && leave_out(rows, related))}
      end

    Map.merge(node, %{"owned" => owned}) |> leave_out_own(schema)
  end

  # Of a name in a map, the keys that lead to it
  defp leave_out_own(node, schema) do
    {redacted, attributes} = Map.split(node["attributes"], Enum.map(redacted(schema), &to_string/1))
    in_maps = for {keys, value} <- passwords(attributes, []), do: {Enum.reject(keys, &(&1 == :item)), value}
    had = for {name, value} <- Enum.to_list(redacted) ++ in_maps, value not in [nil, ""], do: name
    node = Map.put(node, "attributes", without_passwords(attributes))

    case Enum.uniq(Map.get(node, "left_out", []) ++ had) do
      [] -> node
      names -> Map.put(node, "left_out", names)
    end
  end

  def owned(schema) do
    declarations = if function_exported?(schema, :__naming__, 0), do: Relations.__relations__(schema), else: []

    declared = Enum.flat_map(declarations, &owned_declaration(schema, &1))

    # Plain embedded schemas still have an Ecto-owned embed contract.
    embeds =
      for name <- schema.__schema__(:embeds),
          name not in Enum.map(declared, &elem(&1, 0)),
          do: {name, schema.__schema__(:embed, name).related, nil}

    declared ++ embeds
  end

  defp owned_declaration(schema, rel) do
    cond do
      rel.opts[:module] == :blocks ->
        []

      rel.type in [:embeds_one, :embeds_many] ->
        embed = schema.__schema__(:embed, rel.name)
        [{rel.name, embed.related, nil}]

      owned_children?(rel) ->
        assoc = schema.__schema__(:association, rel.name)
        [{rel.name, assoc.related, assoc.related_key}]

      owned_parent?(rel) ->
        assoc = schema.__schema__(:association, rel.name)
        [{rel.name, assoc.related, nil}]

      true ->
        []
    end
  end

  defp owned_children?(rel), do: rel.type == :entries || (rel.type in [:has_many, :has_one] && rel.opts[:cast])

  defp owned_parent?(rel),
    do: rel.type == :belongs_to && rel.opts[:cast] && !Map.has_key?(@media, rel.opts[:module])

  def references(schema, owner_key \\ nil) do
    owned_names = Enum.map(owned(schema), &elem(&1, 0))
    declarations = if function_exported?(schema, :__naming__, 0), do: Relations.__relations__(schema), else: []

    Enum.flat_map(schema.__schema__(:associations), fn name ->
      assoc = schema.__schema__(:association, name)

      cond do
        name in owned_names ->
          []

        match?(%Ecto.Association.BelongsTo{}, assoc) && assoc.owner_key not in (@system ++ [owner_key]) ->
          [{name, assoc.related, assoc.owner_key, :one}]

        match?(%Ecto.Association.ManyToMany{}, assoc) && Enum.any?(declarations, &(&1.name == name && &1.opts[:cast])) ->
          [{name, assoc.related, nil, :many}]

        true ->
          []
      end
    end)
  end

  @doc """
  The data of `entry` in a bundle, without what is `redacted/1`, of which it has the names.
  With `redacted: true` in `state` it has the values, for what an import is undone with.
  """
  def encode(entry, state, owner_key \\ nil, depth \\ 0)

  def encode(_, _, _, depth) when depth > 20,
    do: Error.fail!(dgettext("content_transfer", "Owned entry content exceeds 20 nested levels."))

  def encode(entry, state, owner_key, depth) do
    schema = entry.__struct__
    own = %{"attributes" => Map.new(attributes(schema, owner_key), &{to_string(&1), entry |> Map.get(&1) |> data()})}
    own = if state.redacted, do: own, else: leave_out_own(own, schema)
    {attrs, state} = authored(own["attributes"], &Portable.encode_values/2, state)

    {refs, state} = Enum.map_reduce(references(schema, owner_key), state, &encode_reference(entry, &1, &2))

    {children, state} =
      Enum.map_reduce(owned(schema), state, fn {name, _, parent_key}, acc ->
        {value, acc} =
          case Map.get(entry, name) do
            nil -> {nil, acc}
            values when is_list(values) -> Enum.map_reduce(values, acc, &encode(&1, &2, parent_key, depth + 1))
            value -> encode(value, acc, parent_key, depth + 1)
          end

        {{to_string(name), value}, acc}
      end)

    {blocks, state} =
      Enum.map_reduce(Catalog.fields(schema), state, fn field, acc ->
        joins = Map.get(entry, field.association, [])
        {blocks, acc} = Enum.map_reduce(joins, acc, &Portable.encode(&1.block, &2))
        {{field.name, blocks}, acc}
      end)

    {Map.merge(own, %{
       "attributes" => attrs,
       "references" => Map.new(refs),
       "owned" => Map.new(children),
       "blocks" => Map.new(blocks)
     }), state}
  end

  defp encode_reference(entry, {name, related, _key, :many}, acc) do
    {tokens, acc} =
      entry
      |> Repo.preload(name)
      |> Map.fetch!(name)
      |> Enum.map_reduce(acc, fn record, acc -> reference(related, record.id, acc) end)

    {{to_string(name), tokens}, acc}
  end

  defp encode_reference(entry, {name, related, key, _cardinality}, acc) do
    {tokens, acc} = reference(related, Map.get(entry, key), acc)
    {{to_string(name), tokens}, acc}
  end

  defp reference(_, nil, state), do: {nil, state}

  defp reference(schema, id, state) do
    if kind = @media[schema], do: Dependencies.add(kind, id, state), else: Dependencies.add_entry(schema, id, state)
  end

  def validate!(node, schema, dependencies, owner_key \\ nil, depth \\ 0)

  def validate!(_, _, _, _, depth) when depth > 20,
    do: Error.fail!(dgettext("content_transfer", "Owned entry content exceeds 20 nested levels."))

  def validate!(node, schema, dependencies, owner_key, depth) do
    Value.keys!(node, ~w(attributes references owned blocks left_out), "entry content")
    validate_left_out!(node["left_out"] || [], schema)
    Value.keys!(node["attributes"], Enum.map(attributes(schema, owner_key), &to_string/1), "entry attributes")
    refs = references(schema, owner_key)
    Value.keys!(node["references"], Enum.map(refs, &to_string(elem(&1, 0))), "entry relationships")

    Enum.each(refs, &validate_reference!(node, dependencies, &1))

    owned = owned(schema)
    Value.keys!(node["owned"], Enum.map(owned, &to_string(elem(&1, 0))), "owned entry content")
    Enum.each(owned, &validate_owned!(node, schema, dependencies, depth, &1))

    Value.keys!(node["blocks"], Enum.map(Catalog.fields(schema), & &1.name), "entry block fields")
    Enum.each(node["blocks"], &validate_block_field!(&1, dependencies))

    authored(
      node["attributes"],
      fn value, acc ->
        Portable.validate_values!(value, dependencies)
        {value, acc}
      end,
      nil
    )

    # Authored fields are complete snapshots. Never silently accept a truncated entry.
    unless complete_entry?(node, schema, owner_key, refs, owned),
      do:
        Error.fail!(
          dgettext(
            "content_transfer",
            "The entry fields differ from the destination Blueprint. Deploy the matching schema before importing."
          )
        )

    :ok
  end

  defp validate_left_out!(names, schema) do
    redacted = Enum.map(redacted(schema), &to_string/1)
    others = Enum.map(attributes(schema), &to_string/1) -- redacted

    unless is_list(names) &&
             Enum.all?(names, fn
               [name | [_ | _] = keys] ->
                 name in others && Enum.all?(keys, &is_binary/1) && Sensitive.password?(List.last(keys))

               name ->
                 name in redacted
             end),
           do: Error.fail!(dgettext("content_transfer", "The bundle leaves out a field that it has to have."))
  end

  defp validate_reference!(node, dependencies, {name, related, _, cardinality}) do
    value = node["references"][to_string(name)]

    unless is_nil(value) || (cardinality == :many && is_list(value)) || (cardinality == :one && is_binary(value)),
      do: Error.fail!(dgettext("content_transfer", "Invalid entry relationship %{value1}.", value1: name))

    Enum.each(List.wrap(value), &validate_reference_token!(dependencies, related, name, &1))
  end

  defp validate_reference_token!(dependencies, related, name, token) do
    dep =
      dependencies[token] ||
        Error.fail!(dgettext("content_transfer", "An entry relationship is missing from the bundle."))

    expected = @media[related] || "entry"

    unless dep["kind"] == expected && (expected != "entry" || dep["schema"] == to_string(related)),
      do:
        Error.fail!(
          dgettext("content_transfer", "The relationship %{value1} has an incompatible content type.", value1: name)
        )
  end

  defp validate_owned!(node, schema, dependencies, depth, {name, related, parent_key}) do
    contract = schema.__schema__(:association, name) || schema.__schema__(:embed, name)
    value = node["owned"][to_string(name)]

    unless (contract.cardinality == :many && is_list(value)) ||
             (contract.cardinality == :one && (is_nil(value) || is_map(value))),
           do: Error.fail!(dgettext("content_transfer", "Invalid owned collection %{value1}.", value1: name))

    Enum.each(List.wrap(node["owned"][to_string(name)]), &validate!(&1, related, dependencies, parent_key, depth + 1))
  end

  defp validate_block_field!({_, blocks}, dependencies) do
    unless is_list(blocks), do: Error.fail!(dgettext("content_transfer", "Invalid entry block field."))
    Portable.validate_blocks!(blocks, dependencies)
  end

  defp complete_entry?(node, schema, owner_key, refs, owned) do
    redacted = Enum.map(redacted(schema), &to_string/1)
    attributes = Enum.map(attributes(schema, owner_key), &to_string/1)

    Enum.sort(Map.keys(node["attributes"]) -- redacted) == Enum.sort(attributes -- redacted) &&
      Enum.sort(Map.keys(node["references"])) == Enum.sort(Enum.map(refs, &to_string(elem(&1, 0)))) &&
      Enum.sort(Map.keys(node["owned"])) == Enum.sort(Enum.map(owned, &to_string(elem(&1, 0)))) &&
      Enum.sort(Map.keys(node["blocks"])) == Enum.sort(Enum.map(Catalog.fields(schema), & &1.name))
  end

  def block_fields(node) do
    Map.values(node["blocks"]) ++
      Enum.flat_map(node["owned"], fn {_, value} -> Enum.flat_map(List.wrap(value), &block_fields/1) end)
  end

  def decode(node, schema, bindings, actor, opts \\ []) do
    uids =
      Keyword.get_lazy(opts, :uids, fn ->
        node
        |> block_fields()
        |> List.flatten()
        |> Portable.walk(& &1["uid"])
        |> Map.new(&{&1, Brando.Utils.generate_uid()})
      end)

    {attrs, _} =
      authored(node["attributes"], fn value, acc -> {Portable.decode_values(value, bindings, uids), acc} end, nil)

    attrs =
      Enum.reduce(references(schema, opts[:owner_key]), attrs, &decode_reference(&2, node, schema, bindings, &1))

    attrs =
      Enum.reduce(owned(schema), attrs, fn {name, related, parent_key}, params ->
        child_opts = Keyword.merge(opts, uids: uids, owner_key: parent_key)
        decoded = decode_owned(node["owned"][to_string(name)], related, bindings, actor, child_opts)
        Map.put(params, to_string(name), decoded)
      end)

    if opts[:without_blocks] do
      attrs
    else
      Enum.reduce(Catalog.fields(schema), attrs, &decode_block_field(&2, &1, node, schema, bindings, {actor, uids}))
    end
  end

  defp decode_reference(params, node, schema, bindings, {name, _related, key, cardinality}) do
    value = node["references"][to_string(name)]
    decoded = decode_reference_value(bindings, value, cardinality)

    if gallery_asset?(schema, name) do
      # Gallery asset changesets accept nested data, while other assets cast FKs.
      Map.put(params, to_string(name), gallery_params(bindings, value))
    else
      Map.put(params, to_string(key || name), decoded)
    end
  end

  defp decode_reference_value(bindings, value, :many), do: Enum.map(value || [], &resolve!(bindings, &1).id)

  defp decode_reference_value(bindings, value, _cardinality) do
    if value, do: resolve!(bindings, value).id
  end

  defp gallery_params(bindings, value) do
    if value do
      gallery = resolve!(bindings, value)

      # A preview's own has the params (`Transfer.preview_bindings/2`)
      objects =
        if gallery.id && gallery.id > 0,
          do: Enum.map(Repo.preload(gallery, :gallery_objects).gallery_objects, &Params.snapshot/1),
          else: gallery.gallery_objects

      %{
        "config_target" => gallery.config_target,
        "gallery_objects" => Enum.map(objects, &Map.take(&1, ~w(image_id video_id config sequence)))
      }
    else
      ""
    end
  end

  defp decode_owned(nil, _related, _bindings, _actor, _opts), do: nil

  defp decode_owned(list, related, bindings, actor, opts) when is_list(list),
    do: Enum.map(list, &decode(&1, related, bindings, actor, opts))

  defp decode_owned(child, related, bindings, actor, opts), do: decode(child, related, bindings, actor, opts)

  defp decode_block_field(params, field, node, schema, bindings, {actor, uids}) do
    joins =
      Portable.decode(
        node["blocks"][field.name],
        bindings,
        schema.__schema__(:association, field.association).related,
        actor.id,
        uids
      )
      |> Enum.map(&Brando.Content.Transfer.adapt(&1, bindings))
      |> Enum.with_index(fn block, n -> %{"block" => block, "sequence" => n} end)

    Map.put(params, to_string(field.association), joins)
  end

  defp resolve!(bindings, token),
    do:
      bindings[token] ||
        Error.fail!(dgettext("content_transfer", "Resolve the entry's referenced content before importing."))

  def gallery_asset?(schema, name),
    do:
      function_exported?(schema, :__naming__, 0) &&
        Enum.any?(Brando.Blueprint.Assets.__assets__(schema), &(&1.name == name && &1.type == :gallery))

  # User-authored JSON keys are not block transport keys. Only rich-text values
  # carry typed link tokens; a custom map's image_id/source_id stays ordinary data.
  defp authored(value, fun, state) when is_map(value) do
    {pairs, state} =
      Enum.map_reduce(value, state, fn {key, value}, state ->
        {value, state} = authored(value, fun, state)
        {{key, value}, state}
      end)

    {Map.new(pairs), state}
  end

  defp authored(value, fun, state) when is_list(value), do: Enum.map_reduce(value, state, &authored(&1, fun, &2))
  defp authored(value, fun, state) when is_binary(value), do: fun.(value, state)
  defp authored(value, _, state), do: {value, state}

  def fingerprint(entry), do: entry |> snapshot() |> without_derived(entry) |> Value.digest()

  @doc """
  Whether `entry` still has the `fingerprint` recorded when it was imported:
  a fingerprint from before brando_234 digested its vars' instructions as
  text, one from before brando_225 its `rich_text` vars as `html`, and an
  earlier one a page's `breadcrumbs`.
  """
  def fingerprint?(entry, fingerprint) do
    snapshot = snapshot(entry)

    fingerprint in for(
      snapshot <- [without_derived(snapshot, entry), snapshot],
      snapshot <- [snapshot, Brando.Content.Transfer.Contracts.with_plain_instructions(snapshot)],
      snapshot <- [snapshot, Brando.Content.Transfer.Contracts.with_html_vars(snapshot)],
      do: Value.digest(snapshot)
    )
  end

  @doc false
  # A page's trail is computed from its parents and the site's name
  # (`Brando.Pages.update_breadcrumbs/1`): a recompute is no edit.
  def without_derived(snapshot, %Brando.Pages.Page{}), do: Map.delete(snapshot, "breadcrumbs")
  def without_derived(snapshot, _entry), do: snapshot

  def records(%Brando.Content.Block{} = block) do
    [
      block
      | Enum.flat_map([:children, :refs, :vars, :table_rows, :block_identifiers], fn name ->
          Enum.flat_map(List.wrap(Map.get(block, name)), &records/1)
        end)
    ]
  end

  def records(%NotLoaded{}), do: []

  def records(entry) do
    children =
      Enum.flat_map(owned(entry.__struct__), fn {name, _, _} ->
        Enum.flat_map(List.wrap(Map.get(entry, name)), &records/1)
      end)

    blocks =
      Enum.flat_map(Catalog.fields(entry.__struct__), fn field ->
        Enum.flat_map(Map.get(entry, field.association, []), fn join -> [join | records(join.block)] end)
      end)

    [entry | children ++ blocks]
  end

  @doc "`Brando.Drafts.Params.snapshot/1` of `entry` with the rows and records it owns, as `fingerprint/1` digests it."
  def snapshot(entry) do
    owned = owned(entry.__struct__)
    fields = Map.drop(entry, Enum.map(owned, &elem(&1, 0)))

    Enum.reduce(owned, Params.snapshot(fields), fn {name, _, _}, acc ->
      value =
        case Map.get(entry, name) do
          nil -> nil
          values when is_list(values) -> Enum.map(values, &snapshot/1)
          child -> snapshot(child)
        end

      Map.put(acc, to_string(name), value)
    end)
  end
end
