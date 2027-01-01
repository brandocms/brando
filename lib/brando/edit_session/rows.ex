defmodule Brando.EditSession.Rows do
  @moduledoc """
  The rows of an entry's lists, as registers in `Brando.EditSession.Entry`.

  | Register | Key | Value |
  | --- | --- | --- |
  | Membership, per row | `{:member, list, row, nil}` | `:present` or `:absent` |
  | Order, per list | `{:order, list, nil, nil}` | the row keys, in order |
  | Leaf, per row and input | `{:leaf, list, row, name}` | the raw input |

  A list is an address: `[:quotes]`, or `[:sections, "id-1", :links]` for one
  inside a row, so every level is named by identity. A row inside a one-to-one
  field is in a list of at most one. A leaf's `name` is the column, or
  `{column, key}` in a column that is a map of inputs (`keyed?/2`): a
  localized text has one a language, and a picture in a gallery one for each
  setting of its use there.

  A gallery is a row too, the one its field points to, and its pictures are a
  list in it: `[:photos, "id-7", :gallery_objects]`. A picture's image or
  video is a leaf like any other, so one used twice is two rows.

  Only what an editor touched has a register. The stored entry supplies the
  rest (`read/2`), and the rows an editor sees are both together
  (`arrange/4`).

  ## Names

  A row's key is given once: `id-…` for a row that was stored when it was
  first seen, `new-…` for one an editor added. The id an added row is stored
  under is reserved before the first write that holds it and kept in its
  membership (`:row_id`), so its two names stay one row (`canonical/2`).

  Rows without a primary key are named by their list's stored rows and their
  position in them. The order register keeps which keys a save gave to the
  positions it wrote (`:named`). A list written by anyone else has other
  stored rows, and so new names: its rows are new ones. The one row of a
  one-to-one field stays the same row whoever writes it, until an editor
  clears the field and starts another (`only_key/0`).

  Removed rows stay in the order, which is the place an undo returns them to.
  """

  import Brando.EditSession.RowKey

  alias Brando.EditSession.Rows.Read
  alias Brando.Galleries.GalleryObject
  alias Brando.Type.I18nString

  @type list_address :: [atom() | String.t(), ...]
  @type key :: {:member | :order | :leaf, list_address(), String.t() | nil, term()}

  defmodule Read do
    @moduledoc "An entry as it was read, with its rows by name."
    defstruct [:entry, :names, lists: %{}, overrides: %{}]
  end

  def member(list, row), do: {:member, list, row, nil}
  def order(list), do: {:order, list, nil, nil}
  def leaf(list, row, name), do: {:leaf, list, row, name}

  @doc "Not a register: the key that the next row of a one-to-one list will have, among what a form shows."
  def implicit(list), do: {:implicit, list, nil, nil}

  @doc "The fields a list runs through: `[:sections, :links]` for any section's links."
  def shape(list), do: Enum.filter(list, &is_atom/1)

  @doc "The entry's own field a row key is under."
  def field({_, [field | _], _, _}), do: field

  @doc """
  What a row key is of, as `Brando.EntryDocument.says?/2` takes it: each row by the
  id it is stored under, nil for one that isn't.
  """
  def address({_kind, list, row, name}, names) do
    {steps, _above} =
      Enum.map_reduce(list ++ List.wrap(row), [], fn
        field, above when is_atom(field) -> {field, above ++ [field]}
        row, above -> {{:id, stored_id(above, row, names)}, above ++ [row]}
      end)

    steps ++ List.wrap(name && column(name))
  end

  defp stored_id(_list, "id-" <> id, _names), do: id
  defp stored_id(list, row, names), do: names.ids[{list, row}]

  @doc "The schema of the rows at `list` in an entry of `schema`."
  def schema(schema, list) do
    Enum.reduce(shape(list), schema, fn field, schema ->
      %{related: related} = schema.__schema__(:embed, field) || schema.__schema__(:association, field)
      related
    end)
  end

  @doc "The gallery fields of `schema`."
  def galleries(schema),
    do:
      if(function_exported?(schema, :__gallery_fields__, 0),
        do: Enum.map(schema.__gallery_fields__(), & &1.name),
        else: []
      )

  @doc "The type of a row's column, a virtual one's too."
  def type(schema, column), do: schema.__schema__(:type, column) || schema.__schema__(:virtual_type, column)

  @doc "Whether each key of a column's map is an input of its own."
  def keyed?(schema, column), do: settings?(schema, column) or type(schema, column) == I18nString

  @doc """
  Whether `column` holds what is set for one use of a picture in a gallery
  (its caption, alt text and playback). A setting that isn't there has the
  library's value.
  """
  def settings?(schema, column), do: schema == GalleryObject and column == :config

  @doc "The inputs in a value of the column that is `keyed?/2`, by key."
  def parts(schema, column, value),
    do: if(settings?(schema, column), do: to_input(:map, value) || %{}, else: languages(value))

  @doc "The leaf's column, without its key."
  def column({name, _key}), do: name
  def column(name), do: name

  @doc "The row registers among `fields` (a session's fields or a replica), by row key."
  def registers(fields) do
    for {key, field} <- fields, key = unwrap(key), is_row_key(key), into: %{}, do: {key, field}
  end

  @doc "The `registers` of a row: whether it is there, its inputs, and the rows in its lists."
  def within(registers, list, row) do
    for {{_kind, in_list, in_row, _name}, _held} = register <- registers,
        List.starts_with?(in_list ++ List.wrap(in_row), list ++ [row]),
        into: %{},
        do: register
  end

  defp unwrap({:entry, key}), do: key
  defp unwrap(key), do: key

  ## Names

  @doc """
  What the registers know about names: `aliases`, the key of a row by its
  list and another name of it, `ids`, the reserved id of an added row, and
  `only`, the key of the stored row of a one-to-one field without row ids.
  """
  def names(registers) do
    named = for {{:order, list, _, _}, %{named: [_ | _] = named}} <- registers, do: {list, named}

    positions =
      for {list, named} <- named,
          {digest, keys} <- named,
          {key, index} <- Enum.with_index(keys),
          into: %{},
          do: {{list, position_key(digest, index)}, key}

    # The last one started: their keys are numbered
    only =
      Map.new(named, fn {list, named} ->
        {list, named |> Enum.map(&hd(elem(&1, 1))) |> Enum.max_by(&{byte_size(&1), &1})}
      end)

    base = %{ids: %{}, aliases: positions, only: only}

    # An outer row can itself go by two names in the address of a list
    registers
    |> Enum.filter(&match?({{:member, _, _, _}, %{row_id: id}} when not is_nil(id), &1))
    |> Enum.sort_by(fn {{_, list, row, _}, _} -> {length(list), row} end)
    |> Enum.reduce(base, fn {{_, list, row, _}, %{row_id: id}}, names ->
      list = canonical_list(list, names)
      row = names.aliases[{list, row}] || row
      stored = "id-#{id}"

      names
      |> put_in([:ids, {list, row}], id)
      |> then(&if(stored == row, do: &1, else: put_in(&1, [:aliases, {list, stored}], row)))
    end)
  end

  @doc "`key` with every row in it by the one name the registers use."
  def canonical({kind, list, row, name}, names) do
    list = canonical_list(list, names)
    {kind, list, canonical_row(list, row, names), name}
  end

  def canonical(key, _names), do: key

  def canonical_list([field | rest], names) do
    rest
    |> Enum.chunk_every(2)
    |> Enum.reduce([field], fn [row, field], list -> list ++ [canonical_row(list, row, names), field] end)
  end

  def canonical_row(_, nil, _), do: nil
  def canonical_row(list, row, names), do: Map.get(names.aliases, {list, row}, row)

  @doc "Whether `author` has removed `row` of `list`, or a row around it, as `registers` have it."
  def removed_by?(registers, list, row, author) do
    case {registers[member(list, row)], Enum.split(list, -2)} do
      {%{value: :absent, operation: %{author_id: ^author}}, _} -> true
      {_, {[], _}} -> false
      {_, {outer, [owner, _]}} -> removed_by?(registers, outer, owner, author)
    end
  end

  @doc """
  `registers` under the names they know. Two editors can have seen one row
  under its two names while no session told them so: `merge` joins what each
  holds.
  """
  def unify(registers, merge) do
    names = registers |> registers() |> names()
    if names.aliases == %{}, do: registers, else: rename(registers, names, merge)
  end

  @doc "`registers` under the names in `names`."
  def rename(registers, names, merge) do
    Enum.reduce(registers, %{}, fn {key, register}, renamed ->
      register = canonical_order(key, register, names)
      Map.update(renamed, canonical(key, names), register, &merge.(&1, register))
    end)
  end

  defp canonical_order({:order, list, _, _}, register, names) do
    list = canonical_list(list, names)
    canonical = fn keys -> if is_list(keys), do: keys |> Enum.map(&canonical_row(list, &1, names)) |> Enum.uniq() end
    register |> Map.replace_lazy(:value, canonical) |> Map.replace_lazy(:initial, canonical)
  end

  defp canonical_order(_, register, _), do: register

  @doc "What a save called the positions it wrote, newest first (`{digest, keys}`)."
  def keep_named(newer, older),
    do: ((newer || []) ++ (older || [])) |> Enum.uniq_by(&elem(&1, 0)) |> Enum.take(8)

  @doc "`registers` with what a save called the positions it wrote, `%{list => {digest, keys}}`."
  def name_positions(registers, named) do
    Enum.reduce(named, registers, fn {list, positions}, registers ->
      named = keep_named([positions], registers[order(list)][:named])
      Map.update(registers, order(list), %{named: named}, &Map.put(&1, :named, named))
    end)
  end

  @doc "The key of position `index` in a list whose stored rows have `digest`."
  def position_key(digest, index), do: "new-at-#{digest}-#{index}"

  @doc "What tells the stored rows of a list without row ids from another writer's."
  def digest(rows), do: rows |> Enum.map(&plain/1) |> Brando.Drafts.checksum() |> binary_part(0, 12)

  defp plain(%_{} = row), do: row |> Ecto.embedded_dump(:json) |> json()
  defp plain(row), do: row

  defp json(value), do: value |> Jason.encode!() |> Jason.decode!()

  ## The stored entry

  @doc "`entry` with its rows by name, for every list the registers are in."
  def read(%Read{} = read, _registers), do: read

  def read(entry, registers) do
    names = names(registers)
    lists = for {{_, list, _, _}, _} <- registers, uniq: true, do: list
    %Read{entry: entry, names: names, lists: Map.new(lists, &{&1, stored_rows(entry, &1, names)})}
  end

  @doc """
  The rows of `list` as `entry` holds them, `{key, row}` in order.
  `:unloaded` when the entry was read without them, `:gone` when the row the
  list is in isn't there.
  """
  def stored_rows(entry, [field], names), do: named_rows(entry, field, [field], names)

  def stored_rows(entry, list, names) do
    {outer, [row, field]} = Enum.split(list, -2)

    with rows when is_list(rows) <- stored_rows(entry, outer, names) do
      case List.keyfind(rows, row, 0) do
        {_, owner} -> named_rows(owner, field, list, names)
        nil -> :gone
      end
    end
  end

  @doc "The rows `owner`, an entry or a row, has in `field`, whose address is `list`: `{key, row}`."
  def named_rows(owner, field, list, names) do
    case Map.get(owner, field) do
      %Ecto.Association.NotLoaded{} -> :unloaded
      rows when is_list(rows) -> many(rows, list, names)
      nil -> []
      row -> one(row, list, names)
    end
  end

  # Rows without an id are named by what the list holds and their place in it
  defp many(rows, list, names) do
    digest = if Enum.all?(rows, &id/1), do: nil, else: digest(rows)
    Enum.with_index(rows, &{canonical_row(list, stored_key(id(&1), digest, &2), names), &1})
  end

  defp stored_key(nil, digest, index), do: position_key(digest, index)
  defp stored_key(id, _, _), do: "id-#{id}"

  # A one-to-one row that could have an id and has none is not stored: a
  # default struct, whose values the form shows.
  defp one(row, list, names) do
    cond do
      id = id(row) -> [{canonical_row(list, "id-#{id}", names), row}]
      keyless?(row) -> [{names.only[list] || only_key(), row}]
      true -> []
    end
  end

  defp id(row), do: Map.get(row, :id)
  defp keyless?(%schema{}), do: schema.__schema__(:primary_key) == []
  defp keyless?(_), do: false

  @doc """
  The key of the row in a one-to-one field whose rows have no id, and of the
  first one started in any. Those started after it was cleared have a number
  after it.
  """
  def only_key, do: "new-only"

  @doc "The stored value under a row key: `:unloaded` when `read` says nothing about it."
  def stored(%Read{overrides: overrides}, key) when is_map_key(overrides, key), do: overrides[key]

  def stored(%Read{} = read, {kind, list, row, name}) do
    rows = Map.get_lazy(read.lists, list, fn -> stored_rows(read.entry, list, read.names) end)
    found = is_list(rows) && List.keyfind(rows, row, 0)

    case {kind, rows, found} do
      {_, rows, _} when is_atom(rows) -> :unloaded
      {:order, rows, _} -> Enum.map(rows, &elem(&1, 0))
      {:member, _, nil} -> :absent
      {:member, _, _} -> :present
      {:leaf, _, nil} -> :unloaded
      {:leaf, _, {_, row}} -> row |> as_stored(name) |> input(name)
    end
  end

  # A virtual column is never stored: a row starts it over with every read,
  # whatever the struct a write returned still holds.
  defp as_stored(%schema{} = row, column) when is_atom(column),
    do: if(schema.__schema__(:type, column), do: row, else: struct(schema))

  defp as_stored(row, _), do: row

  @doc """
  A row's column as the document holds it: a string, number, boolean, list
  or map with string keys, never a struct. Casting it gives the value back.
  """
  def input(%schema{} = row, {column, key}), do: parts(schema, column, Map.get(row, column))[key]
  def input(%schema{} = row, column), do: to_input(type(schema, column), Map.get(row, column))
  def input(row, {column, language}), do: languages(Map.get(row, column))[language]
  def input(row, column), do: Map.get(row, column)

  @doc "A localized value as language → text. A plain string is the default language's."
  def languages(value) do
    case I18nString.cast(value) do
      {:ok, values} -> values
      :error -> %{}
    end
  end

  def to_input(_, %Ecto.Association.NotLoaded{}), do: nil
  def to_input(_, value) when is_nil(value) or is_boolean(value) or is_number(value) or is_binary(value), do: value
  def to_input(_, value) when is_atom(value), do: Atom.to_string(value)

  def to_input(type, value) do
    case type && Ecto.Type.embedded_dump(type, value, :json) do
      {:ok, dumped} -> json(dumped)
      _ -> Brando.Drafts.Params.snapshot(value)
    end
  rescue
    _ -> Brando.Drafts.Params.snapshot(value)
  end

  ## Order

  @doc """
  `current`, the order the session holds, with `row` after the row `anchor`
  (first when nil). `base` is the order its editor saw: rows the session
  hasn't heard of are put where that editor has them.
  """
  def place(current, base, {row, anchor}) do
    order = (current || []) |> merge(base) |> List.delete(row)

    case anchor && Enum.find_index(order, &(&1 == anchor)) do
      nil when is_nil(anchor) -> [row | order]
      nil -> order ++ [row]
      index -> List.insert_at(order, index + 1, row)
    end
  end

  @doc """
  The order of a list's rows: `stored`, the keys of the stored ones, and
  `added`, those not stored yet. Once someone has moved a stored row, the
  register decides. Otherwise the stored order does, and a row that isn't
  stored goes beside its neighbour in the register.
  """
  def arrange(register, stored, added) do
    value = (register && register.value) || []

    moved? =
      register != nil and register[:pending?] == true and Enum.any?(register[:moved] || %{}, &(elem(&1, 0) in stored))

    {lead, other} = if moved?, do: {value, stored}, else: {stored, value}
    shown = MapSet.new(stored ++ added)
    placed = lead |> merge(other) |> Enum.filter(&MapSet.member?(shown, &1))
    placed ++ Enum.reject(added, &(&1 in placed))
  end

  @doc "The register of an order with the moves that `stored` shows taken off it."
  def settle_moves(%{moved: moved, value: value} = register, stored) do
    if common(value, stored) == common(stored, value),
      do: %{register | moved: Map.reject(moved, fn {row, _} -> row in stored end)},
      else: register
  end

  def settle_moves(register, _), do: register

  @doc """
  The order `value` after a read found `stored`. The rows both hold are
  compared: in the same order `value` stays as it is, with the places of the
  rows not stored yet. Otherwise the stored order wins, and the other rows
  go beside their nearest neighbour.
  """
  def conform(value, stored) do
    if common(value, stored) == common(stored, value), do: value, else: merge(stored, value)
  end

  @doc "The order `value` with `rows` back where `stored` has them."
  def put_back(value, stored, rows), do: merge(value -- Enum.filter(rows, &(&1 in stored)), stored)

  @doc "The keys of `order` that `other` holds too."
  def common(order, other) do
    other = MapSet.new(other)
    Enum.filter(order, &MapSet.member?(other, &1))
  end

  @doc """
  `lead` with the rows only `other` has: each after the nearest row before it
  in `other` that `lead` has, else before the nearest one after it, else last.
  """
  def merge(lead, lead), do: lead
  def merge([], other), do: Enum.uniq(other)

  def merge(lead, other) do
    anchors = MapSet.new(lead)
    {prefix, anchored} = other |> Enum.uniq() |> Enum.split_while(&(not MapSet.member?(anchors, &1)))
    insert_runs(lead, prefix, anchored, anchors)
  end

  defp insert_runs(lead, prefix, [], _anchors), do: lead ++ prefix

  defp insert_runs(lead, prefix, [first | rest], anchors) do
    {_, following} =
      Enum.reduce(rest, {first, %{}}, fn key, {anchor, following} ->
        if MapSet.member?(anchors, key),
          do: {key, following},
          else: {anchor, Map.update(following, anchor, [key], &[key | &1])}
      end)

    Enum.flat_map(lead, fn key ->
      before = if key == first, do: prefix, else: []
      before ++ [key | Enum.reverse(Map.get(following, key, []))]
    end)
  end

  @doc "The moves, `{row, anchor}`, that take `from` to `to`, as few as there can be."
  def moves(from, to) do
    from = common(from, to)
    to = common(to, from)
    if from == to, do: [], else: fewest_moves(from, to)
  end

  defp fewest_moves(from, to) do
    position = from |> Enum.with_index() |> Map.new()
    kept = to |> Enum.map(&position[&1]) |> longest_run() |> MapSet.new(&Enum.at(from, &1))

    {moves, _} =
      Enum.flat_map_reduce(to, nil, fn row, anchor ->
        {if(MapSet.member?(kept, row), do: [], else: [{row, anchor}]), row}
      end)

    moves
  end

  # The longest increasing run of positions: the rows that kept their order
  defp longest_run(positions) do
    positions
    |> Enum.reduce([], fn position, runs ->
      best = runs |> Enum.filter(&(hd(&1) < position)) |> Enum.max_by(&length/1, fn -> [] end)
      runs ++ [[position | best]]
    end)
    |> Enum.max_by(&length/1, fn -> [] end)
  end
end
