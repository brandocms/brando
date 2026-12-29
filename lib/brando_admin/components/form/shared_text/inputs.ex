defmodule BrandoAdmin.Components.Form.SharedText.Inputs do
  @moduledoc """
  Resolves a form's inputs to entry keys. An editor can see the document
  through several named forms. Neither the schema's list of columns nor
  everything in a changeset is a list of inputs the editor can write.
  """

  import Brando.EditSession.RowKey

  alias Brando.Blueprint.Forms.Input
  alias Brando.Blueprint.Sensitive
  alias Brando.EditSession.Entry
  alias Brando.EditSession.Text
  alias Brando.Type.I18nString
  alias BrandoAdmin.Components.Form.LockedFields
  alias BrandoAdmin.Components.Form.Rows.Grants
  alias BrandoAdmin.Components.Form.Visibility
  alias Ecto.Changeset

  @meta ~w(meta_title meta_description meta_canonical_url meta_image_id meta_max_snippet meta_nosnippet)a
  @system ~w(id creator_id updated_by_id inserted_at updated_at edited_at content_modified_at deleted_at)a

  def describe(%{assigns: assigns}) do
    schema = assigns.entry.__struct__
    inputs = inputs(schema, assigns.form_blueprint)

    forms =
      if function_exported?(schema, :__forms__, 0),
        do: Enum.flat_map(schema.__forms__(), &inputs(schema, &1)),
        else: inputs

    rich = for {key, %{type: :rich_text}} <- forms, uniq: true, do: key
    lists = Grants.lists(schema, assigns.form_blueprint)

    meta = if assigns[:has_meta?], do: @meta, else: []
    dates = if assigns[:has_scheduled_publishing?], do: [:publish_at, :unpublish_at], else: []
    drawers = for key <- meta ++ dates, do: {key, %{type: :drawer, opts: []}}

    %{
      inputs: drawers ++ inputs,
      conditional?: Enum.any?(inputs, fn {_, input} -> conditional?(input.opts || []) end),
      declared: Enum.uniq(Keyword.keys(forms ++ drawers)),
      localized: for({key, _} <- inputs, schema.__schema__(:type, key) == I18nString, uniq: true, do: key),
      rich: rich,
      lists: lists,
      rich_rows: Grants.rich(schema, assigns.form_blueprint),
      mixed: mixed_inputs(inputs, forms, rich),
      scalar:
        (schema.__schema__(:fields) ++ schema.__schema__(:virtual_fields)) -- (schema.__schema__(:embeds) ++ @system)
    }
  end

  defp mixed_inputs(_, _, []), do: []

  defp mixed_inputs(inputs, forms, rich) do
    mixed = for {key, %{type: type}} <- forms, type != :rich_text, key in rich, uniq: true, do: key
    for {key, %{type: type}} <- inputs, key in mixed, uniq: true, do: {key, type}
  end

  defp conditional?(opts), do: is_tuple(opts[:hidden]) or is_function(opts[:hidden], 1) or is_tuple(opts[:show_if])

  defp inputs(schema, form) do
    for tab <- form.tabs,
        group <- tab.fields,
        %Input{name: field, type: type} = input <- group.fields,
        type not in [:gallery, :entries],
        type != :multi_select or match?({:array, _}, schema.__schema__(:type, field)),
        key = owner_key(schema, field),
        key not in @system,
        is_nil(schema.__schema__(:embed, key)),
        not is_nil(schema.__schema__(:type, key)),
        do: {key, input}
  end

  defp owner_key(schema, field) do
    case schema.__schema__(:association, field) do
      %Ecto.Association.BelongsTo{owner_key: key} -> key
      _ -> field
    end
  end

  def authorize(member, form, access) do
    schema = member.entry.__struct__
    locked = LockedFields.keys(schema, member.form, access.superuser?)

    offered =
      for {key, input} <- member.fields.inputs,
          key not in locked,
          offered?(member.frontend, input),
          not Visibility.hidden?(input.opts, form),
          permitted?(key, access),
          into: %{},
          do: {key, input}

    visible =
      for {key, input} <- offered,
          input.type != :password,
          key not in access.protected,
          not Sensitive.field?(schema, key),
          leaf <- leaves(key, input, schema.__schema__(:type, key)),
          into: %{},
          do: {leaf, input}

    grants = rows(member, locked, access.superuser?)
    Map.merge(member, %{access: access, locked: locked, visible: visible, offered: Map.keys(offered), rows: grants})
  end

  # Embedded rows have grants of their own, by the same rules: the list has
  # to be on the form and open, and so does each input in it.
  defp rows(%{fields: %{lists: lists}, frontend: frontend}, locked, superuser?),
    do: Grants.new(lists, Grants.offered(lists, locked, frontend), superuser?)

  defp permitted?(:publish_at, access), do: access.schedule?
  defp permitted?(:unpublish_at, access), do: access.schedule? and access.publish?
  defp permitted?(_, _), do: true

  defp offered?(nil, _), do: true
  defp offered?(%{input: key}, %Input{name: key}), do: true
  defp offered?(_, _), do: false

  defp leaves(field, %{opts: opts}, I18nString) do
    for {language, _} <- BrandoAdmin.Components.Form.Input.i18n_languages(opts[:languages] || :admin),
        do: {field, language}
  end

  defp leaves(field, _, _), do: [field]

  # A server action can explicitly change a hidden sibling of a custom
  # control. Only that user's form can collect such a change. Never treat
  # a browser posting an absent input as a grant.
  def allowed?(member, key, held) when is_row_key(key), do: Grants.visible?(member.rows, key, held)
  def allowed?(member, key, %{retired?: true}), do: Map.has_key?(member.visible, key)

  def allowed?(member, key, held) do
    (Map.has_key?(member.visible, key) or own_action?(member, key, held)) and
      Entry.allowed?(held, &value_allowed?(member.access, key, &1))
  end

  defp own_action?(member, key, %{pending?: true, operation: %{source: :action, author_id: author, form: form}}),
    do: author == member.user.id and form == member.form.name and action?(member, key)

  defp own_action?(_, _, _), do: false

  def permitted?(member, key, :check, versions) do
    held = member.operations[key]

    (Map.has_key?(member.visible, key) and unrestricted?(member.access, key)) or
      (match?(%{version: _}, held) and held.version == versions[key] and allowed?(member, key, held))
  end

  def permitted?(member, key, value, versions) do
    held = member.operations[key]

    (Map.has_key?(member.visible, key) or
       (own_action?(member, key, held) and (is_nil(versions) or held.version == versions[key]))) and
      value_allowed?(member.access, key, value)
  end

  defp unrestricted?(access, :status), do: access.publish?
  defp unrestricted?(access, :role), do: is_nil(access.roles)
  defp unrestricted?(_, _), do: true

  defp value_allowed?(%{publish?: false}, :status, value),
    do: value not in [:published, :pending, "published", "pending", 1, 2]

  defp value_allowed?(%{roles: roles}, :role, value) when is_list(roles),
    do: Enum.any?(roles, &(value in [&1, to_string(&1)]))

  defp value_allowed?(_, _, _), do: true

  defp action?(member, key) do
    is_nil(member.frontend) and key in member.fields.scalar and key not in member.fields.localized and
      key not in member.locked and
      key not in member.access.protected and not Sensitive.field?(member.entry.__struct__, key) and
      permitted?(key, member.access)
  end

  @doc "Whether the editor may set the field `name`, which this form has no input for, through a control beside it."
  def settable?(member, name, value) do
    case Enum.find(member.fields.scalar, &(to_string(&1) == name)) do
      nil -> false
      key -> action?(member, key) and shareable?(member, key, value)
    end
  end

  def omitted(member) do
    fields = if member.frontend, do: member.fields.scalar, else: member.fields.declared
    fields -- member.offered
  end

  def filter(params, member) do
    {removed, allowed} = Map.split(params, Enum.map(omitted(member), &to_string/1))
    {removed, localized(allowed, member)}
  end

  # A map is one column, but each language is a separate edit. Languages
  # this form does not offer, including older ones no longer configured,
  # belong to the stored row regardless of the submitted map.
  defp localized(params, member) do
    for field <- member.fields.localized,
        name = to_string(field),
        Map.has_key?(params, name),
        {:ok, posted} <- [I18nString.cast(params[name])],
        reduce: params do
      acc ->
        languages = for {{^field, language}, _} <- member.visible, do: language
        stored = translations(Map.get(member.entry, field))
        Map.put(acc, name, Map.merge(stored, Map.take(posted, languages)))
    end
  end

  # LiveView names the first input as a recovery target regardless of
  # where the editor typed. Only the hook knows the actual input names.
  def targets(member, params, _target, _path, offline) when is_list(offline) do
    inputs =
      for key <- Map.keys(member.visible),
          Map.has_key?(params, to_string(Entry.parent(key))),
          offline?(member, key, offline),
          do: key

    with_slugs(member, params, inputs, inputs)
  end

  def targets(member, params, target, path, nil) do
    inputs =
      for key <- Map.keys(member.visible),
          field = Entry.parent(key),
          Map.has_key?(params, to_string(field)),
          (field == target and targeted?(key, path)) or untargeted?(member, key, params, path),
          do: key

    with_slugs(member, params, inputs, List.wrap(target))
  end

  # A generated slug has no input event of its own. A slug explicitly
  # edited offline is a manual input even when its source changed too.
  defp with_slugs(member, params, inputs, sources) do
    for {key, %{type: :slug} = input} <- member.visible,
        key not in inputs,
        Map.has_key?(params, to_string(key)),
        Enum.any?(sources, &derived?(input, &1, member, key)),
        into: Map.new(inputs, &{&1, :input}),
        do: {key, :derived}
  end

  # Recovery names the actual input. A translated column has one
  # input per language, and a multi-select posts repeated field[] values.
  def offline?(_, _, []), do: false

  def offline?(member, key, names) do
    name = member.entry.__struct__.__naming__().singular <> Enum.map_join(Entry.path(key), &"[#{&1}]")

    name in names or
      (is_atom(key) and (name <> "[]") in names and match?({:array, _}, member.entry.__struct__.__schema__(:type, key)))
  end

  # A custom control may send the whole form without a target. It
  # can continue its previous edit while peer values stay protected.
  defp untargeted?(member, key, params, nil) do
    case {member.operations[key], fetch(params, key)} do
      {_, {:ok, current}} when is_map_key(member.superseded, key) ->
        not echo?(member, key, current)

      {%{retired?: true}, {:ok, current}} ->
        current != Text.stored(member.entry, key) and not echo?(member, key, current)

      {%{operation: %{author_id: author}, value: previous, pending?: pending?}, {:ok, current}} ->
        (not pending? or author == member.user.id) and current != previous

      _ ->
        false
    end
  end

  defp untargeted?(_, _, _, _), do: false

  # A queued event carries the fingerprint of the public input shown
  # by that form, however many other values the session has since seen.
  def echo?(member, key, value) do
    name = to_string(key)
    digest = Brando.Drafts.checksum(value)
    Enum.any?(member[:observed_inputs] || [], &(&1[name] == digest))
  end

  defp targeted?({_, language}, [_, _, locale | _]), do: language == locale
  defp targeted?(_, _), do: true

  # The initiating browser sends the generated slug with its ordinary
  # source input. A manually cleared URL follows again until someone
  # edits it. A peer's URL must survive a late validate of the title.
  defp derived?(%{type: :slug, opts: opts}, target, member, field) when not is_nil(target) do
    target in List.wrap(opts[:source]) and
      case member.operations[field] do
        nil ->
          Map.get(member.entry, field) in [nil, ""]

        %{pending?: true, operation: op, value: value} ->
          op.author_id == member.user.id and (value == "" or op.source == :derived)

        _ ->
          false
      end
  end

  defp derived?(_, _, _, _), do: false

  # Only browser inputs can become operations here. In particular, never
  # copy a value generated by a trait from changeset.changes. Rich text is
  # the exception: the accepted, normalized markup is what may leave.
  def edits(member, previous, changeset, edit) do
    %{entry_params: params, targets: targets, echoed: echoed} = edit

    for {key, input} <- member.visible,
        field = Entry.parent(key),
        field not in echoed,
        key not in edit.overlaid,
        {:ok, value} <- [fetch(params, key)],
        not Brando.RichText.refused?(changeset, field),
        Map.has_key?(targets, key) or fallback?(previous, changeset, key, edit),
        value <- [accepted(value, input, changeset, field)],
        shareable?(member, key, value),
        do: operation(member, key, value, Map.get(targets, key, :input), edit.identity)
  end

  defp fetch(params, {field, language}) do
    case params[to_string(field)] do
      %{} = map -> Map.fetch(map, language)
      _ -> :error
    end
  end

  defp fetch(params, field), do: Map.fetch(params, to_string(field))

  defp accepted(value, input, %{data: %schema{}} = changeset, field) do
    if input.type == :rich_text or
         (function_exported?(schema, :__rich_text_fields__, 0) and field in schema.__rich_text_fields__()),
       do: Changeset.get_field(changeset, field),
       else: value
  end

  # A plain alternate form may legitimately store literal text. It must
  # never feed markup rejected by a rich editor to its document or copy.
  def shareable?(member, key, value) do
    value_allowed?(member.access, key, value) and Text.safe?(key, value, member.fields.rich)
  end

  # Untargeted validations are used by custom controls and by LiveView
  # recovery. A value already supplied by the session is never an edit.
  defp fallback?(previous, current, key, edit) do
    is_nil(edit.target) and read(previous, key) != read(current, key)
  end

  def replacements(member, previous, source, fields, mode) do
    fields = Enum.uniq(fields ++ Keyword.keys(source.errors) ++ Keyword.keys(previous.errors))
    keys = if mode == :action, do: Enum.uniq(fields ++ Map.keys(member.visible)), else: Map.keys(member.visible)

    for key <- keys,
        field = Entry.parent(key),
        field in fields,
        Map.has_key?(member.visible, key) or (mode == :action and action?(member, key)),
        not Brando.RichText.refused?(source, field),
        value <- [read(source, key)],
        value != read(previous, key),
        shareable?(member, key, value),
        do: operation(member, key, value, mode, nil)
  end

  # The recovery copy belongs to this user and named form. Only the
  # server recorded these names, and the current grants still apply.
  def restored_actions(member, source, names) do
    for key <- member.fields.scalar,
        to_string(key) in names,
        not Map.has_key?(member.visible, key),
        action?(member, key),
        not Brando.RichText.refused?(source, key),
        {:ok, value} <- [Changeset.fetch_change(source, key)],
        shareable?(member, key, value),
        do: Map.put(operation(member, key, value, :action, nil), :order, nil)
  end

  defp read(source, {field, lang}), do: translations(Changeset.get_field(source, field))[lang] || ""

  defp read(source, field) do
    case Keyword.has_key?(source.errors, field) && Map.fetch(source.params || %{}, to_string(field)) do
      {:ok, raw} -> raw
      _ -> Changeset.get_field(source, field)
    end
  end

  # Raw browser values (for example "false") and their cast values
  # represent the same input on a validated form or a saved entry.
  def matches?(source, key, raw) do
    value = Map.get_lazy(source.changes, key, fn -> read(source, key) end)
    value == raw or (is_atom(key) and cast_matches?(source.data, key, raw, value))
  end

  # Use the changeset's empty-value rules for blank strings and arrays.
  defp cast_matches?(data, key, raw, value) do
    cast = Changeset.cast(data, %{key => raw}, [key])
    cast.valid? and Changeset.get_field(cast, key) == value
  end

  # A picker which calls put_change on a validated form inherits both
  # its earlier input and its cast result. That pair is a snapshot, not
  # a fresh write by the picker. A setter replacing the value still wins.
  def picker_value(source, key, held) do
    field = Entry.parent(key)
    absent? = not Map.has_key?(source.changes, field) and not Keyword.has_key?(source.errors, field)

    case validated_param(source, key) do
      {:ok, raw} ->
        cond do
          matches?(source, key, raw) -> {:ok, held}
          # put_change leaves an invalid input's old param and error
          # intact. Recast the explicit correction through the form.
          Keyword.has_key?(source.errors, field) -> Map.fetch(source.changes, key)
          # Setting the saved value removes the change. Replace the old
          # param too, or the input keeps showing the previous edit.
          absent? -> {:ok, read(source, key)}
          true -> nil
        end

      :error ->
        if absent?, do: {:ok, held}
    end
  end

  defp validated_param(%{action: :validate, params: params}, key) when is_map(params), do: fetch(params, key)
  defp validated_param(_, _), do: :error

  defp translations(value) do
    case I18nString.cast(value) do
      {:ok, values} -> values
      :error -> %{}
    end
  end

  defp operation(member, key, value, source, identity) do
    initial = Text.stored(member.entry, key)
    initial = if Text.safe?(key, initial, member.fields.rich), do: initial
    edit = %{key: key, value: value, initial: initial, source: source, identity: identity}
    if source == :derived, do: Map.put(edit, :order, member.operations[key][:order]), else: edit
  end
end
