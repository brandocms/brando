defmodule BrandoAdmin.Components.Form.Input.SubformHelpers do
  @moduledoc """
  Shared event handling helpers for subform components (Vars, Globals, PageVars).

  ## Reading a relation before rewriting it

  These handlers all rebuild a relation's list (drop a row, append a row,
  reorder). They MUST read it with `current_entries/2` — never
  `Ecto.Changeset.get_field/3`.

  `get_field/3` returns *applied structs*. The pending value survives into the
  struct, so the read looks correct, but writing structs back produces child
  changesets with **no changes** — the struct simply becomes the new `data`.
  Ecto then has nothing to write, so a row the user had typed into but not yet
  blurred silently reverts on save. Measured:

      get_field  -> put_change  =>  [{"one", %{}}]                 persists "orig"
      get_assoc  -> put_assoc   =>  [{"one", %{value: "PENDING"}}]  persists "PENDING"

  This is the same failure mode as the ref media FKs: a value that lives in
  `data` rather than in `changes` never reaches SQL. It is the append-changeset
  pattern in the `brando-changesets` skill, and the reason it insists on
  `get_assoc`.
  """

  alias Brando.Blueprint.Forms.Subform
  alias Brando.EditSession.Rows, as: Registers
  alias BrandoAdmin.Components.Form.Rows
  alias Ecto.Changeset

  @doc """
  The relation's current child CHANGESETS, pending edits intact.

  Dispatches on the schema so the same helpers serve both assoc-backed and
  embed-backed subforms (Vars are assocs, some Globals/PageVars are embeds).
  """
  def current_entries(%Changeset{} = changeset, field_name) do
    case relation_kind(changeset, field_name) do
      :assoc -> Changeset.get_assoc(changeset, field_name)
      :embed -> Changeset.get_embed(changeset, field_name)
    end
    |> case do
      %Ecto.Association.NotLoaded{} -> []
      nil -> []
      entries when is_list(entries) -> Enum.reject(entries, &removed?/1)
      entry -> entry
    end
  end

  # A saved row the editor removed stays in the relation as a changeset
  # marked for removal. It is not a row any more: the form doesn't show it,
  # and writing it back with `put_assoc` raises ("cannot replace related").
  # Leaving it out is enough, as `put_entries/3` derives the removal again
  # from the relation's data.
  defp removed?(%Changeset{action: action}) when action in [:replace, :delete], do: true
  defp removed?(_entry), do: false

  @doc "Writes a rebuilt child list back onto the relation, assoc or embed."
  def put_entries(%Changeset{} = changeset, field_name, entries) do
    case relation_kind(changeset, field_name) do
      :assoc -> Changeset.put_assoc(changeset, field_name, entries)
      :embed -> Changeset.put_embed(changeset, field_name, entries)
    end
  end

  @doc """
  Applies `op` to the relation's current entries (`apply_op/2`). A one-to-one
  relation with no row yet is shown as a new row, which is not in the
  changeset. A replacement from that row (a new row has no key) makes it the
  relation's row.
  """
  def apply_relation_op(%Changeset{} = changeset, field_name, op) do
    case {current_entries(changeset, field_name), op} do
      {[], {:replace, nil, entry}} ->
        if one?(changeset, field_name), do: entry, else: :stale

      {entries, op} ->
        apply_op(entries, op)
    end
  end

  defp one?(%Changeset{data: %module{}} = changeset, field_name) do
    relation =
      case relation_kind(changeset, field_name) do
        :assoc -> module.__schema__(:association, field_name)
        :embed -> module.__schema__(:embed, field_name)
      end

    relation.cardinality == :one
  end

  defp relation_kind(%Changeset{data: %module{}}, field_name) do
    if module.__schema__(:association, field_name), do: :assoc, else: :embed
  end

  ## Rows by identity
  #
  # The browser names a row by its key, not its position: positions move
  # under it when a row is added or removed before the click arrives. A saved
  # row's key is its id. A new row's is a key given to it when it was added
  # (`new_row/1`), which the row renders back as a hidden `_key` input
  # (`new_row_key/1`), so it survives the form being rebuilt from the
  # browser's fields.

  @key "_key"
  @implicit "_implicit_key"

  @doc "The row's key: `id-…` for a saved row, its `_key` for a new one, or nil."
  def row_key(%Phoenix.HTML.Form{source: source}), do: row_key(source)
  def row_key(%Changeset{data: data, params: params}), do: saved_key(data) || new_key(params)
  def row_key(%{} = entry), do: saved_key(entry)
  def row_key(_entry), do: nil

  @doc """
  The key of a row as the browser sends it: a saved row by its id, a new one by
  its `_key`.
  """
  def param_key(%{"id" => id}) when is_binary(id) and id != "", do: "id-" <> id
  def param_key(%{"id" => id}) when is_integer(id), do: "id-#{id}"
  def param_key(%{@key => key}) when is_binary(key) and key != "", do: key
  def param_key(_row), do: nil

  @doc """
  What stays the same of a row while its editors have it open: its key, and
  after its first save the key it had before. The browser tells by it that an
  input is still in the row it was in.
  """
  def row_name(%Phoenix.HTML.Form{source: source}), do: row_name(source)
  def row_name(row), do: Rows.name(row) || row_key(row)

  @doc """
  The attributes that tell the page which row an input is in, for the element
  around the inputs of `row`:

      <.inputs_for :let={row} field={@field}>
        <div {SubformHelpers.row_attrs(row, @field)}>…</div>
      </.inputs_for>

  The inputs themselves go by their index, which is another row's as soon as a
  row is added, moved or removed. Text typed while the connection was down goes
  back into the row it was typed in only when that row is told by these.

  There are none for the rows of an association whose schema has no `:id`
  (`Form.Rows.Grants.unlisted/1`): the page sends them all in every event, as the
  form has them from the page alone.
  """
  def row_attrs(%Phoenix.HTML.Form{} = row, %Phoenix.HTML.FormField{form: %{data: %schema{}}} = field) do
    if field.field in Rows.Grants.unlisted(schema) do
      %{}
    else
      key = row_key(row) || Enum.at(place_keys(field), row.index)
      %{"data-row-key" => key, "data-row-name" => Rows.name(row.source) || key}
    end
  end

  @doc "The keys of the rows of `field` in order, when they are stored without an id: by their places, until someone changes the list."
  def place_keys(%{field: name, form: %{source: %Changeset{changes: changes, data: data}}})
      when not is_map_key(changes, name) do
    rows = Map.get(data, name)
    if is_list(rows) and not Enum.all?(rows, &saved_key/1), do: by_place(rows), else: []
  end

  def place_keys(_field), do: []

  defp by_place(rows) do
    digest = Registers.digest(rows)
    for {_row, index} <- Enum.with_index(rows), do: Registers.position_key(digest, index)
  end

  @doc """
  The media record a row's changeset holds under `field`, nil when it isn't
  loaded. A row of an embed is no stored record, so Ecto has no empty value
  for a relation it was not given.
  """
  def held_record(%Changeset{changes: changes, data: data} = changeset, field) do
    if is_map_key(changes, field) or not match?(%Ecto.Association.NotLoaded{}, Map.get(data, field)),
      do: Changeset.get_field(changeset, field)
  end

  @number "_persistent_id"

  @doc "Whether a subform draws the rows of the input `input`, each under its number (`row_forms/1`)."
  def numbered?(%Subform{cardinality: :many, component: nil, style: style}), do: not match?({:transformer, _}, style)
  def numbered?(_input), do: false

  @doc """
  The forms of the rows in `field`, a list a subform draws. A row's number
  (`Form.Rows.number_rows/1`, `row_number/1`) is in the names of its inputs,
  wherever it is moved to. With its place there, each row after one that is
  added, moved or removed had other names, and was drawn again. The order is
  in the sort param, and the row's place is its `index`.

  A row that nothing but its place tells from the others (not `keyed?`,
  `Form.Rows.Grants.list?/2`) has that as its number.
  """
  def row_forms(field, keyed? \\ true)

  def row_forms(%Phoenix.HTML.FormField{field: field, form: form}, false),
    do: for({row, place} <- Enum.with_index(forms(form, field)), do: number_row(row, form, field, to_string(place)))

  def row_forms(%Phoenix.HTML.FormField{field: field, form: form}, true) do
    rows = forms(form, field)
    taken = for %{params: %{@number => number}} <- rows, into: MapSet.new(), do: number

    {rows, _} =
      Enum.map_reduce(rows, taken, fn row, taken ->
        number = row.params[@number] || free_number(MapSet.size(taken), taken)
        {number_row(row, form, field, number), MapSet.put(taken, number)}
      end)

    rows
  end

  defp forms(form, field), do: form.impl.to_form(form.source, form, field, Keyword.take(form.options, [:multipart]))

  defp number_row(row, form, field, number) do
    %{
      row
      | id: "#{form.id}_#{field}_#{number}",
        name: "#{form.name}[#{field}][#{number}]",
        options: Keyword.take(form.options, [:drawn]),
        params: Map.put(row.params, @number, number),
        hidden: [{@number, number} | row.hidden]
    }
  end

  @doc "The number of a row that `row_forms/1` gives."
  def row_number(%Phoenix.HTML.Form{params: %{@number => number}}), do: String.to_integer(number)

  defp free_number(number, taken) do
    name = Integer.to_string(number)
    if MapSet.member?(taken, name), do: free_number(number + 1, taken), else: name
  end

  @doc """
  The keys of the relation's rows, in the order the form renders them. For
  rows rendered without their own changeset (`inputs_for_poly`), look the key
  up by the row's index.
  """
  def row_keys(%Changeset{} = changeset, field_name),
    do: changeset |> current_entries(field_name) |> List.wrap() |> Enum.map(&row_key/1)

  @doc "What stays the same of each of those rows (`row_name/1`): a component drawn for one follows it by this."
  def row_names(%Changeset{} = changeset, field_name),
    do: changeset |> current_entries(field_name) |> List.wrap() |> Enum.map(&row_name/1)

  @doc """
  The key of the row `form` is, when `path` (the field's, from its form's
  name) runs through one; nil otherwise. An upload carries it with the path:
  the rows may be reordered before it is delivered, and a one-to-one row
  replaced.
  """
  def path_row_key(_form, []), do: nil
  def path_row_key(form, _path), do: row_key(form) || implicit_key(form)

  defp implicit_key(%Phoenix.HTML.Form{source: %Changeset{params: %{@implicit => key}}}), do: key
  defp implicit_key(_form), do: nil

  @doc """
  `row`, the form of a one-to-one `field`'s row. One that nobody has started
  has no key. It gets the one it will have, for `path_row_key/2`.
  """
  def name_implicit(%Phoenix.HTML.Form{source: %Changeset{} = source} = row, field) do
    key = if is_nil(row_key(row)), do: (Rows.base(field.form) || %{})[Registers.implicit([field.field])]
    if key, do: %{row | source: %{source | params: Map.put(source.params || %{}, @implicit, key)}}, else: row
  end

  def name_implicit(row, _field), do: row

  @doc """
  What a page says it shows of a list that the edit session has nothing of
  (`Rows.Grants.unlisted/1`): the stored rows it was drawn over, which rows
  there are, and whether its editor has changed them.
  """
  def shown_list(%Changeset{data: data, changes: changes} = changeset, field_name) do
    rows = for row <- changeset |> current_entries(field_name) |> List.wrap(), do: {primary_key(row), row_key(row)}
    "#{stored_list(data, field_name)}-#{:erlang.phash2(rows)}-#{is_map_key(changes, field_name)}"
  end

  @doc "The stored rows' part of `shown_list/2`."
  def stored_list(entry, field_name) do
    rows = Map.get(entry, field_name)
    rows = if Ecto.assoc_loaded?(rows), do: List.wrap(rows), else: []
    rows |> Enum.map(fn %schema{} = row -> Map.take(row, schema.__schema__(:fields)) end) |> :erlang.phash2()
  end

  defp primary_key(%Changeset{data: data}), do: primary_key(data)
  defp primary_key(%_{} = row), do: Ecto.primary_key(row)

  @doc "The name of the param that has it (`shown_list/2`)."
  def shown_list_param(field_name), do: "_shown_#{field_name}"

  @doc "Whether `key` is a new row's, which the row renders as its hidden `_key` input."
  def new_key?("new-" <> _), do: true
  def new_key?(_key), do: false

  @doc "A new row's key, to render as its hidden `_key` input; nil for a saved row."
  def new_row_key(%Phoenix.HTML.Form{source: %Changeset{data: data, params: params}}),
    do: if(saved_key(data), do: nil, else: new_key(params))

  def new_row_key(_form), do: nil

  defp saved_key(%{id: id}) when not is_nil(id), do: "id-#{id}"
  defp saved_key(_data), do: nil

  defp new_key(%{@key => key}) when is_binary(key) and key != "", do: key
  defp new_key(_params), do: nil

  def generate_row_key, do: "new-" <> Brando.Utils.generate_uid()

  @doc """
  A row to add: a changeset of `entry` (a struct or a changeset) with a key
  of its own. See `new_row/3` for a map of attributes.
  """
  def new_row(%Changeset{} = changeset),
    do: %{changeset | params: Map.put(changeset.params || %{}, @key, generate_row_key())}

  def new_row(%_{} = entry), do: entry |> Changeset.change() |> new_row()

  @doc """
  A row to add to the relation `field_name` of `changeset`. A map of
  attributes (a subform's `default %{…}`) becomes a changeset of the
  related schema first, as `put_assoc`/`put_embed` would make it, so it has
  somewhere to keep its key.
  """
  def new_row(%Changeset{} = changeset, field_name, %{} = attrs) when not is_struct(attrs) do
    changeset
    |> related(field_name)
    |> struct()
    |> Changeset.change(attrs)
    |> new_row()
  end

  def new_row(_changeset, _field_name, entry), do: new_row(entry)

  defp related(%Changeset{data: %module{}}, field_name) do
    %{related: related} = module.__schema__(:association, field_name) || module.__schema__(:embed, field_name)
    related
  end

  @doc "Removes the row with `key` from the subform field."
  def remove_subentry(socket, key), do: send_op(socket, {:delete, key})

  @doc "Puts the rows named by `keys` in that order."
  def sequenced_subform(socket, keys, opts \\ []),
    do: send_op(socket, {:reorder, Enum.map(keys, &to_string/1), Keyword.get(opts, :sequence, false)})

  @doc "Appends entries to the subform field, keeping pending sibling input."
  def append_subentries(socket, new_entries) do
    send_op(socket, {:append, Enum.map(List.wrap(new_entries), &new_row_for(socket, &1))})
  end

  @doc """
  Inserts an entry above the row with `key`, or at `index` when the row has
  no key, keeping pending sibling input.
  """
  def insert_subentry(socket, key, index, new_entry) do
    index = if is_binary(index), do: String.to_integer(index), else: index
    send_op(socket, {:insert, blank_to_nil(key), index, new_row_for(socket, new_entry)})
  end

  defp new_row_for(socket, entry),
    do: new_row(socket.assigns.field.form.source, socket.assigns.subform.name, entry)

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(key), do: key

  ## Changing the list
  #
  # A subform holds the form's changeset as it was when the form last rendered
  # it. Rebuilding the list from that copy and handing the whole changeset back
  # loses work: a second click on "Add entry" that arrives before the form has
  # re-rendered the subform builds on the same stale copy, and the second
  # result overwrites the first — one row is lost. So subforms send the form an
  # operation instead, and the form applies it to its own changeset, which is
  # always the latest (`BrandoAdmin.Components.Form`, `:update_entries`).
  #
  # Adds are cumulative: each one appends to whatever the list is by then.
  # Removals, replacements and reorders name rows by key, so they reach the
  # row the editor meant wherever it is by then; a row that is already gone (a
  # double click on ×) is left alone rather than another removed in its place.
  #
  # The form doesn't ask the browser to validate afterwards. It used to, for
  # adds: the browser answered with the form's fields as it showed them, and
  # when a second add was already on its way, that answer still had one row
  # fewer and the form, rebuilt from it, dropped the newest row again. The new
  # row is validated with the next change the editor makes, like any other.

  @typedoc "An operation on a relation's list of entries. Rows are named by `row_key/1`."
  @type op ::
          {:append, [term()]}
          | {:insert, String.t() | nil, non_neg_integer(), term()}
          | {:replace, String.t(), term()}
          | {:delete, String.t()}
          | {:reorder, [String.t()], boolean()}
          | {:update, ([term()] -> [term()])}

  @doc """
  Applies `op` to `entries`, the relation's current entries. Returns the new
  list, or `:stale` when the row it names is not there any more. A
  one-to-one relation's entry is a single row.
  """
  @spec apply_op([term()] | Changeset.t(), op()) :: [term()] | Changeset.t() | :stale
  def apply_op(%Changeset{} = entry, {:replace, key, new_entry}),
    do: if(row_key(entry) == key, do: new_entry, else: :stale)

  def apply_op(%Changeset{}, _op), do: :stale

  def apply_op(entries, {:append, new_entries}), do: entries ++ List.wrap(new_entries)

  # Above the named row; without one, at the position, past the end appending
  def apply_op(entries, {:insert, key, index, entry}) do
    at = (key && find_row(entries, key)) || min(index, length(entries))
    List.insert_at(entries, at, entry)
  end

  def apply_op(entries, {:replace, key, entry}),
    do: with_row(entries, key, &List.replace_at(entries, &1, entry))

  def apply_op(entries, {:delete, key}), do: with_row(entries, key, &List.delete_at(entries, &1))

  # Named rows in the given order; a row the browser didn't name (added since)
  # keeps its place after them, and a name that matches nothing is skipped.
  def apply_op(entries, {:reorder, keys, sequence?}) do
    by_key = Map.new(entries, &{row_key(&1), &1})
    named = keys |> Enum.map(&Map.get(by_key, &1)) |> Enum.reject(&is_nil/1)

    if named == [] do
      :stale
    else
      (named ++ Enum.reject(entries, &(&1 in named)))
      |> Enum.with_index()
      |> Enum.map(fn
        {entry, idx} when sequence? -> Changeset.change(entry, %{sequence: idx})
        {entry, _idx} -> entry
      end)
    end
  end

  def apply_op(entries, {:update, fun}) when is_function(fun, 1), do: fun.(entries)
  def apply_op(_entries, _op), do: :stale

  defp find_row(_entries, nil), do: nil
  defp find_row(entries, key), do: Enum.find_index(entries, &(row_key(&1) == key))

  defp with_row(entries, key, fun) do
    case find_row(entries, key) do
      nil -> :stale
      index -> fun.(index)
    end
  end

  @doc """
  Whether a click in a picker makes a choice, or takes it back. The browser says
  it (`"pick"`), by what it showed: another editor can have made the same
  choice since, and then the click changes nothing. One that doesn't say is the
  opposite of what is there.
  """
  def pick?(%{"pick" => pick}, _picked?), do: pick in [true, "true"]
  def pick?(_params, picked?), do: not picked?

  @doc """
  Sends `ops` on the rows of `field`, an input's own list, to the form that has
  them (`BrandoAdmin.Components.Form.EntryRows.edit/3`). In a subform's row
  they go by way of the subform, which knows whose row it is. A transformer
  tells its card's inputs themselves (`row`).
  """
  def edit_list(%{assigns: %{field: field, row: {fields, key}, form_id: form_id}}, ops) when is_binary(form_id),
    do: send_edits(form_id, {fields, key, field.field}, ops)

  def edit_list(%{assigns: %{field: field, subform_id: subform_id}}, ops) when not is_nil(subform_id),
    do:
      Phoenix.LiveView.send_update(BrandoAdmin.Components.Form.Subform,
        id: subform_id,
        action: :edit_rows,
        field: field,
        ops: ops
      )

  def edit_list(%{assigns: %{field: field}}, ops), do: edit_rows(field.form.source.data.__struct__, field.field, ops)

  @doc "The same for the list `field`, or `{field, key, nested}`, of an entry of `schema`."
  def edit_rows(schema, field, ops), do: send_edits("#{schema.__naming__().singular}_form", field, ops)

  defp send_edits(form_id, field, ops),
    do: Phoenix.LiveView.send_update(BrandoAdmin.Components.Form, id: form_id, action: :edit_rows, field: field, ops: ops)

  @doc """
  Sends `op` for the subform's relation to the form that owns the changeset.
  `socket` is the subform component's; the relation is its `subform.name`
  unless `field:` names another.
  """
  def send_op(socket, op, opts \\ []) do
    field_name = Keyword.get_lazy(opts, :field, fn -> socket.assigns.subform.name end)
    module = socket.assigns.field.form.source.data.__struct__

    Phoenix.LiveView.send_update(BrandoAdmin.Components.Form,
      id: "#{module.__naming__().singular}_form",
      action: :update_entries,
      field: field_name,
      op: op,
      # What the form showed when it drew this subform's copy of its rows
      base: Rows.base(socket.assigns.field.form)
    )

    {:noreply, socket}
  end
end
