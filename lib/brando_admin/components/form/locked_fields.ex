defmodule BrandoAdmin.Components.Form.LockedFields do
  @moduledoc """
  Entry fields the form shows a user but does not let them change, taken out
  of the params before the cast. A value the browser sends for one is not an
  edit, whether the input renders locked or not:

    * for everyone, a top-level input declared `readonly: true` or
      `disabled: true`;
    * for anyone but a superuser, a top-level input declared
      `readonly: :unless_superuser` or `disabled: :unless_superuser`, and every
      field of a `superuser` fieldset;
    * for everyone, a field the schema's `:creator` trait lists as `derived`
      (one a processing pipeline writes, such as an image's `sizes`) that the
      form has no input for.

  An image's `path` is one: the crop editor writes to it, so a path set from
  the form would write outside the media root.

  A locked input keeps its saved value, or one the server put in the form
  (`server_values/5`): a new entry's default params, a translation or, for
  a superuser, a revision's working copy. A value that reached the form from
  the browser (a recovery copy, a picker) is not one. While the saved value is
  empty it takes the input's `default:` (`defaults/3`), as the browser shows a
  date, date-time or color input's.

  A writer past the form (a transfer bundle, a stored revision) holds the same
  fields for anyone but a superuser (`held_keys/2`, `hold/3`), and the locked
  inputs of the entry's rows (`hold_rows/5`). A bundle's rows are told by what is
  in their other inputs (`identify_rows/3`). A content proposal that sets a locked
  one is refused (`written_rows/4`), and its added rows are held.

  A locked `:slug` input whose value is empty is filled in from its source
  on the server (`derive_slugs/5`), as the browser's Slug hook fills in an
  unlocked one, so a new entry still gets its slug.
  """

  alias Brando.Blueprint.Forms.Form
  alias Brando.Blueprint.Forms.Subform
  alias Brando.Blueprint.Sensitive
  alias Brando.HTML.Tree
  alias Brando.Trait.Creator
  alias BrandoAdmin.Components.Form.SlugHook
  alias Ecto.Changeset

  require Logger

  @doc """
  `params` without the fields a user may not change in `schema`'s `blueprint`
  form. `superuser?` answers for the user, with
  `Brando.Authorization.Boundary.superuser?/1` when a save decides on it, as
  in every function here that takes it. A locked input takes its value in `values` (`server_values/5`) when
  it differs from `entry`'s, or its default in `defaults` (`defaults/3`)
  while `entry`'s is empty, cast again.
  """
  @spec lock(map() | nil, module(), struct() | nil, boolean(), {map(), map()}, struct()) :: map() | nil
  def lock(params, schema, %Form{} = blueprint, superuser?, {values, defaults}, entry) when is_map(params) do
    params = drop(params, schema, blueprint, superuser?)
    Enum.reduce(locked_inputs(blueprint, superuser?), params, &keep(&2, schema, &1, {values, defaults}, entry))
  end

  def lock(params, _schema, _blueprint, _superuser?, _values, _entry), do: params

  @doc """
  `params` (after `lock/6`) with a slug for each locked `:slug`
  inputs that `changeset`, cast from them, leaves empty: generated from its
  `source:` fields in `changeset` as the browser's Slug hook generates one,
  with its `prefix:` and `camel_case:`. The Slug hook fills in an empty slug
  only, so a saved entry's slug stays its URL. Cast again when it differs.
  """
  @spec derive_slugs(map() | nil, Changeset.t(), module(), struct() | nil, boolean()) :: map() | nil
  def derive_slugs(params, %Changeset{} = changeset, schema, %Form{} = blueprint, superuser?) when is_map(params) do
    for %{type: :slug, name: name, opts: opts} <- locked_inputs(blueprint, superuser?),
        is_list(opts) and opts[:source] != nil,
        key = key(schema, name),
        key != nil,
        blank?(Changeset.get_field(changeset, key)),
        slug = generate_slug(changeset, opts),
        slug != "",
        reduce: params,
        do: (params -> Map.put(params, to_string(key), slug))
  end

  def derive_slugs(params, _changeset, _schema, _blueprint, _superuser?), do: params

  # As `assets/src/hooks/Slug`: the sources' values joined with `-`, then
  # slugified, and the prefix in front of a slug that isn't empty
  defp generate_slug(changeset, opts) do
    joined = opts[:source] |> List.wrap() |> Enum.map_join("-", &source_value(Changeset.get_field(changeset, &1)))
    slug = if opts[:camel_case], do: SlugHook.camel_case(joined), else: SlugHook.slugify(joined)

    case slug do
      "" -> ""
      slug -> slug_prefix(opts[:prefix], changeset) <> slug
    end
  end

  # The value as its input holds it: a date as `2026-10-26`, a date-time as
  # the DateTimePicker writes it (`toISOString`, `2026-10-26T12:30:00.000Z`).
  # A language map, an embed or a list has no single input.
  defp source_value(nil), do: ""
  defp source_value(%DateTime{} = value), do: value |> DateTime.shift_zone!("Etc/UTC") |> iso_milliseconds()
  defp source_value(%NaiveDateTime{} = value), do: value |> DateTime.from_naive!("Etc/UTC") |> iso_milliseconds()
  defp source_value(value) when is_struct(value), do: if(String.Chars.impl_for(value), do: to_string(value), else: "")
  defp source_value(value) when is_map(value) or is_list(value), do: ""
  defp source_value(value), do: to_string(value)

  defp iso_milliseconds(%DateTime{microsecond: {microsecond, _}} = value),
    do: DateTime.to_iso8601(%{value | microsecond: {div(microsecond, 1000) * 1000, 3}})

  defp slug_prefix(prefix, changeset) when is_function(prefix, 1), do: prefix.(changeset) || ""
  defp slug_prefix(prefix, _changeset) when is_binary(prefix), do: prefix
  defp slug_prefix(_prefix, _changeset), do: ""

  defp blank?(value), do: value in [nil, ""]

  @doc """
  The values `changeset`, which the server built, gives the locked inputs
  where they differ from `entry`'s, by field: what `lock/6` keeps.
  """
  @spec server_values(Changeset.t(), module(), struct() | nil, boolean(), struct()) :: map()
  def server_values(%Changeset{} = changeset, schema, %Form{} = blueprint, superuser?, entry) do
    for input <- locked_inputs(blueprint, superuser?),
        key = key(schema, input.name),
        key != nil,
        value <- [Changeset.get_field(changeset, key)],
        value != Map.get(entry, key),
        into: %{},
        do: {key, value}
  end

  def server_values(_changeset, _schema, _blueprint, _superuser?, _entry), do: %{}

  @doc "The `default:` of each locked input that has one, resolved, by field."
  @spec defaults(module(), struct() | nil, boolean()) :: map()
  def defaults(schema, %Form{} = blueprint, superuser?) do
    for %{opts: opts} = input <- locked_inputs(blueprint, superuser?),
        is_list(opts) and Keyword.has_key?(opts, :default),
        key = key(schema, input.name),
        key != nil,
        into: %{},
        do: {key, resolve(Keyword.get(opts, :default))}
  end

  def defaults(_schema, _blueprint, _superuser?), do: %{}

  defp resolve(default) when is_function(default, 0), do: default.()
  defp resolve(default), do: default

  @doc "The params keys `drop/4` takes out: the field names, and a media input's foreign key."
  @spec keys(module(), struct() | nil, boolean()) :: [atom()]
  def keys(schema, %Form{} = blueprint, superuser?), do: params_for(schema, fields(schema, blueprint, superuser?))
  def keys(_schema, _blueprint, _superuser?), do: []

  @doc """
  The params keys a writer past the form holds for anyone but a superuser:
  those some form of `schema` locks and none offers unlocked, as a field another
  form lets the user write is theirs to write. With `form`, the one it acts for,
  also those that form locks, whichever form offers them.
  """
  @spec held_keys(module(), struct() | nil) :: [atom()]
  def held_keys(schema, %Form{} = form), do: Enum.uniq(keys(schema, form, false) ++ held_keys(schema, nil))

  def held_keys(schema, nil) do
    forms = forms(schema)
    locked = Enum.flat_map(forms, &fields(schema, &1, false))

    offered =
      for form <- forms,
          held = fields(schema, form, false),
          %{name: name} <- inputs(form),
          name not in held,
          offered <- names(schema, name),
          do: offered

    params_for(schema, locked |> Enum.uniq() |> Enum.reject(&(&1 in offered)))
  end

  @doc """
  String-keyed `params` for `entry` without the fields `held_keys/2` holds,
  each taking its input's `default:` while `entry`'s value is empty.
  """
  @spec hold(map(), module(), struct()) :: map()
  def hold(params, schema, entry) do
    held = held_keys(schema, nil)

    defaults =
      for form <- forms(schema),
          {key, value} <- defaults(schema, form, false),
          key in held,
          is_nil(Map.get(entry, key)),
          into: %{},
          do: {to_string(key), value}

    params |> Map.drop(Enum.map(held, &to_string/1)) |> Map.merge(defaults)
  end

  @doc """
  `params` for `entry`, those of a writer past the form, with the locked inputs of
  its rows as a save by anyone but a superuser gives them (`lock_row_params/5`).
  Which those are goes by `form` as in `held_keys/2`. A row changed here has
  string keys. With `added: true` only the rows that `entry` doesn't have.
  """
  @spec hold_rows(map(), module(), struct() | nil, struct(), keyword()) :: map()
  def hold_rows(params, schema, form, entry, opts \\ []) do
    for %{subform: %{name: name}} = locked <- held_subforms(schema, form),
        key <- [name, to_string(name)],
        is_map_key(params, key),
        reduce: params do
      params -> Map.update!(params, key, &(&1 |> string_keys() |> lock_params(locked, entry, opts)))
    end
  end

  @doc """
  String-keyed `params` for `entry` whose rows have no ids, a transfer bundle's, with
  the id of the stored row that each is. Two rows are the same when they have the same in
  every input that some form leaves open and point at the same records; each stored one is
  used once, in order, and any other row is a new one. A relation of one record has that
  one.
  """
  @spec identify_rows(map(), module(), struct()) :: map()
  def identify_rows(params, schema, entry) do
    # Forms that lock different inputs each have the relation
    for {name, related} <- schema |> held_subforms(nil) |> Enum.map(&{&1.subform.name, &1.related}) |> Enum.uniq(),
        rows = params[to_string(name)],
        reduce: params do
      params ->
        Map.put(
          params,
          to_string(name),
          identify(rows, Map.get(entry, name), telling_keys(schema, name, related), related)
        )
    end
  end

  # What each row says is read once, and looked up
  defp identify(rows, stored, open, related) when is_list(rows) do
    fields = rows |> Enum.map(&Map.take(&1, open)) |> fields_in(related)

    left =
      stored |> List.wrap() |> Enum.map(&{&1, comparable(&1, fields)}) |> Enum.group_by(fn {_row, {key, _}} -> key end)

    {rows, _left} =
      Enum.map_reduce(rows, left, fn row, left ->
        {stored, left} = take_alike(left, comparable(row, fields))
        {identify(row, stored, open, related), left}
      end)

    rows
  end

  defp identify(row, %{__struct__: related} = stored, _open, related),
    do: for(key <- related.__schema__(:primary_key), into: row, do: {to_string(key), Map.get(stored, key)})

  defp identify(row, _stored, _open, _related), do: row

  defp take_alike(left, {key, asked}) do
    alike = Map.get(left, key, [])

    case Enum.find(alike, fn {_stored, {_key, other}} -> same_values?(asked, other) end) do
      nil -> {nil, left}
      {stored, _} = found -> {stored, Map.put(left, key, List.delete(alike, found))}
    end
  end

  # The params that tell a row: of the inputs that some form leaves open, and of the
  # records it points at, which no input need show
  defp telling_keys(schema, name, related) do
    held = for {relation, input} <- held_in_rows(schema), relation == to_string(name), do: input

    inputs =
      for form <- forms(schema),
          %{name: ^name, sub_fields: inputs} <- inputs(form),
          %{name: input} <- inputs,
          do: names(related, input)

    records =
      for name <- related.__schema__(:associations), assoc = related.__schema__(:association, name) do
        case assoc do
          %Ecto.Association.BelongsTo{owner_key: key} -> [name, key]
          %Ecto.Association.ManyToMany{} -> [name]
          _rows -> []
        end
      end

    for names <- inputs ++ records,
        names = Enum.map(names, &to_string/1),
        not Enum.any?(names, &(&1 in held)),
        name <- names,
        uniq: true,
        do: name
  end

  # The fields that the params of rows have: each with its type, or with the fields in it
  # for a gallery, a record or a list of them. The order of a list tells, and not its numbers.
  defp fields_in(rows, related) do
    # A record that isn't there is an empty text
    rows = Enum.filter(rows, &is_map/1)
    keys = related.__schema__(:fields) ++ related.__schema__(:associations)
    names = rows |> Enum.flat_map(&Map.keys/1) |> Enum.uniq() |> Enum.sort()

    for name <- names, key = Enum.find(keys, &(to_string(&1) == name)) do
      case row_key(related, key) != key && (related.__schema__(:association, key) || related.__schema__(:embed, key)) do
        false -> {name, key, related.__schema__(:type, key)}
        %Ecto.Association.ManyToMany{} -> {name, key, :ids}
        inner -> {name, key, rows |> Enum.flat_map(&List.wrap(&1[name])) |> fields_in(inner.related) |> unnumbered()}
      end
    end
  end

  defp unnumbered(fields), do: List.keydelete(fields, :sequence, 1)

  # What the params of a row, or a stored one, have in `fields`: as a term that is the
  # same for the same, and the values whose type says itself what is
  defp comparable(row, fields) do
    {key, asked} = comparable(row, fields, [])
    {key, Enum.reverse(asked)}
  end

  defp comparable(value, _fields, asked) when value in [nil, "", []], do: {nil, asked}
  # A many-to-many has no order
  defp comparable(records, :ids, asked), do: {Enum.sort(for(record <- records, do: id_of(record))), asked}
  defp comparable(rows, fields, asked) when is_list(rows), do: Enum.map_reduce(rows, asked, &comparable(&1, fields, &2))

  defp comparable(%{} = row, fields, asked) do
    Enum.map_reduce(fields, asked, fn
      {name, key, inner}, asked when is_list(inner) or inner == :ids ->
        row |> value_in(name, key) |> comparable(inner, asked)

      {name, key, type}, asked ->
        value = cast_value(type, row |> value_in(name, key) |> without_addresses())
        if keyed?(type), do: {normal(value), asked}, else: {:asked, [{type, value} | asked]}
    end)
  end

  defp id_of(%{id: id}), do: id
  defp id_of(id), do: id

  defp value_in(row, _name, key) when is_struct(row), do: Map.get(row, key)
  defp value_in(row, name, _key), do: row[name]

  # Whether two values of `type` are the same when they are equal terms. A type of its own
  # says that itself (`c:Ecto.Type.equal?/2`)
  defp keyed?({kind, type}) when kind in [:array, :map], do: type != :decimal and keyed?(type)
  defp keyed?(type), do: is_atom(type) and Ecto.Type.base?(type)

  defp normal(%Decimal{} = value), do: Decimal.normalize(value)
  defp normal(value), do: value

  defp same_values?(asked, other),
    do: asked |> Enum.zip(other) |> Enum.all?(fn {{type, one}, {_type, other}} -> Ecto.Type.equal?(type, one, other) end)

  # A bundle has the text around a link to an entry written anew, with the address that
  # the entry has now
  defp without_addresses(%{} = texts) when not is_struct(texts),
    do: Map.new(texts, fn {key, text} -> {key, without_addresses(text)} end)

  defp without_addresses(text) when is_binary(text) do
    if text =~ "data-identifier-id",
      do: text |> Tree.parse_fragment() |> Tree.map(&without_address/1) |> Tree.to_html(),
      else: text
  end

  defp without_addresses(value), do: value

  defp without_address({tag, attributes, children}) do
    linked? = List.keymember?(attributes, "data-identifier-id", 0)
    {tag, if(linked?, do: List.keydelete(attributes, "href", 0), else: attributes), children}
  end

  defp without_address(node), do: node

  @doc """
  What is stored in the locked inputs of the rows that `changeset`, one of a writer past
  the form, takes out of its entry: `{{relation, number of the row, input}, value}`, without
  the number for a relation of one record. Not a value that an empty row has too, nor one
  that a new row has: a default. A picked record is `{:record, id}`, and what may not be
  shown (`Brando.Blueprint.Sensitive`) is `:secret`.
  """
  @spec lost_values(Changeset.t()) :: [{{atom(), pos_integer() | nil, atom()}, term()}]
  def lost_values(%Changeset{data: %schema{} = entry} = changeset) do
    written = Changeset.apply_changes(changeset)
    Enum.flat_map(held_subforms(schema, nil), &lost_in(&1, rows_of(entry, &1), rows_of(written, &1)))
  end

  defp rows_of(entry, %{subform: %{name: name}, related: related}),
    do: for(%{__struct__: ^related} = row <- List.wrap(Map.get(entry, name)), do: row)

  defp lost_in(%{subform: %{name: name}, kind: kind, related: related, locked: inputs}, stored, written) do
    [before, now] = for rows <- [stored, written], do: MapSet.new(rows, &row_id(&1, related))
    added = Enum.reject(written, &(row_id(&1, related) in before))

    inputs =
      for %{name: input} <- inputs, key = row_key(related, input) || input, do: {input, key, given(key, added, related)}

    for {row, number} <- Enum.with_index(stored, 1),
        row_id(row, related) not in now,
        {input, key, given} <- inputs,
        value <- [Map.get(row, key)],
        value not in given,
        do: {{name, if(kind == :many, do: number), input}, lost_value(value, input, key, related)}
  end

  defp given(key, added, related), do: MapSet.new(["", [] | Enum.map([struct(related) | added], &Map.get(&1, key))])

  defp lost_value(value, input, key, related) do
    cond do
      Sensitive.field?(related, key) -> :secret
      key != input -> {:record, value}
      true -> value
    end
  end

  @doc """
  What `entry` has in the fields that `hold/3` and `hold_rows/5` hold and that may not be
  shown (`Brando.Blueprint.Sensitive`), its rows' in their order. Not for anybody to see.
  """
  @spec secrets(struct()) :: [{term(), term()}]
  def secrets(%schema{} = entry) do
    own = for key <- held_keys(schema, nil), Sensitive.field?(schema, key), do: {key, Map.get(entry, key)}

    in_rows =
      for %{subform: %{name: name}, related: related, locked: inputs} <- held_subforms(schema, nil),
          %{name: input} <- inputs,
          key = row_key(related, input) || input,
          Sensitive.field?(related, key),
          do: {{name, key}, entry |> Map.get(name) |> List.wrap() |> Enum.map(&Map.get(&1, key))}

    Enum.sort(own ++ in_rows)
  end

  @doc "Where `written_rows/4` looks without a form: the relations and embeds of `schema` with a locked input in their rows."
  @spec held_relations(module()) :: [String.t()]
  def held_relations(schema), do: for(%{subform: %{name: name}} <- held_subforms(schema, nil), do: to_string(name))

  @doc "What the params of the inputs that `hold_rows/5` holds without a form go by, each with its relation."
  @spec held_in_rows(module()) :: [{String.t(), String.t()}]
  def held_in_rows(schema) do
    for %{subform: %{name: name}, locked: inputs, related: related} <- held_subforms(schema, nil),
        input <- inputs,
        name_of <- names(related, input.name),
        do: {to_string(name), to_string(name_of)}
  end

  @doc """
  The locked inputs of `entry`'s rows, those `hold_rows/5` holds, that `params`
  give a value of their own, as `"quotes.credit"`: one a stored row does not
  have, and that a save by anyone but a superuser would not give the row either.
  """
  @spec written_rows(map(), module(), struct() | nil, struct()) :: [String.t()]
  def written_rows(params, schema, form, entry) do
    params = string_keys(params)

    for %{subform: %{name: name}} = locked <- held_subforms(schema, form),
        rows = params[to_string(name)] |> param_rows(locked) |> Enum.map(&string_keys/1),
        stored = stored_row(locked, entry),
        locked = for_new_rows(locked, entry, Enum.any?(rows, &new_params?(&1, stored))),
        %{} = row <- rows,
        input <- written_inputs(row, stored, locked),
        uniq: true,
        do: "#{name}.#{input}"
  end

  # The rows of a list can come by their index too
  defp param_rows(%{} = rows, %{kind: :many}), do: Map.values(rows)
  defp param_rows(rows, _locked), do: List.wrap(rows)

  defp new_params?(row, stored), do: is_map(row) and stored.(row) == nil

  defp written_inputs(row, stored, %{locked: inputs, related: related} = locked) do
    stored = stored.(row)
    held = lock_param_row(row, stored, locked)

    for %{name: name} <- inputs, written?(row, row_key(related, name) || name, {stored, held}, related), do: name
  end

  defp written?(row, key, {stored, held}, related) do
    param = to_string(key)
    has = stored && Map.get(stored, key)
    same? = &same_value?(related.__schema__(:type, key), row[param], &1)

    # A relation or an embed in a row has no value to compare
    cond do
      not is_map_key(row, param) -> false
      row_key(related, key) == nil -> stored != nil or row[param] not in [nil, []]
      true -> not (same?.(has) or same?.(Map.get(held, param, has)))
    end
  end

  @doc """
  Whether `changeset`, one of a writer past `form`, has an error on what it holds
  for anyone but a superuser (`held_keys/2`, `hold_rows/5`), who can't correct it.
  """
  @spec refuses_held?(Changeset.t(), module(), struct() | nil) :: boolean()
  def refuses_held?(%Changeset{} = changeset, schema, form) do
    errors = Changeset.traverse_errors(changeset, & &1)

    Enum.any?(held_keys(schema, form), &is_map_key(errors, &1)) or
      Enum.any?(held_subforms(schema, form), fn %{subform: %{name: name}, locked: inputs, related: related} ->
        keys = Enum.flat_map(inputs, &[&1.name, row_key(related, &1.name)])

        for %{} = row <- List.wrap(errors[name]), key <- keys, is_map_key(row, key), reduce: false, do: (_ -> true)
      end)
  end

  defp same_value?(type, one, other), do: Ecto.Type.equal?(type, cast_value(type, one), cast_value(type, other))
  defp cast_value(_type, value) when value in [nil, ""], do: nil
  defp cast_value(type, value), do: with({:ok, value} <- Ecto.Type.cast(type, value), do: value)

  defp string_keys(rows) when is_list(rows), do: Enum.map(rows, &string_keys/1)
  defp string_keys(%{} = row), do: Map.new(row, fn {key, value} -> {to_string(key), value} end)
  defp string_keys(value), do: value

  # The locked inputs in rows that some form locks and none offers unlocked, and
  # those `form` locks, as `form` or else the first form to lock one gives it
  defp held_subforms(schema, form) do
    forms = forms(schema)

    offered =
      for form <- forms,
          %{name: name, sub_fields: inputs, superuser_fieldset: false} <- inputs(form),
          {_kind, related} <- [row_relation(schema, name)],
          input <- inputs,
          not locked_input?(input, false),
          offered <- names(related, input.name),
          do: {name, offered}

    own = if form, do: locked_subforms(schema, form, false), else: []

    held =
      for form <- forms,
          %{subform: %{name: name}, locked: inputs} = locked <- locked_subforms(schema, form, false),
          do: %{locked | locked: Enum.reject(inputs, &({name, &1.name} in offered))}

    Enum.reduce(own ++ held, [], fn %{subform: %{name: name}, locked: inputs} = locked, held ->
      taken = for %{subform: %{name: ^name}, locked: inputs} <- held, input <- inputs, do: input.name

      case Enum.reject(inputs, &(&1.name in taken)) do
        [] -> held
        inputs -> [locked |> Map.merge(%{locked: inputs, outside?: true}) | held]
      end
    end)
  end

  @doc """
  `params` (after `hold/3`) with a slug for each locked `:slug` input of
  `schema`'s forms that `changeset`, cast from them, leaves empty
  (`derive_slugs/5`). Cast again when it differs.
  """
  @spec derive_held_slugs(map(), Changeset.t(), module()) :: map()
  def derive_held_slugs(params, %Changeset{} = changeset, schema) do
    Enum.reduce(forms(schema), params, &derive_slugs(&2, changeset, schema, &1, false))
  end

  @doc """
  The changeset `cast` builds from `params` once `hold/3` and
  `derive_held_slugs/3` have had them: a writer past the form's cast for anyone
  but a superuser.
  """
  @spec cast_held(map(), module(), struct(), (map() -> Changeset.t())) :: Changeset.t()
  def cast_held(params, schema, entry, cast) when is_function(cast, 1) do
    params = hold(params, schema, entry)
    changeset = cast.(params)

    case derive_held_slugs(params, changeset, schema) do
      ^params -> changeset
      params -> cast.(params)
    end
  end

  @doc """
  `changeset`, the one a save writes, with the locked inputs of its
  subforms' rows as the server gives them: what the form renders locked
  (`locked_input?/2`) in a row of a `has_many` or `has_one` subform, or of an
  `embeds_many` or `embeds_one` one. A row's own changeset, or a component,
  can change them too, so the rows are locked here, on what is written, and
  not in the params alone.

  A saved row keeps its stored value, its `default:` while that is empty;
  the row is the one Ecto matched by its id, wherever it moved, and a
  `has_one` or `embeds_one` row with another id is a new one. A new row
  takes the value the subform's `default` row gives it, else its input's
  `default:`, else one its own changeset set (a uid a trait generates),
  else none. A locked `:slug` input left empty is derived from its source
  in the row, as `derive_slugs/5` derives a top-level one. A locked
  relation or embed in a row is kept from changing.

  The form's rows are cast with these values already
  (`lock_row_params/5`), so their own validations see them. A row put in
  past the cast is corrected here, and its errors on a locked field go with
  the value they were about.

  The rows of an `embeds_many` whose rows have no id are not locked: a
  removal or a reorder leaves nothing to match them by, and the form's
  compile warning and `mix brando.doctor` name them. Nor are
  rows added, removed or reordered: the lock is on the field.
  """
  @spec lock_rows(Changeset.t(), module(), struct() | nil, boolean()) :: Changeset.t()
  def lock_rows(%Changeset{} = changeset, schema, %Form{} = blueprint, superuser?) do
    case locked_subforms(schema, blueprint, superuser?) do
      [] ->
        changeset

      subforms ->
        subforms
        |> Enum.reduce(changeset, &lock_subform_rows/2)
        |> revalidate()
    end
  end

  def lock_rows(changeset, _schema, _blueprint, _superuser?), do: changeset

  @doc """
  `changeset`, cast from params that `hold_rows/5` has had without a form, with what a
  subform's `default` row gives its new rows from the entry as it is written. That is
  how the form asks, in `lock_rows/4`.
  """
  @spec lock_added_rows(Changeset.t()) :: Changeset.t()
  def lock_added_rows(%Changeset{data: %schema{}} = changeset) do
    for %{subform: %{default: default}} = locked when is_function(default, 2) <- held_subforms(schema, nil),
        reduce: changeset do
      changeset -> locked |> Map.put(:added?, true) |> lock_subform_rows(changeset) |> revalidate()
    end
  end

  @doc """
  `params`, the browser's for `entry`, with the locked inputs of its
  subforms' rows as `lock_rows/4` keeps them, so that a row's own changeset
  casts and validates the values a save writes: a required locked input
  that is empty fails on it, a derived slug passes, and a value the row's
  changeset generates (a uid) is the one stored. A saved row's locked
  params are dropped, and its `default:` put in while its value is empty.
  A new row's are replaced by the value `lock_rows/4` gives it, else
  dropped. A locked `:slug` input left empty is derived from its source in
  the row's params.
  """
  @spec lock_row_params(map() | nil, module(), struct() | nil, boolean(), struct()) :: map() | nil
  def lock_row_params(params, schema, %Form{} = blueprint, superuser?, entry) when is_map(params) do
    schema
    |> locked_subforms(blueprint, superuser?)
    |> Enum.reduce(params, &lock_subform_params(&2, &1, entry))
  end

  def lock_row_params(params, _schema, _blueprint, _superuser?, _entry), do: params

  defp lock_subform_params(params, %{subform: %{name: name}} = locked, entry) do
    case Map.fetch(params, to_string(name)) do
      {:ok, rows} -> Map.put(params, to_string(name), lock_params(rows, locked, entry))
      :error -> params
    end
  end

  defp lock_params(rows, locked, entry, opts \\ [])

  defp lock_params(rows, locked, entry, opts) when is_map(rows) or is_list(rows) do
    stored = stored_row(locked, entry)
    locked = for_new_rows(locked, entry, rows |> param_rows(locked) |> Enum.any?(&new_params?(&1, stored)))

    lock = fn row ->
      is = if is_map(row), do: stored.(row)
      if is_map(row) and not (is != nil and opts[:added] == true), do: lock_param_row(row, is, locked), else: row
    end

    cond do
      locked.kind == :one -> lock.(rows)
      is_list(rows) -> Enum.map(rows, lock)
      true -> Map.new(rows, fn {index, row} -> {index, lock.(row)} end)
    end
  end

  defp lock_params(rows, _locked, _entry, _opts), do: rows

  # Finds the row of `entry` the cast will update from a row's params, as
  # `lock_subform/3` reads it
  defp stored_row(%{kind: :one, related: related} = locked, entry) do
    stored = Map.get(entry, locked.subform.name)

    fn row ->
      if is_struct(stored, related) and
           (locked.on_replace == :update or related.__schema__(:primary_key) == [] or
              Enum.map(row_id(stored, related), &to_param/1) == param_id(row, related)),
         do: stored
    end
  end

  defp stored_row(%{kind: :many, related: related} = locked, entry) do
    stored = for {id, {:saved, row}} <- stored_rows(entry, locked), into: %{}, do: {Enum.map(id, &to_param/1), row}
    &Map.get(stored, param_id(&1, related))
  end

  defp param_id(row, related),
    do: Enum.map(related.__schema__(:primary_key), &(row |> Map.get(to_string(&1)) |> to_param()))

  defp to_param(value) when value in [nil, ""], do: nil
  defp to_param(value), do: to_string(value)

  defp lock_param_row(row, stored, %{locked: inputs, related: related} = locked) do
    data = stored || struct(related)
    server_row = if stored == nil, do: locked.new_row.()

    inputs
    |> Enum.reduce(row, fn input, row ->
      key = row_key(related, input.name)
      row = Map.drop(row, Enum.map(names(related, input.name), &to_string/1))

      case key && param_value(input, key, stored, server_row, related) do
        nil -> row
        value -> Map.put(row, to_string(key), value)
      end
    end)
    |> derive_param_slugs(data, locked)
  end

  # What `lock_row/3` keeps: a saved row's own value, put in only while it is
  # empty; a new row's server value
  defp param_value(input, key, nil, server_row, related),
    do: with(nil <- server_row_value(server_row, key), do: input_default(input, related, key))

  defp param_value(input, key, stored, _server_row, related),
    do: if(Map.get(stored, key) == nil, do: input_default(input, related, key))

  defp derive_param_slugs(row, data, %{locked: inputs, related: related}) do
    for %{type: :slug, name: name, opts: opts} <- inputs,
        is_list(opts) and opts[:source] != nil,
        blank?(Map.get(row, to_string(name), Map.get(data, name))),
        sources = opts[:source] |> List.wrap() |> Enum.filter(&(&1 in related.__schema__(:fields))),
        slug = data |> Changeset.cast(row, sources) |> generate_slug(opts),
        slug != "",
        reduce: row,
        do: (row -> Map.put(row, to_string(name), slug))
  end

  defp locked_subforms(schema, blueprint, superuser?) do
    for %Subform{name: name, sub_fields: sub_fields} = subform <- inputs(blueprint),
        {kind, related} <- [row_relation(schema, name)],
        locked = Enum.filter(sub_fields, &locked_input?(&1, superuser?)),
        locked != [],
        do: %{subform: subform, kind: kind, related: related, locked: locked, on_replace: on_replace(schema, name)}
  end

  defp on_replace(schema, name),
    do: Map.get(schema.__schema__(:association, name) || schema.__schema__(:embed, name), :on_replace)

  defp row_relation(schema, name) do
    case schema.__schema__(:association, name) do
      %Ecto.Association.Has{cardinality: cardinality, related: related} -> {cardinality, related}
      nil -> embed_relation(schema.__schema__(:embed, name))
      _other -> :none
    end
  end

  defp embed_relation(%{cardinality: :one, related: related}), do: {:one, related}

  defp embed_relation(%{cardinality: :many, related: related}),
    do: if(related.__schema__(:primary_key) == [], do: :unmatched, else: {:many, related})

  defp embed_relation(nil), do: :none

  defp lock_subform_rows(%{subform: %{name: name}} = locked, changeset) do
    case Map.fetch(changeset.changes, name) do
      {:ok, rows} -> %{changeset | changes: Map.put(changeset.changes, name, lock_subform(rows, locked, changeset))}
      :error -> changeset
    end
  end

  # A `:one` relation's row is the stored one when the cast updated it; an
  # insert replaced it, unless the rows have no id to tell them apart
  defp lock_subform(%Changeset{} = row, %{kind: :one, related: related} = locked, changeset) do
    stored = Map.get(changeset.data, locked.subform.name)

    saved? =
      is_struct(stored, related) and
        (row.action == :update or (row.action == :insert and related.__schema__(:primary_key) == []))

    new? = row.action == :insert and not saved?
    lock_row(row, if(saved?, do: {:saved, stored}), for_new_rows(locked, changeset, new?))
  end

  defp lock_subform(rows, %{kind: :many} = locked, changeset) when is_list(rows) do
    stored = stored_rows(changeset.data, locked)
    rows = for row <- rows, do: {row, Map.get(stored, row_id(row, locked.related))}
    locked = for_new_rows(locked, changeset, Enum.any?(rows, &match?({%{action: :insert}, nil}, &1)))
    for {row, stored} <- rows, do: lock_row(row, stored, locked)
  end

  defp lock_subform(rows, _locked, _changeset), do: rows

  defp stored_rows(data, %{subform: %{name: name}, related: related}) do
    case Map.get(data, name) do
      rows when is_list(rows) -> Map.new(rows, &{row_id(&1, related), {:saved, &1}})
      _ -> %{}
    end
  end

  defp row_id(%Changeset{data: data}, related), do: row_id(data, related)
  defp row_id(row, related), do: Enum.map(related.__schema__(:primary_key), &Map.get(row, &1))

  defp lock_row(row, {:saved, _stored}, %{added?: true}), do: row

  defp lock_row(%Changeset{action: action} = row, {:saved, stored}, locked)
       when action in [:insert, :update] do
    lock_inputs(row, locked, fn input, key ->
      with nil <- Map.get(stored, key), do: input_default(input, locked.related, key)
    end)
  end

  defp lock_row(%Changeset{action: :insert} = row, nil, locked) do
    server_row = locked.new_row.()

    lock_inputs(row, locked, fn input, key ->
      with nil <- server_row_value(server_row, key), do: input_default(input, locked.related, key)
    end)
  end

  defp lock_row(row, _stored, _locked), do: row

  defp lock_inputs(row, %{locked: inputs, related: related}, server_value) do
    inputs
    |> Enum.reduce(row, &keep_server(&2, &1, related, server_value))
    |> revalidate()
  end

  # The server's value in place of the browser's. A value the row's
  # changeset set itself, for a field the browser did not send (a uid a
  # trait generates), is the server's too, as a top-level field's is once
  # `lock/6` has dropped the param. A row the browser sent already holds
  # the server's values (`lock_row_params/5`) and is left as its changeset
  # validated it; rows put in without params have only the server's values,
  # and a locked field's errors go with the value they were about. A locked relation or embed in a row is only kept from
  # changing.
  defp keep_server(row, input, related, server_value) do
    key = row_key(related, input.name)

    cond do
      key == nil -> if posted?(row, [input.name]), do: drop_row_change(row, input.name), else: row
      not posted?(row, [input.name, key]) and Map.has_key?(row.changes, key) -> row
      key == input.name -> keep_value(row, input, key, server_value.(input, key))
      true -> keep_value(drop_row_change(row, input.name), input, key, server_value.(input, key))
    end
  end

  # A locked `:slug` input left empty is derived from its source in the row,
  # as `derive_slugs/5` derives a top-level one
  defp keep_value(row, %{type: :slug, opts: opts}, key, value) when is_list(opts) do
    slug = if blank?(value) and opts[:source] != nil, do: generate_slug(row, opts), else: ""
    put_kept(row, key, if(slug == "", do: value, else: slug))
  end

  defp keep_value(row, _input, key, value), do: put_kept(row, key, value)

  # No value of the server's: the row's own
  defp put_kept(row, key, nil), do: if(Map.has_key?(row.changes, key), do: drop_row_change(row, key), else: row)

  defp put_kept(row, key, value),
    do: if(Changeset.get_field(row, key) == value, do: row, else: put_row_value(row, key, value))

  defp posted?(%Changeset{params: nil}, _names), do: true

  defp posted?(%Changeset{params: params}, names),
    do: Enum.any?(names, &(&1 != nil and Map.has_key?(params, to_string(&1))))

  # The field a row's input writes: a media input's foreign key. A relation
  # or an embed in a row has no value to put back; its change is dropped.
  defp row_key(related, name) do
    case related.__schema__(:association, name) do
      %Ecto.Association.BelongsTo{owner_key: key} -> key
      nil -> if name in related.__schema__(:fields) and related.__schema__(:embed, name) == nil, do: name
      _many -> nil
    end
  end

  defp drop_row_change(row, field),
    do: %{row | changes: Map.delete(row.changes, field), errors: Keyword.delete(row.errors, field)}

  defp put_row_value(row, key, value) do
    row = drop_row_change(row, key)
    if Map.get(row.data, key) == value, do: row, else: %{row | changes: Map.put(row.changes, key, value)}
  end

  # Cast as a top-level default is, in the params
  defp input_default(%{opts: opts}, related, key) when is_list(opts) do
    default = opts |> Keyword.get(:default) |> resolve()

    case Ecto.Type.cast(related.__schema__(:type, key), default) do
      {:ok, value} -> value
      _ -> default
    end
  end

  defp input_default(_input, _related, _key), do: nil

  # `locked` with what makes the row that the subform's **Add entry** makes, as `Subform`
  # makes it: of `entry`, or of the one that a changeset writes, put together once, and not
  # when no row is new
  defp for_new_rows(%{subform: %{default: default}} = locked, entry, true) when is_function(default, 2) do
    entry = with %Changeset{} <- entry, do: Changeset.apply_changes(entry)
    readable? = not is_map_key(locked, :outside?) or readable?(default, entry)
    Map.put(locked, :new_row, fn -> if readable?, do: default.(entry, nil) end)
  end

  defp for_new_rows(%{subform: %{default: default}} = locked, _entry, _new?),
    do: Map.put(locked, :new_row, fn -> default end)

  # Outside the form an entry has only what was read for the write. When a subform's
  # `default` needs more, its new rows have the inputs' own
  defp readable?(default, entry) do
    default.(entry, nil)
    true
  rescue
    # The site's function, and the write goes on without what it gives
    # credo:disable-for-next-line ExSlop.Check.Warning.RescueWithoutReraise
    error ->
      Logger.warning("A subform's default row can't be made outside its form: #{inspect(error.__struct__)}")
      false
  end

  defp server_row_value(%Changeset{} = row, key), do: Changeset.get_field(row, key)
  defp server_row_value(%{} = row, key), do: Map.get(row, key)
  defp server_row_value(_row, _key), do: nil

  # Valid as Ecto makes it: no errors of its own and none in its changes.
  # Only the locked rows are asked again: their errors on locked fields
  # went with their values.
  defp revalidate(%Changeset{} = changeset),
    do: %{changeset | valid?: changeset.errors == [] and Enum.all?(Map.values(changeset.changes), &valid_change?/1)}

  defp valid_change?(%Changeset{valid?: valid?}), do: valid?
  defp valid_change?(rows) when is_list(rows), do: Enum.all?(rows, &valid_change?/1)
  defp valid_change?(_value), do: true

  defp forms(schema) do
    if Code.ensure_loaded?(schema) and function_exported?(schema, :__forms__, 0), do: schema.__forms__(), else: []
  end

  @doc "`params` without the fields a user may not change in `schema`'s `blueprint` form."
  @spec drop(map() | nil, module(), struct() | nil, boolean()) :: map() | nil
  def drop(params, schema, %Form{} = blueprint, superuser?) when is_map(params),
    do: Map.drop(params, schema |> keys(blueprint, superuser?) |> Enum.map(&to_string/1))

  def drop(params, _schema, _blueprint, _superuser?), do: params

  @doc "The field names `drop/4` takes out."
  @spec fields(module(), struct(), boolean()) :: [atom()]
  def fields(schema, %Form{} = blueprint, superuser?) do
    inputs = for %{name: name} <- inputs(blueprint), do: name
    derived = Creator.derived(schema) -- inputs
    Enum.uniq(derived ++ Enum.map(locked_inputs(blueprint, superuser?), & &1.name))
  end

  # The top-level inputs and subforms of every fieldset, with the fieldset's
  # `superuser` flag
  defp inputs(%Form{tabs: tabs}) do
    for %{fields: fieldsets} <- tabs, %{fields: fields} = fieldset <- fieldsets, field <- fields do
      Map.put(field, :superuser_fieldset, Map.get(fieldset, :superuser, false))
    end
  end

  defp locked_inputs(blueprint, superuser?) do
    for input <- inputs(blueprint),
        (input.superuser_fieldset and not superuser?) or locked_input?(input, superuser?),
        do: input
  end

  @doc """
  Whether a user may not change top-level `input` by its own `readonly:` and
  `disabled:` options: what the form renders locked. A superuser fieldset
  is not rendered for anyone else, so it is not asked here.
  """
  @spec locked_input?(map(), boolean()) :: boolean()
  def locked_input?(input, superuser?), do: locked?(Map.get(input, :opts), superuser?)

  defp locked?(opts, superuser?) when is_list(opts) do
    Enum.any?([:readonly, :disabled], fn key ->
      case Keyword.get(opts, key) do
        true -> true
        :unless_superuser -> not superuser?
        _ -> false
      end
    end)
  end

  defp locked?(_opts, _superuser?), do: false

  # The server's value for a locked input, cast again, when the entry's
  # differs; its default while the entry's is empty. A relation or an embed
  # is only dropped: its value is not one to cast. A media input keeps its
  # foreign key.
  defp keep(params, schema, %{name: name}, {values, defaults}, entry) do
    with key when key != nil <- key(schema, name),
         {:ok, value} <- server_value(key, values, defaults, entry) do
      Map.put(params, to_string(key), value)
    else
      _ -> params
    end
  end

  defp server_value(key, values, defaults, entry) do
    saved = Map.get(entry, key)

    case Map.fetch(values, key) do
      {:ok, value} when value != saved -> {:ok, value}
      _ when is_nil(saved) -> Map.fetch(defaults, key)
      _ -> :error
    end
  end

  defp key(schema, name) do
    case schema.__schema__(:association, name) do
      %Ecto.Association.BelongsTo{owner_key: key} -> key
      nil -> if name in schema.__schema__(:embeds), do: nil, else: name
      _many -> nil
    end
  end

  # The params of inputs for `fields`. A media input (`input :cover, :image`) sends its
  # foreign key, `cover_id`.
  defp params_for(schema, fields), do: Enum.flat_map(fields, &names(schema, &1))

  # What the params of an input can go by: a relation and its key are one
  defp names(schema, input) do
    relations =
      for name <- schema.__schema__(:associations),
          %Ecto.Association.BelongsTo{owner_key: key} <- [schema.__schema__(:association, name)],
          input in [name, key],
          relation <- [name, key],
          do: relation

    Enum.uniq([input | relations])
  end
end
