defmodule Brando.Content.VarGuard do
  @moduledoc """
  What a save may change in a var beyond its value. A var's type decides how
  its value is protected when it prints, so it comes from the definition,
  never from the request.

  On a block's vars and table rows (`Brando.Content.Block.block_changeset/3`
  and `recursive_block_changeset/4`), so every write that casts blocks gets it:

    * a saved var keeps its stored type, key and options. One that is reset in the
      block editor asks for others, and gets those of its definition.
    * a new var takes its type and options from the definition of its key: the
      block's module for a block var, the module's table template for a row
      var. A new var whose key has no definition is left out.
    * a value is checked against the type and options that result (`Brando.Color`,
      `Brando.Content.Var.ValidateValue`).

  These are put back rather than refused, as `Brando.Content.RefGuard` does for
  refs, since only a crafted request or a stale view sends them. An invalid
  value is refused, except in a copy, which leaves it empty.

  Of two vars with one key only the last prints, and nothing that goes by the key can tell
  them apart. So each is stored under a key of its own, whoever writes it (`name_vars/1`), and
  the editor gives one that is stored past that its key as it reads it (`name_stored/1`).

  Restoring a revision is the one write that keeps a var without a definition
  (`hold/3`). A module save (`Brando.Content.Blocks.sync_module/2`) and resolving a stale
  block (`Brando.Content.StaleBlocks`) retype vars on the server, without
  casting. So does a superuser moving a saved block to another module
  (`follow_module/1`).

  On the Globals screen, `global_values/2` lets through values only.
  """
  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Block
  alias Brando.Content.Proposals
  alias Brando.Content.TableRow
  alias Brando.Content.Var
  alias Brando.Content.Var.ValidateValue
  alias Brando.Repo
  alias Ecto.Changeset

  # What the Globals screen fills in. The rest of a global is its definition,
  # such as the palette a colour global offers (`palette_id`).
  @value_params ~w(id value value_boolean image_id file_id video_id gallery_id form_id identifier_id
                   link_text link_type link_target_blank)

  @doc """
  The definitions new vars of the block changeset `changeset` are held to, by
  key: `vars` for the block's, `rows` for its table rows'. Read only when the
  params hold a new var.
  """
  @spec definitions(Changeset.t(), keyword()) :: %{vars: map(), rows: map()}
  def definitions(%Changeset{params: params, data: block} = changeset, opts \\ []) do
    restore? = Keyword.get(opts, :restore, false)
    copy? = Keyword.get(opts, :copy, false)
    saved = loaded(block, :vars)
    new_vars? = new_var?(params["vars"], saved, restore?)
    saved_cells = block |> loaded(:table_rows) |> Enum.flat_map(&loaded(&1, :vars))
    new_cells? = params["table_rows"] |> rows() |> Enum.any?(&new_var?(param(&1, "vars"), saved_cells, restore?))
    module = if new_vars? or new_cells?, do: module(changeset)

    %{
      vars: %{by_key: by_key((new_vars? && module && module.vars) || []), restore?: restore?, copy?: copy?},
      rows: %{
        by_key: by_key((new_cells? && module && Proposals.table_vars(module)) || []),
        restore?: restore?,
        copy?: copy?
      }
    }
  end

  @doc """
  `vars` and the vars of `table_rows` of `block` with the type and options of
  their definitions, which a copy of them gets when saved: its value is judged
  by those. A block whose last module save did not reach it can hold others.
  Each has a key of its own in the copy (`own_keys/3`).
  """
  @spec with_definition_types(map(), list(), list()) :: {list(), list()}
  def with_definition_types(%{module_id: nil}, vars, table_rows), do: {vars, table_rows}

  def with_definition_types(%{module_id: id} = block, vars, table_rows) do
    case Brando.Content.fetch_module(id, Map.get(block, :module_origin) || :local) do
      %{vars: module_vars} = module ->
        cells = if table_rows == [], do: %{}, else: by_key(Proposals.table_vars(module))
        rows = Enum.map(table_rows, &%{&1 | vars: definition_types(loaded(&1, :vars), cells)})
        {definition_types(vars, by_key(module_vars)), rows}

      _ ->
        {vars, table_rows}
    end
  end

  defp definition_types(vars, definitions) do
    Enum.map(own_keys(vars), fn var ->
      case Map.get(definitions, var.key) do
        %{type: type, options: options} -> %{var | type: type, options: options || []}
        nil -> var
      end
    end)
  end

  @doc "What a table row is held to when no block gave it definitions: no new var is taken."
  def no_definitions, do: %{by_key: %{}, sent: [], restore?: false, copy?: false}

  @doc "`definitions` for the vars in `params`, of one block or table row, with the keys they have there."
  @spec among(map(), term()) :: map()
  def among(definitions, params), do: Map.put(definitions, :sent, params |> rows() |> Enum.map(&param(&1, "key")))

  @doc """
  `var` as it may be cast from `attrs`, and the fields to leave out of the cast.

  A saved var keeps its type, key and options. One that is reset (`"reset"` in `attrs`,
  which no form sends) takes the ones of its definition, and its default when the value
  it has or gets doesn't fit them. A new var starts from the definition of its key in
  `definitions` (type, options and default value, so a default is not taken for a value
  an editor sent), or is `:refused` without one. Restoring a revision (`restore?`) brings a var the module no longer
  defines back as it was: History is how a leftover dropped by
  `Brando.Content.StaleBlocks` returns, it renders nowhere, and revisions only
  hold what a guarded save or the server wrote. A saved var that has another key by now
  (`StaleBlocks`, a rename in the module) keeps it, or its value would print no more. Only where
  the revision has another var under that one (`among/2`) does it go back to its own. With `definitions` `nil`, for a
  caller that has none to give, a new var is cast as it comes.
  """
  @spec hold(term(), map(), map() | nil) :: {term(), [atom()]} | :refused
  def hold(var, attrs, definitions) do
    cond do
      saved?(var) ->
        hold_saved(var, attrs, definitions)

      is_nil(definitions) ->
        {var, []}

      definition = Map.get(definitions.by_key, to_string_or_nil(param(attrs, "key"))) ->
        {seed(var, definition), [:type, :options]}

      definitions.restore? ->
        {var, []}

      true ->
        :refused
    end
  end

  @held [:type, :key, :options]

  defp hold_saved(var, attrs, definitions) do
    %{by_key: by_key, sent: sent, restore?: restore?} = definitions || no_definitions()
    var = Changeset.change(var)
    key = param(attrs, "key")

    cond do
      restore? and key not in [nil, var.data.key] and var.data.key in sent -> rename(var, by_key[key])
      definition = reset?(attrs) && by_key[var.data.key] -> reset(var, attrs, definition)
      true -> {var, @held}
    end
  end

  defp rename(var, nil), do: {var, []}
  defp rename(var, definition), do: {define(var, definition), [:type, :options]}

  defp reset(var, attrs, definition) do
    values = [Map.get(attrs, "value", var.data.value), definition.value]
    fits? = &fits?(%{type: definition.type, options: definition.options || [], value: &1})
    {var |> define(definition) |> Changeset.put_change(:value, Enum.find(values, fits?)), [:value | @held]}
  end

  defp define(var, definition),
    do: var |> Changeset.put_change(:type, definition.type) |> put_options(definition.options || [])

  defp reset?(attrs), do: match?(%{"reset" => true}, attrs)

  @doc """
  Whether `params`, what the edit session has of the saved var `var`, are of one that was
  reset: it has the type and options of its definition then. Nothing else changes those.
  """
  @spec redefined?(map(), struct()) :: boolean()
  def redefined?(params, var) do
    to_string(params["type"] || var.type) != to_string(var.type) or
      (is_list(params["options"]) and Enum.map(params["options"], &option/1) != Enum.map(var.options || [], &option/1))
  end

  defp option(option), do: {param(option, "value"), with(%{} = label <- param(option, "label"), do: stringed(label))}
  defp stringed(label), do: Map.new(label, fn {language, text} -> {to_string(language), text} end)

  defp seed(%Changeset{} = changeset, definition), do: %{changeset | data: seed(changeset.data, definition)}

  defp seed(%{} = var, definition),
    do: %{var | type: definition.type, options: definition.options || [], value: definition.value}

  @doc """
  A new var of a copy (`copy: true`: a child moved to another parent, a content
  transfer) with a value it cannot carry left empty: the value is checked for
  the options it takes here, and nobody changed it, so it does not refuse the
  copy.
  """
  @spec clear_copied_value(Changeset.t(), map() | nil) :: Changeset.t()
  def clear_copied_value(%Changeset{data: %{id: nil}} = var, %{copy?: true}) do
    if value_fits?(var), do: var, else: Changeset.force_change(var, :value, nil)
  end

  def clear_copied_value(var, _definitions), do: var

  defp value_fits?(%Changeset{} = var) do
    fits?(%{
      type: Changeset.get_field(var, :type),
      value: Changeset.get_field(var, :value),
      options: Changeset.get_embed(var, :options, :struct)
    })
  end

  defp fits?(var), do: var |> Brando.Color.clear_invalid_var() |> ValidateValue.clear_invalid() == var

  @doc """
  `changeset` without the params of its `held` fields: a form reads a field's
  params when it has no change, and would show what was sent, not what is held.
  """
  @spec forget_params(Changeset.t(), [atom()]) :: Changeset.t()
  def forget_params(%Changeset{params: params} = changeset, held) when is_map(params),
    do: %{changeset | params: Map.drop(params, Enum.map(held, &Atom.to_string/1))}

  def forget_params(changeset, _held), do: changeset

  @doc "Takes the vars `hold/3` refused out of `changeset`'s `relation`."
  @spec drop_refused(Changeset.t(), atom()) :: Changeset.t()
  def drop_refused(%Changeset{changes: changes} = changeset, relation) do
    case changes do
      %{^relation => vars} when is_list(vars) ->
        %{changeset | changes: Map.put(changes, relation, Enum.reject(vars, &(&1.action == :ignore)))}

      _ ->
        changeset
    end
  end

  @doc """
  `vars` with a key of its own for each. Of those with one key the last keeps it, as it is the
  one that prints. The others get `key__2`, `key__3` and on, or the next number nothing in
  `vars` has: the keys the upgrade (`brando_262`) has given those stored before it. `read`
  gives the key of one, and `write` gives it another.
  """
  @spec own_keys([var], (var -> String.t() | nil), (var, String.t() -> var)) :: [var] when var: term()
  def own_keys(vars, read \\ & &1.key, write \\ &%{&1 | key: &2}) do
    {vars, _seen, _taken} =
      vars
      |> Enum.reverse()
      |> Enum.reduce({[], [], Enum.map(vars, read)}, fn var, {vars, seen, taken} ->
        key = read.(var)

        if key && key in seen do
          free = hd(Enum.map(2..(length(taken) + 2), &"#{key}__#{&1}") -- taken)
          {[write.(var, free) | vars], seen, [free | taken]}
        else
          {[var | vars], [key | seen], taken}
        end
      end)

    vars
  end

  @doc """
  `own_keys/3` for the var params `vars` of a copy made before the upgrade, whose module has
  `definitions` for vars now. One the module has nothing for keeps its key until the write.
  """
  @spec defined_keys([map()], [map()]) :: [map()]
  def defined_keys(vars, definitions) do
    defined = Enum.map(definitions, & &1.key)
    own_keys(vars, & &1["key"], &if(&2 in defined, do: %{&1 | "key" => &2}, else: &1))
  end

  @doc """
  The block changeset `block` with `own_keys/3` for its vars and for those of each table row,
  in the order they are read in. The cast leaves it to the write
  (`Ecto.Changeset.prepare_changes/2`), so a form and the edit session have the keys that were
  sent. What was stored past it (by a raw write) gets its keys by the next save of its block,
  or as the editor reads it (`name_stored/1`).
  """
  @spec name_vars(Changeset.t()) :: Changeset.t()
  def name_vars(%Changeset{} = block) do
    block
    |> put_named(:table_rows, fn rows -> Enum.map(rows, &name_vars/1) end)
    |> put_named(:vars, fn vars ->
      own_keys(vars, &Changeset.get_field(&1, :key), &Changeset.force_change(&1, :key, &2))
    end)
  end

  defp put_named(%Changeset{changes: changes, data: data} = owner, relation, name) do
    saved = fn -> for row <- loaded(data, relation), do: %{Changeset.change(row) | action: :update} end
    {gone, rows} = changes |> Map.get_lazy(relation, saved) |> Enum.split_with(&(&1.action in [:replace, :delete]))
    rows = Enum.sort_by(rows, &{Changeset.get_field(&1, :sequence), Changeset.get_field(&1, :id)})

    case name.(rows) do
      ^rows -> owner
      named -> %{owner | changes: Map.put(changes, relation, gone ++ named)}
    end
  end

  @doc """
  The saved entry blocks `rows` with `own_keys/3` for the vars of each block and table row in
  them. A new key is written there and then, so that whoever reads the var next has the same one.
  """
  @spec name_stored(rows) :: rows when rows: term()
  def name_stored([_ | _] = rows), do: Enum.map(rows, &name_stored/1)
  def name_stored(%{block: %Block{} = block} = entry_block), do: %{entry_block | block: name_stored(block)}
  def name_stored(%TableRow{} = row), do: store_keys(row)

  def name_stored(%Block{} = block),
    do: store_keys(%{block | table_rows: name_stored(block.table_rows), children: name_stored(block.children)})

  def name_stored(none_or_not_loaded), do: none_or_not_loaded

  defp store_keys(%{vars: [_, _ | _] = vars} = owner) do
    vars =
      own_keys(vars, & &1.key, fn %{id: id} = var, key ->
        Repo.update_all(from(v in Var, where: v.id == ^id), set: [key: key])
        %{var | key: key}
      end)

    %{owner | vars: vars}
  end

  defp store_keys(owner), do: owner

  @doc """
  The block changeset `changeset` with its saved vars following a module change
  (`Brando.Content.RefGuard.module_changed?/1`), the block's and its table
  rows', mentioned in the params or not: a var the new module or its table
  template defines takes that type and those options. Its value starts empty
  when the type changed, since it was not checked for that type, or when it is
  not valid for them. A var it does not define stays dormant.
  """
  @spec follow_module(Changeset.t()) :: Changeset.t()
  def follow_module(%Changeset{} = changeset) do
    if Brando.Content.RefGuard.module_changed?(changeset), do: follow_saved_vars(changeset), else: changeset
  end

  defp follow_saved_vars(%Changeset{data: block} = changeset) do
    %{vars: vars, table_rows: rows} = Repo.preload(block, [:vars, table_rows: :vars])
    module = module(changeset)
    definitions = by_key((module || %{vars: []}).vars)
    cell_definitions = by_key((module && Proposals.table_vars(module)) || [])
    cells = Map.new(rows, &{&1.id, &1.vars})

    changeset
    |> put_followed(:vars, vars, &retype(&1, definitions))
    |> put_followed(:table_rows, rows, &follow_row(&1, cell_definitions, cells))
    |> Brando.Content.RefGuard.revalidate()
  end

  defp follow_row(%Changeset{action: action} = row, _definitions, _cells) when action in [:replace, :delete], do: row

  defp follow_row(%Changeset{} = row, definitions, cells) do
    if saved?(row),
      do:
        row
        |> put_followed(:vars, Map.get(cells, row.data.id, []), &retype(&1, definitions))
        |> Brando.Content.RefGuard.revalidate(),
      else: row
  end

  # The cast rows and every saved row the cast leaves out: a row missing from
  # `changes` is one the save does not have.
  defp put_followed(%Changeset{changes: changes} = changeset, relation, saved, follow) do
    cast = Map.get(changes, relation, [])
    cast_ids = MapSet.new(cast, & &1.data.id)

    unmentioned =
      saved
      |> Enum.filter(&saved?/1)
      |> Enum.reject(&MapSet.member?(cast_ids, &1.id))
      |> Enum.map(&%{Changeset.change(&1) | action: :update})

    case cast ++ unmentioned do
      [] -> changeset
      rows -> %{changeset | changes: Map.put(changes, relation, Enum.map(rows, follow))}
    end
  end

  defp retype(%Changeset{action: action} = var, _definitions) when action in [:replace, :delete], do: var

  defp retype(%Changeset{} = var, definitions) do
    definition = Map.get(definitions, Changeset.get_field(var, :key))
    if saved?(var) and definition, do: hold_to(var, definition), else: var
  end

  # An error on the value is the old definition's when it comes from the check:
  # the value is judged anew here. One from what it holds (rich text) stands,
  # unless the value goes.
  defp hold_to(var, definition) do
    retyped? = definition.type != Changeset.get_field(var, :type)
    var = define(var, definition)

    var =
      if not retyped? and value_fits?(var) do
        ValidateValue.forget_error(var)
      else
        var |> Changeset.force_change(:value, nil) |> Map.update!(:errors, &Keyword.delete(&1, :value))
      end

    Brando.Content.RefGuard.revalidate(var)
  end

  defp put_options(var, options) do
    if option_values(Changeset.get_embed(var, :options, :struct)) == option_values(options),
      do: var,
      else: Changeset.put_embed(var, :options, options)
  end

  defp option_values(options), do: Enum.map(options, &{&1.label, &1.value})

  @doc """
  The params of a save on the Globals screen, which fills in values: the set
  `global_set` as it is, its vars with their values from `params`. A var the
  params leave out stays, and one the set does not have is left out.
  """
  @spec global_values(map(), map()) :: map()
  def global_values(%{vars: vars} = global_set, params) do
    rows = params["vars"] |> rows() |> Map.new(&{to_string(param(&1, "id")), &1})

    values =
      vars
      |> Enum.with_index()
      |> Map.new(fn {var, index} ->
        row = rows |> Map.get(to_string(var.id), %{}) |> Map.take(@value_params) |> Map.put("id", var.id)
        {to_string(index), row}
      end)

    base = %{"id" => global_set.id}
    if Map.has_key?(params, "vars"), do: Map.put(base, "vars", values), else: base
  end

  # Who changed a set or a var and when (the Creator trait) come with a value.
  @stamps [:edited_at, :updated_by_id, :content_modified_at]

  @doc """
  Whether the global set changeset `changeset` changes values only, as a save
  of `global_values/2` does: no var added, removed or redefined, and nothing
  of the set's own but who changed it and when. A set or var stored with no
  creator (one a seed or an import wrote as `:system`) takes the saving user
  as its creator (`Brando.Trait.Creator`); one with a creator keeps it.
  """
  @spec values_only?(Changeset.t()) :: boolean()
  def values_only?(%Changeset{changes: changes} = changeset) do
    Enum.all?(changes, fn
      {:vars, vars} -> Enum.all?(vars, &value_change?/1)
      {field, _} -> stamp?(changeset, field)
    end)
  end

  defp value_change?(%Changeset{action: :update, data: %{id: id}, changes: changes} = var) when not is_nil(id),
    do: changes |> Map.keys() |> Enum.all?(&(stamp?(var, &1) or Atom.to_string(&1) in @value_params))

  defp value_change?(_var), do: false

  defp stamp?(%Changeset{data: data}, :creator_id), do: is_nil(Map.get(data, :creator_id))
  defp stamp?(_changeset, field), do: field in @stamps

  defp module(changeset) do
    case Changeset.get_field(changeset, :module_id) do
      nil -> nil
      id -> Brando.Content.fetch_module(id, Changeset.get_field(changeset, :module_origin) || :local)
    end
  end

  # Two with one key that a module has all the same are known by the names its blocks give them
  defp by_key(vars), do: vars |> own_keys() |> Map.new(&{&1.key, &1})

  defp to_string_or_nil(nil), do: nil
  defp to_string_or_nil(value), do: to_string(value)

  defp saved?(%Changeset{data: data}), do: saved?(data)
  defp saved?(%{id: id}), do: not is_nil(id)
  defp saved?(_var), do: false

  # An id the owner does not have (a restored revision's row, since deleted)
  # is a new row as well. An unsaved var the owner already holds (a child block
  # casts over its applied state) has no id to compare with. One that is reset is as new,
  # and so can one be that a revision has under another key.
  defp new_var?(vars, saved, restore?) do
    saved = for %{id: id} = var when not is_nil(id) <- saved, into: MapSet.new(), do: {to_string(id), restore? && var.key}
    vars |> rows() |> Enum.any?(&(reset?(&1) or {to_string(param(&1, "id")), restore? && param(&1, "key")} not in saved))
  end

  defp loaded(owner, relation) do
    case Map.get(owner, relation) do
      rows when is_list(rows) -> rows
      _ -> []
    end
  end

  defp rows(%{} = rows) when not is_struct(rows), do: Map.values(rows)
  defp rows(rows) when is_list(rows), do: rows
  defp rows(_rows), do: []

  defp param(%{} = row, key), do: Map.get(row, key, Map.get(row, String.to_existing_atom(key)))
  defp param(_row, _key), do: nil
end
