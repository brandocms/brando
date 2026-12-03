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
  fields for anyone but a superuser (`held_keys/2`, `hold/3`).

  A locked `:slug` input whose value is empty is filled in from its source
  on the server (`derive_slugs/5`), as the browser's Slug hook fills in an
  unlocked one, so a new entry still gets its slug.
  """

  alias Brando.Blueprint.Forms.Form
  alias Brando.Trait.Creator
  alias BrandoAdmin.Components.Form.SlugHook
  alias Ecto.Changeset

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
          do: name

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

  # A media input (`input :cover, :image`) sends its foreign key, `cover_id`
  defp params_for(schema, fields) do
    Enum.flat_map(fields, fn field ->
      case schema.__schema__(:association, field) do
        %Ecto.Association.BelongsTo{owner_key: key} -> [field, key]
        _ -> [field]
      end
    end)
  end
end
