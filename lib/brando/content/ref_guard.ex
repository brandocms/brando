defmodule Brando.Content.RefGuard do
  @moduledoc """
  What a block save may change in the block's refs, applied to the cast
  refs of a block changeset (`Brando.Content.Block.block_changeset/3` and
  `recursive_block_changeset/4`), so every write that casts blocks gets it:
  the block editor, recovery, drafts, content transfer and revisions.

  For everyone, a ref keeps the type its module gives it:

    * a saved ref's type only changes to one its module's definition of the
      ref allows: the same type, or, for a media slot, a type in its
      `available_blocks` (or back to `media`). Otherwise the saved data stays.
    * a new ref takes the module definition's data when its type is not one
      the definition allows. A new ref the module does not define keeps its
      type only when that type holds no markup, or when a superuser saves it.
    * a saved ref keeps its name when the module defines a ref of the new
      name with a type it does not allow.

  The Legacy Content Wrapper's `content` ref allows any type
  (`Brando.Content.Module.any_ref_type?/2`). The 0.51 upgrade put each
  free-standing block of a Villain site into it as the type it was (picture,
  video, header, html, svg, map, comment and so on), so a duplicate, a paste,
  a recovered block or a transfer of one keeps it. The markup rules below
  still hold it.

  A saved block's module changes for a superuser only: the editor never
  offers it, and it would change what the block's refs and vars have to
  satisfy under them (`hold_module/2`). When it does change, every saved ref
  is held to the new definition: a ref of a type it does not allow takes the
  definition's data.

  For anyone but a superuser (`Brando.Authorization.Boundary.superuser?/1`),
  the markup of an HTML ref (`text` and `params`), an SVG ref (`code` and
  `class`) and a media slot's SVG template (`template_svg`) stays what it
  was: a saved ref's own, or the module definition's for a new ref and for
  a saved ref whose type changes (a media slot that becomes an SVG takes its
  own SVG template). A definition of another type holds none, as the
  wrapper's text `content` holds none for an HTML ref. A new ref may also
  carry markup a ref of the same name holds in a saved block of the same
  module, as a copied or pasted block does. Anything else is put back, and
  the editor's other changes, an HTML ref's `values` included, are kept.

  Changes are put back rather than refused. The editor never offers them, so
  only a crafted request or a stale view sends them; and a refused change
  would still sit in the editor's changeset, where live preview and the edit
  session pass it on to other editors before any save. Invalid `values` are
  refused: they render as nothing, so they can sit in a changeset safely.
  """

  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization.Boundary
  alias Brando.Content.Block
  alias Brando.Content.Module, as: ContentModule
  alias Brando.Content.Ref
  alias Brando.Villain.Blocks
  alias Brando.Villain.Blocks.HtmlBlock
  alias Ecto.Changeset

  # The data fields that are markup, by ref type
  @markup %{"html" => [:text, :params], "svg" => [:code, :class], "media" => [:template_svg]}
  @markup_types Map.keys(@markup)

  @doc "The ref types whose data holds markup only a superuser changes."
  def markup_types, do: @markup_types

  @doc "The data fields of a ref of `type` that are markup."
  @spec markup_fields(String.t()) :: [atom()]
  def markup_fields(type), do: Map.get(@markup, type, [])

  @doc """
  `block`, a stored version's, without its refs' markup: what a save by anyone but
  a superuser writes over a block whose refs are of the same types.
  """
  @spec without_markup(struct()) :: struct()
  def without_markup(%{refs: [_ | _] = refs} = block), do: %{block | refs: Enum.map(refs, &drop_markup/1)}
  def without_markup(block), do: block

  defp drop_markup(%{data: %{type: type, data: %_{} = data}} = ref),
    do: put_in(ref.data.data, Map.drop(data, markup_fields(type)))

  defp drop_markup(ref), do: ref

  @doc "Whether `user` (a user, an id or `nil`) may change a ref's markup."
  @spec may_change_markup?(term()) :: boolean()
  def may_change_markup?(user), do: Boundary.superuser?(actor(user))

  @doc """
  The block changeset `changeset` with a saved block's module put back,
  unless `user` is a superuser.
  """
  @spec hold_module(Changeset.t(), term()) :: Changeset.t()
  def hold_module(%Changeset{} = changeset, user) do
    if module_changed?(changeset) and not Boundary.superuser?(actor(user)) do
      changeset |> Changeset.delete_change(:module_id) |> Changeset.delete_change(:module_origin)
    else
      changeset
    end
  end

  @doc "Whether a saved block's module changes in `changeset`."
  @spec module_changed?(Changeset.t()) :: boolean()
  def module_changed?(%Changeset{data: %{id: id}} = changeset) when not is_nil(id),
    do: Changeset.changed?(changeset, :module_id) or Changeset.changed?(changeset, :module_origin)

  def module_changed?(_changeset), do: false

  @doc """
  The block changeset `changeset` with its cast refs held to what `user`
  may change.
  """
  @spec guard(Changeset.t(), term()) :: Changeset.t()
  def guard(%Changeset{} = changeset, user) do
    if module_changed?(changeset),
      do: changeset |> put_saved_refs() |> guard_refs(user, true),
      else: guard_refs(changeset, user, false)
  end

  defp guard_refs(%Changeset{changes: %{refs: [_ | _] = refs}} = changeset, user, moved?) do
    state = %{block: changeset, user: user, module: :unloaded, superuser: :unknown, moved?: moved?}
    {refs, _state} = Enum.map_reduce(refs, state, &guard_ref/2)

    revalidate(%{changeset | changes: Map.put(changeset.changes, :refs, refs)})
  end

  defp guard_refs(changeset, _user, _moved?), do: changeset

  # A module change holds refs the save does not mention as well
  defp put_saved_refs(%Changeset{data: block} = changeset) do
    %{refs: saved} = Brando.Repo.preload(block, :refs)
    cast = Map.get(changeset.changes, :refs, [])
    cast_ids = MapSet.new(cast, & &1.data.id)

    unmentioned =
      saved |> Enum.reject(&MapSet.member?(cast_ids, &1.id)) |> Enum.map(&%{Changeset.change(&1) | action: :update})

    %{changeset | changes: Map.put(changeset.changes, :refs, cast ++ unmentioned)}
  end

  defp guard_ref(%Changeset{action: action} = ref, state) when action in [:replace, :delete, :ignore],
    do: {ref, state}

  defp guard_ref(%Changeset{} = ref, state) do
    old = ref.data.data
    new = ref |> Changeset.get_field(:data) |> applied()
    {ref, state} = guard_name(ref, new, state)

    cond do
      is_nil(new) ->
        {ref, state}

      not is_nil(old) and type(old) == type(new) and not state.moved? ->
        guard_markup(ref, old, new, old, state)

      true ->
        guard_type(ref, old, new, state)
    end
  end

  defp guard_ref(ref, state), do: {ref, state}

  # A saved ref takes a new name only when the module defines no ref of that
  # name of another type: otherwise it would take that ref's place in the
  # template. A name the module does not define (a revision restored after a
  # rename gives one back) renders nowhere.
  defp guard_name(%Changeset{data: %{id: id}, changes: %{name: name}} = ref, new, state) when not is_nil(id) do
    {definition, state} = definition(state, name)

    if definition && not allows?(state, definition, type(new)),
      do: {Changeset.delete_change(ref, :name), state},
      else: {ref, state}
  end

  defp guard_name(ref, _new, state), do: {ref, state}

  # A changed type, or a new ref
  defp guard_type(ref, old, new, state) do
    {definition, state} = definition(state, Changeset.get_field(ref, :name))

    cond do
      definition && allows?(state, definition, type(new)) ->
        guard_markup(ref, old, new, markup_source(old, new, definition), state)

      definition && state.moved? ->
        {put_data(ref, definition.data), state}

      old ->
        {put_data(ref, old), state}

      definition ->
        {put_data(ref, definition.data), state}

      true ->
        guard_undefined(ref, new, state)
    end
  end

  # A media slot that became an SVG takes its own SVG template
  defp markup_source(old, new, definition) do
    if type(old) == "media" and type(new) == "svg", do: old, else: definition
  end

  # A new ref the module does not define
  defp guard_undefined(ref, new, state) do
    if type(new) in @markup_types do
      {state, superuser?} = superuser?(state)
      if superuser?, do: {ref, state}, else: {%{ref | action: :ignore}, state}
    else
      {ref, state}
    end
  end

  # Whether the module's definition of a ref allows `type`. The Legacy
  # Content Wrapper's `content` allows any (`ContentModule.any_ref_type?/2`):
  # it holds each wrapped block as the type it was.
  defp allows?(state, definition, type),
    do: type_allowed?(definition, type) or ContentModule.any_ref_type?(state.module, definition.name)

  defp type_allowed?(%{data: %{type: type}}, type), do: true

  defp type_allowed?(%{data: %{type: "media", data: data}}, type) do
    available = Map.get(data || %{}, :available_blocks) || []
    type in available and Blocks.ref_types_compatible?(Blocks.MediaBlock, block_module(type))
  end

  defp type_allowed?(_definition, _type), do: false

  defp block_module(type) do
    Keyword.get(Blocks.list_blocks(), String.to_existing_atom(type))
  rescue
    ArgumentError -> nil
  end

  # `source` is where the ref's markup may come from: the saved ref or its
  # module definition.
  defp guard_markup(ref, old, new, source, state) do
    type = type(new)

    allowed = if type in @markup_types, do: markup(type, baseline(type, source))

    if is_nil(allowed) or comparable(type, markup(type, new.data)) == comparable(type, allowed),
      do: {ref, state},
      else: guard_changed_markup(ref, old, new, allowed, state)
  end

  defp guard_changed_markup(ref, old, new, allowed, state) do
    {state, superuser?} = superuser?(state)

    cond do
      superuser? -> {ref, state}
      is_nil(old) and stored?(state, ref, type(new), new.data) -> {ref, state}
      true -> {restore(ref, new, allowed), state}
    end
  end

  # The data the markup is held to: the source's own when it is of the same
  # type, or a media slot's SVG template when the ref became an SVG.
  defp baseline(type, %{data: %{type: type, data: data}}), do: data
  defp baseline(type, %{type: type, data: data}), do: data
  defp baseline("svg", %{data: %{type: "media", data: data}}), do: data && data.template_svg
  defp baseline("svg", %{type: "media", data: data}), do: data && data.template_svg
  defp baseline(_type, _source), do: nil

  defp markup(_type, nil), do: %{}
  defp markup(type, data), do: Map.new(@markup[type], &{&1, Map.get(data, &1)})

  defp comparable("html", markup),
    do: {Map.get(markup, :text), Enum.map(Map.get(markup, :params) || [], &param/1)}

  defp comparable("svg", markup), do: {Map.get(markup, :code), Map.get(markup, :class)}

  defp comparable("media", markup) do
    case Map.get(markup, :template_svg) do
      nil -> {nil, nil}
      template -> comparable("svg", markup("svg", template))
    end
  end

  defp param(param), do: {field(param, :key), field(param, :label), to_string(field(param, :type))}

  defp field(param, key), do: Map.get(param, key, Map.get(param, Atom.to_string(key)))

  defp restore(ref, %{data: data} = new, allowed) do
    type = type(new)
    cleared = Map.new(@markup[type], &{&1, nil})
    data = struct(data, Map.merge(cleared, allowed))
    data = if type == "html", do: %{data | params: data.params || []}, else: data
    ref = put_data(ref, %{new | data: data})

    case type do
      "html" ->
        case HtmlBlock.invalid_keys(data) do
          [] ->
            ref

          keys ->
            Changeset.add_error(ref, :data, "has an invalid value for %{keys}",
              keys: Enum.join(keys, ", "),
              validation: :html_params
            )
        end

      _ ->
        ref
    end
  end

  defp put_data(ref, data) do
    errors = Keyword.delete(ref.errors, :data)
    ref = %{ref | errors: errors}
    ref |> Changeset.force_change(:data, data) |> revalidate()
  end

  @doc "`changeset` with `valid?` read from its errors and nested changesets, after one of them was changed by hand."
  @spec revalidate(Changeset.t()) :: Changeset.t()
  def revalidate(%Changeset{} = changeset), do: %{changeset | valid?: changeset.errors == [] and nested_valid?(changeset)}

  defp nested_valid?(%Changeset{changes: changes}) do
    Enum.all?(changes, fn
      {_key, %Changeset{} = changeset} -> valid?(changeset)
      {_key, list} when is_list(list) -> Enum.all?(list, &valid?/1)
      _ -> true
    end)
  end

  defp valid?(%Changeset{action: :ignore}), do: true
  defp valid?(%Changeset{valid?: valid?}), do: valid?
  defp valid?(_), do: true

  # A ref in a saved block of the same module, with the same name and this
  # markup: a copy of a saved block brings its refs' markup along. The query
  # compares every markup field, so any number of saved refs that share some
  # of them cannot hide the one that holds them all. The row it finds is
  # compared again here, so the query is never the only check.
  defp stored?(state, ref, type, data) do
    module_id = Changeset.get_field(state.block, :module_id)
    origin = Changeset.get_field(state.block, :module_origin) || :local
    name = Changeset.get_field(ref, :name)
    markup = comparable(type, markup(type, data))
    query = module_id && name && not holds_nul?(markup) && stored_query(type, markup)

    if query,
      do: stored_in_module?(query, {origin, module_id, name}, type, markup),
      else: false
  end

  defp stored_in_module?(query, {origin, module_id, name}, type, markup) do
    query =
      from r in query,
        join: b in Block,
        on: b.id == r.block_id,
        where: b.module_origin == ^origin and b.module_id == ^module_id and r.name == ^name,
        select: r.data,
        limit: 1

    case Brando.Repo.one(query) do
      %{data: stored} -> comparable(type, markup(type, stored)) == markup
      nil -> false
    end
  end

  # Postgres stores no NUL in text or jsonb, so no saved ref holds such
  # markup, and a query for it would raise
  defp holds_nul?(value) when is_binary(value), do: String.contains?(value, <<0>>)
  defp holds_nul?(value) when is_tuple(value), do: value |> Tuple.to_list() |> holds_nul?()
  defp holds_nul?(value) when is_list(value), do: Enum.any?(value, &holds_nul?/1)
  defp holds_nul?(_value), do: false

  defp stored_query("html", {text, _params}) when is_nil(text), do: nil

  # `params` as `comparable/2` reads them: missing or null is none, and a
  # parameter without a type is a text parameter (the embed's default)
  defp stored_query("html", {text, params}) do
    params = Enum.map(params, &Tuple.to_list/1)

    from r in Ref,
      where:
        fragment("?->>'type'", r.data) == "html" and fragment("?->'data'->>'text'", r.data) == ^text and
          fragment(
            """
            CASE jsonb_typeof(?->'data'->'params')
              WHEN 'array' THEN (
                SELECT coalesce(jsonb_agg(jsonb_build_array(
                  p->>'key',
                  p->>'label',
                  CASE WHEN jsonb_exists(p, 'type') THEN coalesce(p->>'type', '') ELSE 'text' END
                ) ORDER BY ordinality), '[]'::jsonb)
                FROM jsonb_array_elements(?->'data'->'params') WITH ORDINALITY AS params(p, ordinality)
              )
              ELSE '[]'::jsonb
            END = ?::jsonb
            """,
            r.data,
            r.data,
            ^params
          )
  end

  defp stored_query("svg", {code, _class}) when is_nil(code), do: nil

  defp stored_query("svg", {code, class}) do
    from r in Ref,
      where:
        fragment("?->>'type'", r.data) == "svg" and fragment("?->'data'->>'code'", r.data) == ^code and
          fragment("?->'data'->>'class' IS NOT DISTINCT FROM ?::text", r.data, ^class)
  end

  defp stored_query(_type, _markup), do: nil

  defp definition(%{module: :unloaded, block: block} = state, name) do
    module =
      case Changeset.get_field(block, :module_id) do
        nil -> nil
        id -> Brando.Content.fetch_module(id, Changeset.get_field(block, :module_origin) || :local)
      end

    definition(%{state | module: module}, name)
  end

  defp definition(%{module: %{refs: refs}} = state, name) when is_list(refs),
    do: {Enum.find(refs, &(&1.name == name)), state}

  defp definition(state, _name), do: {nil, state}

  defp superuser?(%{superuser: :unknown, user: user} = state) do
    superuser? = may_change_markup?(user)
    {%{state | superuser: superuser?}, superuser?}
  end

  defp superuser?(%{superuser: superuser?} = state), do: {state, superuser?}

  defp actor(nil), do: %{id: nil}
  defp actor(id) when is_integer(id), do: %{id: id}
  defp actor(user), do: user

  defp applied(%Changeset{} = changeset), do: Changeset.apply_changes(changeset)
  defp applied(data), do: data

  defp type(%{type: type}), do: to_string(type)
  defp type(_), do: nil
end
