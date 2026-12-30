defmodule BrandoAdmin.Components.Form.Subform.Row do
  @moduledoc false
  # A row of a subform's list. An edit in it is a patch of this component
  # alone: the browser doesn't go through the list, or through what the list
  # is in, for it.
  use BrandoAdmin, :live_component
  use Gettext, backend: Brando.Gettext

  alias BrandoAdmin.Components.Form.FieldState
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias BrandoAdmin.Components.Form.Subform
  alias Ecto.Changeset

  # prop row, :form — `SubformHelpers.row_forms/1`
  # prop place_key, :string — the key of one that is stored without an id
  #   (`SubformHelpers.place_keys/1`), nil for any other
  # prop subform, :any
  # prop subform_id, :string
  # prop keyed?, :boolean — whether the form knows the rows by key (`Rows.Grants.list?/2`)
  # prop target, :any — the subform, which adds and opens rows
  # prop open_entries, :map — whether its editor opened or closed the row
  # prop sort_name, :string
  # prop drop_name, :string — nil where rows can't be removed
  # prop sortable?, :boolean
  # prop path, :list
  # prop parent_form_id, :string
  # prop current_user, :map
  # prop read_generation, :integer

  def update(%{subform: %{style: style}} = assigns, socket),
    do: {:ok, socket |> assign(assigns) |> assign(table?: style == :inline, listing?: style == :listing) |> draw()}

  # An edit (`Subform.send_edit/3`). The answer to a later event can have
  # drawn the form again by the time it comes.
  def update(%{row: row}, %{assigns: %{row: drawn}} = socket),
    do: {:ok, if(drawn.options == row.options, do: socket |> assign(:row, row) |> draw(), else: socket)}

  # What a hook in the row sends the component around it is for the subform
  def handle_event(event, params, socket) do
    send_update(Subform, id: socket.assigns.subform_id, relayed: {event, params})
    {:noreply, socket}
  end

  defp draw(socket), do: assign(socket, :drawn, drawn(socket.assigns))

  # Each change to the entry makes the form of every row anew. What the row
  # shows is compared instead, as `FieldState` does for an input.
  defp drawn(%{row: row, subform: subform, listing?: listing?, open_entries: open_entries} = assigns) do
    %{
      number: SubformHelpers.row_number(row),
      key: SubformHelpers.row_key(row),
      # What the page tells the row by (`SubformHelpers.row_attrs/2`)
      page_key: SubformHelpers.row_key(row) || assigns[:place_key],
      name: SubformHelpers.row_name(row) || assigns[:place_key],
      identity: Subform.identity(row),
      open?: not listing? or Subform.entry_open?(row, open_entries),
      summary: listing? && Changeset.apply_changes(row.source),
      cells: FieldState.inputs(row, subform.sub_fields, content(row))
    }
  end

  # What an input that reads the whole row can show of it: not what tells the
  # form which row it is, nor its place among the others, which `FieldState` has
  # for one of the site's own.
  defp content(%{source: %{changes: changes}, params: params} = row),
    do: {row.data, Map.delete(changes, :sequence), row.errors, Map.drop(params, ~w(id _key _persistent_id _row_name))}

  def render(assigns) do
    # The inputs are drawn again by what they show, and then with this form
    assigns = Map.put(assigns, :form, assigns.row)

    ~H"""
    <%!-- A page leaves a row that has its key here out of an event for
          another input. The form has the rows of a list it doesn't know from
          the page alone. --%>
    <%!-- The row's hidden inputs (its id, LiveView's _persistent_id) go inside
          the row, not beside it: beside it, after a removal, one would be left
          over and sent as an extra, empty row (#3157). --%>
    <div
      id={"#{@row.id}-entry"}
      data-row-key={@keyed? && @drawn.page_key}
      data-row-name={@keyed? && @drawn.name}
      class={["subform-entry", @table? && "inline", @listing? && "summary-entry"]}
    >
      <Subform.identity_inputs row={@row.name} inputs={@drawn.identity} />
      <input type="hidden" name={@sort_name} value={@drawn.number} data-sort-input />
      <div class="subform-tools">
        <Subform.subentry_insert
          :if={@table? && @subform.add_entry}
          on_click={JS.push("insert_subentry", value: %{index: @drawn.number, key: @drawn.key}, target: @target)}
        />
        <Subform.subentry_sequence :if={@sortable?} />
        <Subform.subentry_remove :if={@drop_name && !@table? && !@listing?} name={@drop_name} index={@drawn.number} />
      </div>

      <div :if={@listing?} class="subform-summary">
        <div class="subform-summary-content">
          {Phoenix.LiveView.TagEngine.component(
            @subform.listing,
            [entry: @drawn.summary],
            {__ENV__.module, __ENV__.function, __ENV__.file, __ENV__.line}
          )}
        </div>
        <button
          type="button"
          class="subform-summary-edit"
          aria-expanded={to_string(@drawn.open?)}
          aria-controls={"#{@row.id}-fields"}
          phx-click={JS.push("edit_subentry", value: %{index: @drawn.number, open: !@drawn.open?}, target: @target)}
        >
          <.icon name={if @drawn.open?, do: "chevron-up", else: "square-pen"} />
          {if @drawn.open?, do: gettext("Done"), else: gettext("Edit")}
        </button>
        <Subform.subentry_remove :if={@drop_name} name={@drop_name} index={@drawn.number} />
      </div>
      <.fields
        id={"#{@row.id}-fields"}
        open?={@drawn.open?}
        cells={@drawn.cells}
        form={@form}
        table?={@table?}
        path={@path ++ [@drawn.number]}
        parent_form_id={@parent_form_id}
        subform_id={@subform_id}
        current_user={@current_user}
        read_generation={@read_generation}
      />
      <div :if={@table?} class="subform-row-end">
        <Subform.subentry_remove :if={@drop_name} name={@drop_name} index={@drawn.number} />
      </div>
    </div>
    """
  end

  # LiveView leaves out what is in a function component that is the same. The
  # list is patched as a whole when a row is added or moved, and visits every
  # element of a component in it.
  defp fields(assigns) do
    ~H"""
    <div id={@id} class="subform-fields" hidden={!@open?}>
      <Subform.Field.list
        cells={@cells}
        cardinality={:many}
        table={@table?}
        sub_form={@form}
        path={@path}
        parent_form_id={@parent_form_id}
        subform_id={@subform_id}
        current_user={@current_user}
        read_generation={@read_generation}
      />
    </div>
    """
  end
end
