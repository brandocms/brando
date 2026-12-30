defmodule BrandoAdmin.Components.Form.RecoveryAccess do
  @moduledoc """
  What an editor may see and do now with unsaved work kept for them, asked
  every time it is listed, shown, downloaded, restored or discarded.

  An editor's rights, the form and the record can have changed since the work
  was kept. A value counts only where this form still has an open input for
  it, in that language and row, and takes that value: the rules an edit is
  accepted by (`SharedText.Inputs`, `Rows.Grants`). What a condition hides
  is judged by the form as the work would leave it, not as it is now: an
  input the work itself reveals is there.
  """

  import Phoenix.Component, only: [to_form: 2]

  alias Brando.Blueprint.Sensitive
  alias Brando.EditSession.Rows
  alias Brando.EditSession.Text
  alias BrandoAdmin.Components.Form.Rows.Grants
  alias BrandoAdmin.Components.Form.SharedText
  alias BrandoAdmin.Components.Form.SharedText.Inputs

  @type t :: map()

  @doc """
  The editor's rights now, on a form that holds `params`. `:error` when they
  may not change the entry, or that can't be told: then nothing is shown.
  """
  @spec new(Phoenix.LiveView.Socket.t(), map()) :: {:ok, t()} | :error
  def new(%{assigns: %{schema: schema, entry: entry, current_user: user}} = socket, params \\ %{}) do
    form = to_form(schema.changeset(entry, Map.drop(params, relations(schema)), user), [])

    case SharedText.current_member(socket, form) do
      %{access: %{write?: true}} = member -> {:ok, member}
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp relations(schema),
    do: Enum.map(schema.__schema__(:associations) ++ schema.__schema__(:embeds), &to_string/1)

  @doc """
  Whether the edit at `address` with `value` (`Brando.EditSession.Recovery`) may
  be shown and restored. `actions` names the fields the editor set through a
  control beside them, which this form has no input for.
  """
  @spec allowed?(t(), [String.t()], map(), [String.t()]) :: boolean()
  def allowed?(member, address, value, actions \\ [])

  # Says which fields come back with the revision, and nothing they hold
  def allowed?(_member, ["working_copy", "revision", "fields"], _value, _actions), do: true

  def allowed?(member, ["blocks", field, _uid], _value, _actions),
    do: is_nil(member.frontend) and Enum.any?(member.form.blocks, &(to_string(&1.name) == field))

  def allowed?(member, ["rows", kind | path], _value, _actions) when kind in ["member", "order"] do
    list = if kind == "member", do: Enum.drop(path, -1), else: path
    row_access(member, list, nil) == :write
  end

  def allowed?(member, ["rows", "leaf" | path], value, _actions) do
    {list, [_row, column | language]} = Enum.split(path, if(rem(length(path), 2) == 1, do: -2, else: -3))

    row_access(member, list, column) in [:write, :server] and
      safe_in_row?(member, list, column, raw(value, column, language))
  end

  def allowed?(member, [name | language], value, actions) do
    raw = raw(value, name, language)

    case Enum.find(Map.keys(member.visible), &(address(&1) == [name | language])) do
      nil -> name in actions and Inputs.settable?(member, name, raw)
      key -> Inputs.shareable?(member, key, raw)
    end
  end

  @doc """
  Whether what an editor typed at `address` may be kept for them. An input that a
  condition hides by now was there, and is offered when it is there again. So is a
  block they edit on the site, where none are offered.
  """
  @spec typed?(t(), [String.t()], map(), [String.t()]) :: boolean()
  def typed?(member, ["blocks" | _] = address, value, actions) do
    frontend = if member.frontend[:input], do: member.frontend
    allowed?(%{member | frontend: frontend}, address, value, actions)
  end

  def typed?(member, address, value, actions),
    do: allowed?(Inputs.without_conditions(member), address, value, actions)

  defp raw(value, name, []), do: value[name]
  defp raw(value, name, [language]), do: (value[name] || %{})[language]

  # Markup a rich text refuses is stored nowhere
  defp safe_in_row?(member, list, column, value) do
    list = list_address(member, list)
    name = known(Grants.spec(member.rows.lists, list).columns, column)
    Text.safe?(Rows.leaf(list, nil, name), value, member.fields.rich_rows)
  end

  defp address({field, language}), do: [to_string(field), language]
  defp address(field), do: [to_string(field)]

  # The access to a row's input, or to the list's rows for no column
  defp row_access(member, list, column) do
    with [_ | _] = address <- list_address(member, list),
         %{} = spec <- Grants.spec(member.rows.lists, address),
         name when is_nil(column) or not is_nil(name) <- column && known(spec.columns, column) do
      Grants.access(member.rows, if(name, do: Rows.leaf(address, nil, name), else: Rows.order(address)))
    else
      _ -> :unknown
    end
  end

  # The strings of a stored address as the fields they name
  defp list_address(member, [field | nested]) do
    with name when not is_nil(name) <- known(Map.keys(member.rows.lists), field) do
      nested
      |> Enum.chunk_every(2)
      |> Enum.reduce([name], &nested_list(member, &2, &1))
    end
  end

  defp list_address(_member, _list), do: nil

  defp nested_list(member, [_ | _] = list, [row, field]) do
    fields = member.rows.lists |> Grants.spec(list) |> Grants.nested()
    if name = known(fields, field), do: list ++ [row, name]
  end

  defp nested_list(_member, _list, _step), do: nil

  defp known(names, name), do: Enum.find(names, &(to_string(&1) == name))

  @doc """
  The payload of a whole copy (`Brando.Drafts.EntryDraft`) without what the
  editor may not have now.
  """
  @spec payload(t(), map()) :: map()
  def payload(member, payload) do
    payload
    |> update("main", &main(member, &1, List.wrap(payload["actions"])))
    |> update("transformers", &Map.take(&1, for({name, _, _} <- member.form.transformers, do: to_string(name))))
    |> update("blocks", &Map.take(&1, Enum.map(member.form.blocks, fn %{name: name} -> to_string(name) end)))
  end

  defp update(payload, key, fun) do
    case payload do
      %{^key => value} when is_map(value) -> Map.put(payload, key, fun.(value))
      _ -> payload
    end
  end

  # A copy holds the whole form. Fields no form declares are the server's, and
  # stay.
  defp main(%{entry: %schema{}} = member, main, actions) do
    refused = MapSet.new(Inputs.omitted(member) ++ member.locked ++ member.access.protected, &to_string/1)
    visible = MapSet.new(Map.keys(member.visible), &hd(address(&1)))

    for {name, value} <- main,
        not Sensitive.field?(schema, name),
        kept <-
          if(MapSet.member?(refused, name),
            do: action(member, name, value, actions),
            else: shown(member, name, value, visible)
          ),
        into: %{},
        do: kept
  end

  defp action(member, name, value, actions),
    do: if(name in actions and Inputs.settable?(member, name, value), do: [{name, value}], else: [])

  defp shown(member, name, value, visible) do
    list = known(Map.keys(member.rows.lists), name)

    cond do
      list -> [{name, rows(member, [list], value)}]
      MapSet.member?(visible, name) -> field(member, name, value)
      true -> [{name, value}]
    end
  end

  defp field(member, name, value) do
    case Enum.filter(Map.keys(member.visible), &(hd(address(&1)) == name)) do
      [{_, _} | _] = languages when is_map(value) ->
        [
          {name,
           Map.take(
             value,
             for({_, language} = key <- languages, Inputs.shareable?(member, key, value[language]), do: language)
           )}
        ]

      [key] ->
        if Inputs.shareable?(member, key, value), do: [{name, value}], else: []

      _ ->
        [{name, value}]
    end
  end

  # The rows of a list without the values of inputs that are not this editor's
  defp rows(member, list, rows) when is_list(rows), do: Enum.map(rows, &rows(member, list, &1))

  defp rows(member, list, %{} = row) do
    case Grants.spec(member.rows.lists, list) do
      %{columns: columns} = spec ->
        nested = Grants.nested(spec)

        for {name, value} <- row,
            column = known(columns ++ nested, name) || :other,
            in_row?(member, list, column, nested),
            into: %{},
            do: {name, if(column in nested, do: rows(member, list ++ [nil, column], value), else: value)}

      _ ->
        row
    end
  end

  defp rows(_member, _list, value), do: value

  defp in_row?(member, list, column, nested) do
    column == :other or column in nested or
      Grants.access(member.rows, Rows.leaf(list, nil, column)) in [:write, :server]
  end
end
