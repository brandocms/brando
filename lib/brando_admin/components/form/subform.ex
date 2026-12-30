defmodule BrandoAdmin.Components.Form.Subform do
  use BrandoAdmin, :live_component
  # use Phoenix.HTML

  alias Brando.Blueprint.Relations
  alias BrandoAdmin.Components.Form.Input
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias BrandoAdmin.Components.Form.Primitives
  alias BrandoAdmin.Components.Form.Rows.Grants
  alias BrandoAdmin.Components.Form.Subform
  alias Ecto.Changeset

  use Gettext, backend: Brando.Gettext

  # prop subform, :any
  # prop form, :any
  # prop blueprint, :any
  # prop current_user, :map
  # prop label, :string
  # prop instructions, :string
  # prop placeholder, :string
  # prop read_generation, :integer — the form's (`Fieldset`): a change draws
  #   the rows again, so their inputs that keep read decisions decide anew

  # A picker in a row changed the row's own list
  def update(%{action: :edit_rows, field: field, ops: ops}, socket) do
    %{field: %{form: form}, subform: %{name: name}} = socket.assigns
    list = {name, SubformHelpers.path_row_key(field.form, [name]), field.field}
    SubformHelpers.edit_rows(form.source.data.__struct__, list, ops)
    {:ok, socket}
  end

  # A custom row input can also send a complete row changeset.
  def update(%{action: :update_changeset, key: key, updated_changeset: updated_changeset}, socket) do
    {:noreply, socket} = SubformHelpers.send_op(socket, {:replace, key, updated_changeset})
    {:ok, socket}
  end

  def update(%{relayed: {event, params}}, socket) do
    {:noreply, socket} = handle_event(event, params, socket)
    {:ok, socket}
  end

  # An edit (`send_edit/3`). The answer to a later event can have drawn the
  # form again by the time it comes.
  def update(%{edited: field, same_rows?: same?}, %{assigns: %{field: %{form: drawn}}} = socket) do
    if drawn.options[:drawn] == field.form.options[:drawn] do
      socket = socket |> assign(:field, field) |> assign_heading()
      # Drawn again with a new heading, the list gives each row its form anew
      {:ok, if(same? and not changed?(socket, :heading), do: socket, else: assign_rows(socket))}
    else
      {:ok, socket}
    end
  end

  def update(assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> assign_heading()
      |> prepare_subform_component()
      |> assign_new(:open_entries, fn -> %{} end)
      |> assign_new(:read_generation, fn -> nil end)
      |> assign_relation()
      |> assign_rows()
      |> assign(:path, List.wrap(assigns.subform.name))
      |> assign_table()
      |> assign_new(:parent_form_id, fn ->
        parent_schema = assigns.field.form.data.__struct__
        "#{parent_schema.__naming__().singular}_form"
      end)

    {:ok, socket}
  end

  @doc """
  Sends an edit to the list `id`, which showed `before` and now `field`. Each
  row it changed gets it itself, and is patched alone. The list is drawn again
  only when it has other rows, or another order.
  """
  def send_edit(id, before, field) do
    keyed? = Grants.list?(field.form.data.__struct__, field.field)
    drawn = SubformHelpers.row_forms(before, keyed?)
    rows = SubformHelpers.row_forms(field, keyed?)
    numbers = &Enum.map(&1, fn row -> SubformHelpers.row_number(row) end)
    same? = numbers.(drawn) == numbers.(rows) and (keyed? or shown(before) == shown(field))
    send_update(__MODULE__, id: id, edited: field, same_rows?: same?)

    if same? do
      for {old, row} <- Enum.zip(drawn, rows), old != row, do: send_update(Subform.Row, id: row_id(id, row), row: row)
    end

    :ok
  end

  defp row_id(id, row), do: "#{id}-row-#{SubformHelpers.row_number(row)}"
  defp shown(%{form: form, field: name}), do: SubformHelpers.shown_list(form.source, name)

  # Transformer rendering has been moved to BrandoAdmin.Components.Form.Transformer

  # inline
  def render(%{subform: %{cardinality: :one}} = assigns) do
    ~H"""
    <fieldset>
      <Primitives.field_base
        field={@field}
        label={@label}
        instructions={@instructions}
        class="subform"
        meta_top
      >
        <.inputs_for :let={sub_form} field={@field} skip_hidden>
          <div class="subform-entry">
            <Input.input type={:hidden} field={sub_form[:id]} />
            <Input.input type={:hidden} field={sub_form[:_persistent_id]} value={sub_form.index} />
            <Subform.Field.list
              inputs={@subform.sub_fields}
              cardinality={:one}
              sub_form={SubformHelpers.name_implicit(sub_form, @field)}
              label={@label}
              instructions={@instructions}
              placeholder={@placeholder}
              path={@path}
              parent_form_id={@parent_form_id}
              subform_id={@id}
              current_user={@current_user}
              read_generation={@read_generation}
            />
          </div>
        </.inputs_for>
      </Primitives.field_base>
    </fieldset>
    """
  end

  # Nothing here reads the field, which each edit changes, or the browser
  # would have to go through the list for an edit in one row.
  def render(assigns) do
    ~H"""
    <fieldset>
      <Primitives.field_base
        field={@heading}
        label={@label}
        instructions={@instructions}
        class={["subform", @table? && "subform--table", @listing? && "subform--listing"]}
        meta_top
      >
        <%!-- An inline subform is a table: one line per entry under one row of
              column headings, so every row reads the same. The headings are a
              header group beside the sortable rows, which keeps them out of
              the rows' sibling order. --%>
        <%!-- A listing is one bordered list too: a row per entry, its fields
              opening under it, and the same footer. --%>
        <div
          id={"#{@heading.id}-table"}
          class={[@table? && "subform-table-frame", @listing? && "subform-list-frame"]}
          phx-hook="Brando.TableRows"
        >
          <div class={@table? && "subform-table-scroll"}>
            <div class={@table? && "subform-table"}>
              <div :if={@table? && !@empty_subform_fields} class="subform-table-head" aria-hidden="true">
                <div class="subform-table-row">
                  <span class="subform-tools"></span>
                  <span :for={column <- @columns} class="brando-input" data-component={column.component}>
                    {column.label}
                  </span>
                  <span class="subform-row-end"></span>
                </div>
              </div>
              <div
                id={"#{@heading.id}-sortable"}
                class={@table? && "subform-table-body"}
                data-embeds={@embeds?}
                phx-hook={@sortable? && "Brando.SortableEmbeds"}
                data-sortable-handle=".subform-handle"
                data-sortable-id={"#{@heading.name}-sortable"}
                data-sortable-selector=".subform-entry"
              >
                <.empty_subform :if={@empty_subform_fields} field={@heading} />
                <.live_component
                  :for={row <- @rows}
                  :key={SubformHelpers.row_number(row)}
                  module={Subform.Row}
                  id={row_id(@id, row)}
                  row={row}
                  place_key={Enum.at(@place_keys, row.index)}
                  subform={@subform}
                  subform_id={@id}
                  keyed?={@keyed?}
                  target={@myself}
                  open_entries={Map.take(@open_entries, [to_string(SubformHelpers.row_number(row))])}
                  sort_name={"#{@heading.form.name}[#{@sort_param}][]"}
                  drop_name={@removable? && "#{@heading.form.name}[#{@drop_param}][]"}
                  sortable?={@sequenced? and @sortable?}
                  path={@path}
                  parent_form_id={@parent_form_id}
                  current_user={@current_user}
                  read_generation={@read_generation}
                />
                <input type="hidden" name={"#{@heading.form.name}[#{@drop_param}][]"} />
                <input
                  :if={@shown}
                  type="hidden"
                  name={"#{@heading.form.name}[#{SubformHelpers.shown_list_param(@subform.name)}]"}
                  value={@shown}
                />
              </div>
            </div>
          </div>
          <div :if={@table? or @listing?} class={(@table? && "subform-table-foot") || "subform-list-foot"}>
            <.subentry_add :if={@subform.add_entry} on_click={JS.push("add_subentry", target: @myself)} />
            <span :if={!@empty_subform_fields} class="subform-table-count">
              {ngettext(
                "1 entry",
                "%{count} entries",
                length(@rows)
              )}
            </span>
          </div>
        </div>
        <.subentry_add
          :if={!@table? and !@listing? and @subform.add_entry}
          on_click={JS.push("add_subentry", target: @myself)}
        />
      </Primitives.field_base>
    </fieldset>
    """
  end

  attr :row, Phoenix.HTML.Form, required: true

  @doc """
  What tells the form which row the inputs beside these are in: its id,
  LiveView's number for it, and the key of one that has no id. For
  `inputs_for` with `skip_hidden`.

  A new row gets its id with its first save, someone else's perhaps, while an
  editor types in it. The id then takes the key's place in one comprehension,
  so the elements after these stay where they are and keep the focus.
  """
  def row_inputs(assigns) do
    ~H"""
    <.identity_inputs row={@row.name} inputs={identity(@row)} />
    """
  end

  def identity_inputs(assigns) do
    ~H"""
    <input :for={{name, value} <- @inputs} type="hidden" name={"#{@row}[#{name}]"} value={value} />
    """
  end

  def identity(row) do
    case SubformHelpers.new_row_key(row) do
      nil -> row.hidden
      key -> row.hidden ++ [_key: key]
    end
  end

  def subentry_add(assigns) do
    ~H"""
    <button type="button" class="btn add-entry-button" phx-click={@on_click}>
      <.icon name="list-plus" />
      {gettext("Add entry")}
    </button>
    """
  end

  # Sits on the line above its row, and adds an entry there
  def subentry_insert(assigns) do
    ~H"""
    <button type="button" class="subform-insert" phx-click={@on_click} aria-label={gettext("Insert entry")}>
      <.icon name="plus" />
    </button>
    """
  end

  def sort_by_filename(assigns) do
    ~H"""
    <button type="button" class="btn add-entry-button" phx-click={@on_click}>
      <.icon name="arrow-down-a-z" />
      {gettext("Sort by filename")}
    </button>
    """
  end

  def subentry_sequence(assigns) do
    ~H"""
    <button type="button" class="subform-handle" aria-label={gettext("Reorder entry")}>
      <.icon name="arrow-up-down" />
    </button>
    """
  end

  def subentry_edit(assigns) do
    ~H"""
    <button
      class="subform-edit"
      type="button"
      phx-click={@on_click}
      aria-label={if @open, do: gettext("Close entry"), else: gettext("Edit entry")}
    >
      <.icon :if={!@open} name="square-pen" />
      <.icon :if={@open} name="circle-x" />
    </button>
    """
  end

  attr :name, :string, required: true
  attr :index, :integer, required: true

  def subentry_remove(assigns) do
    ~H"""
    <button
      name={@name}
      type="button"
      value={@index}
      phx-click={JS.dispatch("change")}
      class="subform-delete"
      aria-label={gettext("Remove entry")}
    >
      <.icon name="x" />
    </button>
    """
  end

  attr :field, Phoenix.HTML.FormField

  def empty_subform(assigns) do
    ~H"""
    <input type="hidden" name={@field.name} value="" />
    <div class="subform-empty">&rarr; {gettext("No associated entries")}</div>
    """
  end

  def handle_event("focus", _, socket) do
    {:noreply, socket}
  end

  def handle_event("blur", _, socket) do
    {:noreply, socket}
  end

  def handle_event("reposition", _, socket) do
    {:noreply, socket}
  end

  def handle_event("edit_subentry", %{"index" => index, "open" => open}, socket) when is_boolean(open) do
    {:noreply, socket |> update(:open_entries, &Map.put(&1, to_string(index), open)) |> assign_rows()}
  end

  # Adds, removals and reorders go to the form as operations on its latest
  # changeset (`SubformHelpers.send_op/3`): building them here, on the copy
  # this component last rendered with, lost a row when "Add entry" was
  # clicked twice before the form re-rendered it.
  def handle_event("add_subentry", _, socket) do
    SubformHelpers.append_subentries(socket, new_entry(socket))
  end

  def handle_event("insert_subentry", %{"index" => number} = params, socket) do
    rows = socket.assigns.rows
    place = Enum.find_index(rows, &(SubformHelpers.row_number(&1) == number)) || length(rows)
    SubformHelpers.insert_subentry(socket, params["key"], place, new_entry(socket))
  end

  def handle_event("remove_subentry", %{"key" => key}, socket) do
    SubformHelpers.remove_subentry(socket, key)
  end

  def handle_event("force_validate", _, socket) do
    {:noreply, push_event(socket, "b:validate", %{})}
  end

  def handle_event("sequenced_subform", %{"ids" => keys} = event_params, socket) do
    SubformHelpers.sequenced_subform(socket, keys, sequence: !event_params["embeds"])
  end

  defp assign_rows(%{assigns: %{subform: %{cardinality: :one}}} = socket), do: socket

  defp assign_rows(%{assigns: %{field: field, keyed?: keyed?}} = socket) do
    rows = SubformHelpers.row_forms(field, keyed?)

    assign(socket,
      rows: rows,
      shown: if(not keyed?, do: shown(field)),
      place_keys: SubformHelpers.place_keys(field),
      empty_subform_fields: rows == []
    )
  end

  # The list's field for what is drawn around the rows, kept while that is the
  # same.
  defp assign_heading(%{assigns: %{field: field}} = socket) do
    shown = {field.id, field.name, field.errors, used_input?(field)}

    if socket.assigns[:shown_heading] == shown,
      do: socket,
      else: assign(socket, heading: field, shown_heading: shown)
  end

  # How the relation is sequenced, whether it embeds, whether the form knows its
  # rows by key, and the names of its sort and drop params
  defp assign_relation(%{assigns: %{subform: %{name: name}, field: field}} = socket) do
    relation = fn -> Relations.__relation__(field.form.data.__struct__, name) end

    socket
    |> assign_new(:keyed?, fn -> Grants.list?(field.form.data.__struct__, name) end)
    |> assign_new(:sequenced?, fn -> sequenced?(relation.()) end)
    |> assign_new(:embeds?, fn -> match?(%Relations.Relation{type: :embeds_many}, relation.()) end)
    |> assign_new(:sort_param, fn -> relation_param(relation.(), :sort_param, :"sort_#{name}_ids") end)
    |> assign_new(:drop_param, fn -> relation_param(relation.(), :drop_param, :"drop_#{name}_ids") end)
    |> assign_new(:sortable?, fn -> control?(relation.(), :sort_param) end)
    |> assign_new(:removable?, fn -> control?(relation.(), :drop_param) end)
  end

  # A reorder or a removal reaches the cast of an `embeds_many` or a
  # `has_many, cast: true` only through the relation's `sort_param` or
  # `drop_param`: without it the change is cast away, so the control is not
  # drawn (the form warns when it compiles, `Brando.Blueprint.Forms.Verifier`)
  defp control?(%Relations.Relation{type: :embeds_many, opts: opts}, option), do: Map.has_key?(opts, option)

  defp control?(%Relations.Relation{type: :has_many, opts: %{cast: true} = opts}, option),
    do: Map.has_key?(opts, option)

  defp control?(_relation, _option), do: true

  # Entries can be reordered when they are embedded, or when the related
  # schema has the :sequenced trait
  defp sequenced?(%Relations.Relation{type: :has_many, opts: %{module: module}}),
    do: module.has_trait(Brando.Trait.Sequenced)

  defp sequenced?(%Relations.Relation{type: :embeds_many}), do: true
  defp sequenced?(_relation), do: false

  defp relation_param(%Relations.Relation{opts: opts}, key, default), do: Map.get(opts, key, default)
  defp relation_param(_relation, _key, default), do: default

  defp assign_table(%{assigns: %{subform: subform, field: field}} = socket) do
    socket
    |> assign_new(:table?, fn -> subform.style == :inline and subform.cardinality == :many end)
    |> assign_new(:listing?, fn -> subform.style == :listing and subform.cardinality == :many end)
    |> assign_new(:columns, fn -> table_columns(subform, field) end)
  end

  defp new_entry(socket) do
    entry = Changeset.apply_changes(socket.assigns.field.form.source)

    case socket.assigns.subform.default do
      fun when is_function(fun) -> fun.(entry, nil)
      struct -> struct
    end
  end

  # One heading per visible column, labelled as its cells' own labels are
  defp table_columns(%{style: :inline, cardinality: :many} = subform, field) do
    schema = related_schema(field.form.data.__struct__, subform.name)

    subform.sub_fields
    |> Enum.reject(&(&1.type == :hidden))
    |> Enum.map(fn input ->
      %{
        component: Primitives.data_component(input.type),
        label: BrandoAdmin.Utils.g(schema, input.opts[:label]) || Brando.Utils.humanize(to_string(input.name))
      }
    end)
  end

  defp table_columns(_subform, _field), do: []

  defp related_schema(parent_schema, name) do
    case Relations.__relation__(parent_schema, name) do
      %Relations.Relation{opts: %{module: module}} when is_atom(module) -> module
      _ -> parent_schema
    end
  end

  # LiveView's persistent form key follows the row through reordering. DOM IDs
  # still come from the nested form, including for entries without a database ID.
  def entry_open?(form, open_entries) do
    key = to_string(form[:_persistent_id].value)
    has_errors? = form.source.action not in [nil, :ignore] && !form.source.valid?
    has_errors? || Map.get(open_entries, key, is_nil(Map.get(form.data, :id)))
  end
end
