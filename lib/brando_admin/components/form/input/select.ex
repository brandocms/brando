defmodule BrandoAdmin.Components.Form.Input.Select do
  use BrandoAdmin, :live_component
  use Gettext, backend: Brando.Gettext
  import BrandoAdmin.Components.Content.List.Row, only: [status_circle: 1]

  alias Brando.Exception.BlueprintError
  alias BrandoAdmin.Components.Content
  alias BrandoAdmin.Components.Form.FieldState
  alias BrandoAdmin.Components.Form.Input
  alias BrandoAdmin.Components.Form.Input.CreateEntry
  alias BrandoAdmin.Components.Form.Input.Options
  alias BrandoAdmin.Components.Form.Primitives

  # prop form, :form
  # prop field, :atom
  # prop label, :string
  # prop placeholder, :string
  # prop instructions, :string
  # prop opts, :list, default: []
  # prop current_user, :map
  # prop uploads, :map

  # data class, :string
  # data monospace, :boolean
  # data disabled, :boolean
  # data debounce, :integer
  # data compact, :boolean

  # data show_filter, :boolean
  # data resetable, :boolean
  # data open, :boolean
  # data narrow, :boolean
  # data selected_option, :any
  # data input_options, :list
  # data select_label, :string
  # data select_form, :form
  # data select_changeset, :any
  # data creating, :boolean
  # data created_option, :any
  # data filter_string, :string
  # data modal_id, :string

  # slot default

  use Gettext, backend: Brando.Gettext

  def render(assigns) do
    ~H"""
    <div>
      <Primitives.field_base
        field={@display_field}
        label={@label}
        instructions={@instructions}
        class={@class}
        compact={@compact}
        locked={@locked}
      >
        <:value>{if @selected_option, do: Options.label_text(@select_label), else: gettext("No selection")}</:value>
        <Input.input type={:hidden} field={@display_field} value={@selected_option} publish={@publish} />
        <Input.input
          :if={@origin_field}
          type={:hidden}
          field={@origin_field}
          value={@selected_origin}
          publish={@publish}
        />
        <div class="multiselect" data-select-input={@field.id} data-select-origin={@origin_field && @origin_field.id}>
          <div>
            <span class="select-label" data-select-preview={is_nil(@inner_block) && "true"}>
              <%= if @inner_block do %>
                {render_slot(@inner_block)}
              <% else %>
                <%= if @selected_option do %>
                  {@select_label}
                <% else %>
                  {gettext("No selection")}
                <% end %>
              <% end %>
            </span>
          </div>
          <button
            :if={!@inline}
            type="button"
            class="button-edit"
            phx-click={JS.push("toggle_modal", target: @myself) |> show_modal("##{@modal_id}")}
          >
            <%= if @open do %>
              {gettext("Close")}
            <% else %>
              {gettext("Select")}
            <% end %>
          </button>
          <button
            :if={@inline}
            type="button"
            class="button-edit"
            phx-click={JS.push("toggle_inline_options", target: @myself)}
          >
            <%= if @open do %>
              {gettext("Close")}
            <% else %>
              {gettext("Select")}
            <% end %>
          </button>
          <div :if={@open && @inline} class="inline-options">
            <button
              :if={@select_form}
              type="button"
              class="menu-item inline-options-create"
              phx-click={JS.push("show_form", target: @myself) |> show_modal("##{@create_modal_id}")}
            >
              <.icon name="plus" />
              {gettext("Create %{singular}", singular: @singular_label)}
            </button>
            <span :if={@select_form} class="menu-separator" role="separator"></span>
            <button
              :for={opt <- @input_options}
              type="button"
              class="menu-item options-option"
              data-label={filter_label(opt)}
              data-select-label={option_label_html(opt)}
              value={extract_value(opt)}
              phx-value-origin={extract_origin(opt)}
              phx-click={
                JS.add_class("option-selected")
                |> JS.dispatch("b:select-option")
                |> JS.push("select_option", target: @myself)
                |> JS.push("toggle_inline_options", target: @myself)
              }
            >
              <.get_label opt={opt} />
            </button>
          </div>
          <Content.modal
            :if={!@inline}
            id={@modal_id}
            title={gettext("Select option")}
            narrow={@narrow}
            close={JS.push("close_modal", target: @myself) |> hide_modal("##{@modal_id}")}
          >
            <:header>
              <button
                :if={@select_form}
                class="btn header-button"
                type="button"
                phx-click={JS.push("show_form", target: @myself) |> show_modal("##{@create_modal_id}")}
              >
                <.icon name="plus" />
                {gettext("Create %{singular}", singular: @singular_label)}
              </button>
            </:header>
            <%= if @open do %>
              <div class="select-modal">
                <%= if @show_filter && !Enum.empty?(@input_options) do %>
                  <div
                    id={"#{@field.id}-select-modal-filter"}
                    class="select-filter"
                    phx-hook="Brando.SelectFilter"
                    data-filter-target={"##{@field.id}-options"}
                  >
                    <div class="field-wrapper">
                      <div class="label-wrapper">
                        <label for={"#{@field.id}-select-modal-search"} class="control-label">
                          <span>{gettext("Filter options")}</span>
                        </label>
                      </div>
                      <div class="field-base">
                        <div class="filter-input-wrapper">
                          <.icon name="search" class="filter-icon" />
                          <input
                            class="text"
                            id={"#{@field.id}-select-modal-search"}
                            name="select-modal-search"
                            type="text"
                            value={@filter_string}
                            placeholder={gettext("Filter options…")}
                            autocomplete="off"
                          />
                          <button type="button" class="filter-clear" aria-label={gettext("Clear filter")} tabindex="-1">
                            <.icon name="x" />
                          </button>
                        </div>
                      </div>
                    </div>
                  </div>
                <% end %>

                <div id={"#{@field.id}-options"} class="options">
                  <h2 class="titlecase">{gettext("Available options")}</h2>
                  <%= if Enum.empty?(@input_options) do %>
                    {gettext("No options found")}
                  <% end %>
                  <div class="no-results">{gettext("No matching options")}</div>
                  <%!-- NOTE: no :key here — LV 1.2 keyed :for does not re-render an
                  existing item when only @selected_option changes (footer "Reset value"
                  pushes select_option while the modal stays open). --%>
                  <button
                    :for={opt <- @input_options}
                    type="button"
                    class={[
                      "options-option",
                      option_selected?(opt, @selected_option, @selected_origin) && "option-selected"
                    ]}
                    data-label={filter_label(opt)}
                    data-select-label={option_label_html(opt)}
                    value={extract_value(opt)}
                    phx-value-origin={extract_origin(opt)}
                    phx-click={
                      JS.add_class("option-selected")
                      |> JS.dispatch("b:select-option")
                      |> JS.push("select_option", target: @myself)
                      |> JS.push("close_modal", target: @myself)
                      |> hide_modal("##{@modal_id}")
                    }
                  >
                    <.get_label opt={opt} />
                  </button>
                </div>

                <%= if @allow_custom do %>
                  <div class="custom-value-section">
                    <h2 class="titlecase">{gettext("Custom value")}</h2>
                    <div class="field-wrapper">
                      <div class="field-base">
                        <input
                          class="text"
                          type="text"
                          name="custom_value"
                          value={@custom_input_value}
                          phx-keyup={JS.push("update_custom_value", target: @myself)}
                          placeholder={gettext("Enter custom value...")}
                        />
                      </div>
                    </div>
                    <button
                      type="button"
                      class="btn"
                      phx-click={
                        JS.push("select_custom_value", target: @myself)
                        |> JS.push("close_modal", target: @myself)
                        |> hide_modal("##{@modal_id}")
                      }
                    >
                      {gettext("Use custom value")}
                    </button>
                  </div>
                <% end %>
              </div>
            <% end %>
            <:footer>
              <div class="button-group">
                <button
                  :if={@resetable}
                  type="button"
                  class="btn btn--quiet btn--sm"
                  value={nil}
                  phx-click={JS.push("select_option", target: @myself)}
                >
                  {gettext("Reset value")}
                </button>
                <button
                  type="button"
                  class="btn btn--sm btn--primary"
                  phx-click={JS.push("close_modal", target: @myself) |> hide_modal("##{@modal_id}")}
                >
                  OK
                </button>
              </div>
            </:footer>
          </Content.modal>
          <%!-- What the Create dialog made, chosen as a click on an option
                is (`b:select-option`, pushed by `save_new_entry`) --%>
          <button
            :if={@created_option}
            id={"#{@field.id}-created-option"}
            type="button"
            hidden
            value={extract_value(@created_option)}
            phx-value-origin={extract_origin(@created_option)}
            data-select-label={option_label_html(@created_option)}
            data-js-select={JS.dispatch("b:select-option")}
          />
        </div>

        <.portal :if={@select_form} id={"create-#{@field.id}-portal"} target="body">
          <CreateEntry.modal
            id={@create_modal_id}
            title={gettext("Create %{singular}", singular: @singular_label)}
            form={@select_form}
            changeset={@select_changeset}
            form_key={@create_form_key}
            current_user={@current_user}
            target={@myself}
            close={JS.push("hide_form", target: @myself) |> hide_modal("##{@create_modal_id}")}
          />
        </.portal>
      </Primitives.field_base>
    </div>
    """
  end

  def mount(socket) do
    {:ok,
     socket
     |> assign(:open, false)
     |> assign(:filter_string, "")
     |> assign(:custom_input_value, "")
     |> assign(:created_option, nil)
     |> assign_new(:publish, fn -> true end)
     |> assign(:initial_run, true)}
  end

  def update(%{action: :open_options}, socket), do: {:ok, Options.finish_open(socket, &update_input_options/1)}

  def update(%{action: :force_refresh_options}, socket) do
    {:ok, update_input_options(socket, socket.assigns.open)}
  end

  # Only the rows of a list in the form have changed (`Form.Fields`). The
  # options can be made of them.
  def update(%{action: :take_form, field: field}, socket) do
    if Options.overtaken?(socket, field),
      do: {:ok, socket},
      else:
        {:ok, socket |> assign(:field, field) |> assign_input_options() |> assign_label() |> assign_custom_input_value()}
  end

  def update(assigns, socket) do
    opening? = assigns[:open] == true and !socket.assigns.open
    selected_option = get_selected_option(assigns.field)
    origin_field = Map.get(assigns, :origin_field)
    selected_origin = if origin_field, do: get_selected_option(origin_field), else: nil

    show_filter = Keyword.get(assigns.opts, :filter, true)
    narrow = Keyword.get(assigns.opts, :narrow)
    inline = Keyword.get(assigns.opts, :inline)
    resetable = Keyword.get(assigns.opts, :resetable)
    allow_custom = Keyword.get(assigns.opts, :allow_custom, false)

    update_relation = Keyword.get(assigns.opts, :update_relation)

    {:ok,
     socket
     |> assign(assigns)
     |> assign_display_field()
     |> prepare_input_component()
     |> assign_input_options(opening?)
     |> assign(:selected_option, selected_option)
     |> assign(:selected_origin, selected_origin)
     |> assign(:origin_field, origin_field)
     |> assign(:allow_custom, Map.get(assigns, :allow_custom, allow_custom))
     |> assign_label()
     |> assign_custom_input_value()
     |> assign(:inline, Map.get(assigns, :inline, inline))
     |> assign(:narrow, Map.get(assigns, :narrow, narrow))
     |> assign(:resetable, Map.get(assigns, :resetable, resetable))
     |> assign(:show_filter, Map.get(assigns, :show_filter, show_filter))
     |> assign(:update_relation, Map.get(assigns, :update_relation, update_relation))
     |> CreateEntry.assign_create(assigns)
     |> assign_new(:inner_block, fn -> nil end)
     |> assign_new(:modal_id, fn -> "select-#{assigns.id}-modal" end)
     |> assign_relation_schema(assigns.field)
     |> maybe_register_mutation_listener()
     |> assign(:initial_run, false)}
  end

  # Keep the current form for loading options. The label and hidden
  # input only need this field and its errors.
  defp assign_display_field(%{assigns: assigns} = socket) do
    if assigns[:display_field] && FieldState.choice(assigns.display_field) == FieldState.choice(assigns.field),
      do: socket,
      else: assign(socket, :display_field, assigns.field)
  end

  def assign_input_options(socket, force? \\ false) do
    open? = socket.assigns[:open]
    Options.assign_options(socket, &get_input_options(&1, &2, open?), force?)
  end

  def update_input_options(socket, open? \\ true) do
    socket
    |> Options.assign_options(&get_input_options(&1, &2, open?), true)
    |> assign_label()
    |> assign_custom_input_value()
  end

  defp get_selected_option(field) do
    case field.value do
      "" -> ""
      nil -> nil
      res when is_atom(res) -> to_string(res)
      res when is_integer(res) -> to_string(res)
      res -> res
    end
  end

  defp get_input_options(field, opts, open?) do
    case opts |> Keyword.get(:options) |> Options.expand() do
      nil ->
        []

      options_fun when is_function(options_fun) ->
        options_fun.(field.form, opts)

      options when is_list(options) ->
        Options.translate_labels(options, field)
    end
    |> Enum.map(&ensure_string_values/1)
    |> Enum.reject(&is_nil/1)
    |> Options.preload_identifiers()
    |> Enum.map(&prepare_option(&1, open?))
  end

  # A closed select only needs values and origins to find its label. Opening
  # reloads the options and renders each identifier once for the whole picker.
  defp prepare_option(%{label: _, value: _} = opt, _open?), do: opt

  defp prepare_option(%module{} = entry, open?) do
    if function_exported?(module, :__identifier__, 2) do
      option = %{value: to_string(entry.id), entry: entry, origin: Map.get(entry, :library_origin)}
      if open?, do: with_identifier(option), else: option
    else
      entry
    end
  end

  defp prepare_option(opt, _open?), do: opt

  defp with_identifier(%{entry: entry} = option) do
    identifier = entry.__struct__.__identifier__(entry, skip_cover: true)
    Map.merge(option, %{label: Brando.Content.Identifier.title_text(identifier), status: identifier.status})
  end

  defp option_selected?(opt, selected_value, nil),
    do: to_string(extract_value(opt)) == selected_value

  defp option_selected?(opt, selected_value, selected_origin) do
    to_string(extract_value(opt)) == selected_value and
      to_string(extract_origin(opt) || "local") == selected_origin
  end

  defp ensure_string_values(%{label: _label, value: value} = opt) when not is_binary(value) do
    %{opt | value: to_string(value)}
  end

  defp ensure_string_values(%Ecto.Changeset{action: :replace}), do: nil

  defp ensure_string_values(%Ecto.Changeset{} = changeset),
    do: Ecto.Changeset.apply_changes(changeset)

  defp ensure_string_values(map), do: map

  def assign_label(%{assigns: assigns} = socket) do
    %{input_options: options, selected_option: value, selected_origin: origin} = assigns

    case Enum.find(options, &option_selected?(&1, value, origin)) do
      nil ->
        label = if assigns.allow_custom && value && value != "", do: value, else: gettext("No selection")
        assign(socket, :select_label, label)

      %{label: label} ->
        assign(socket, :select_label, label)

      %{entry: _} = option ->
        # The parent can change the selection without reloading the options.
        # Keep the label with its option for subsequent form updates.
        labeled = with_identifier(option)
        options = put_in(options, [Access.find(&(&1 === option))], labeled)
        assign(socket, select_label: labeled.label, input_options: options)

      option ->
        assign(socket, :select_label, extract_label(option))
    end
  end

  # The option's text, for `data-label` (what the filter matches)
  defp extract_label(%Brando.Content.Var.Option{label: label}), do: Options.label_text(label)

  defp extract_label(%{__struct__: _} = entry) do
    identifier = entry.__struct__.__identifier__(entry, skip_cover: true)
    Brando.Content.Identifier.title_text(identifier)
  end

  defp extract_label(%{label: label}) do
    Options.label_text(label)
  end

  defp extract_label(_) do
    "No label found"
  end

  # What the filter matches (SelectFilter): an option may carry its label as
  # typed beside it (RenderVar's var choices).
  defp filter_label(%{text: text} = opt) when is_binary(text) and not is_struct(opt), do: text
  defp filter_label(opt), do: extract_label(opt)

  defp extract_value(%{value: value}), do: value
  defp extract_value(%{id: value}), do: value
  defp extract_origin(%{origin: origin}) when not is_nil(origin), do: origin
  defp extract_origin(%{library_origin: origin}) when not is_nil(origin), do: origin
  defp extract_origin(_opt), do: nil

  defp get_label(%{opt: %{entry: _, status: _}} = assigns) do
    assigns = assign_new(assigns, :deletable, fn -> false end)

    ~H"""
    <span class="status-label"><.status_circle status={@opt.status} /> {@opt.label}</span>
    """
  end

  defp get_label(%{opt: %{label: _}} = assigns) do
    assigns =
      assigns
      |> assign_new(:deletable, fn -> false end)
      |> assign_new(:instructions, fn -> Map.get(assigns.opt, :instructions) end)

    ~H"""
    <div :if={@instructions} class="option-label-wrap">
      <span>{@opt.label}</span>
      <small class="help-text">{@instructions}</small>
    </div>
    <span :if={!@instructions}>{@opt.label}</span>
    """
  end

  defp get_label(%{opt: nil} = assigns) do
    ~H"""
    {gettext("Missing option")}
    """
  end

  defp get_label(%{opt: entry} = assigns) do
    identifier = entry.__struct__.__identifier__(entry, skip_cover: true)

    assigns =
      assigns
      |> assign(:entry_id, entry.id)
      |> assign(:identifier, identifier)
      |> assign_new(:deletable, fn -> false end)
      |> assign_new(:target, fn -> nil end)

    ~H"""
    <span class="status-label"><.status_circle status={@identifier.status} /> {Brando.Content.Identifier.title_text(
      @identifier
    )}</span>
    <%= if @deletable do %>
      <button
        class="btn btn--sm btn--icon btn--quiet"
        type="button"
        aria-label={gettext("Remove")}
        value={@entry_id}
        phx-click={JS.push("select_option", target: @target)}
      >
        <.icon name="x" />
      </button>
    <% end %>
    """
  end

  # The optimistic label (`data-select-label`, set as innerHTML by
  # `b:select-option`) is the same HTML as the server label.
  defp option_label_html(%{label: label}), do: Options.label_html(label)
  defp option_label_html(opt), do: opt |> extract_label() |> Options.label_html()

  defp assign_custom_input_value(
         %{assigns: %{selected_option: selected, input_options: options, allow_custom: true}} =
           socket
       ) do
    is_custom =
      selected && selected != "" &&
        !Enum.any?(options, fn opt -> extract_value(opt) == selected end)

    assign(socket, :custom_input_value, if(is_custom, do: selected, else: ""))
  end

  defp assign_custom_input_value(socket), do: socket

  def handle_event("close_modal", _, socket), do: {:noreply, Options.close(socket)}

  def handle_event(event, _, socket) when event in ["toggle_modal", "toggle_inline_options"],
    do: {:noreply, Options.toggle(socket, &update_input_options/1)}

  def handle_event("show_form", _, socket) do
    {:noreply, CreateEntry.open(socket)}
  end

  def handle_event("hide_form", _, socket) do
    {:noreply, CreateEntry.close(socket)}
  end

  def handle_event("validate_new_entry", params, socket) do
    {:noreply, CreateEntry.validate(socket, params)}
  end

  def handle_event("save_new_entry", params, socket) do
    case CreateEntry.save(socket, params) do
      {:ok, entry, socket} -> {:noreply, select_created(update_input_options(socket), entry)}
      {:error, socket} -> {:noreply, socket}
    end
  end

  def handle_event("select_option", %{"value" => value} = params, socket) do
    update_relation = socket.assigns.update_relation
    value = if value == "", do: nil, else: value

    if update_relation do
      on_change = socket.assigns.on_change
      {update_field, fetcher_fn} = update_relation

      fetched_relation = fetch_relation(value, fetcher_fn)

      on_change.(%{
        event: "update_entry_relation",
        path: [update_field],
        updated_relation: fetched_relation
      })
    end

    socket
    |> assign(:selected_option, value)
    |> assign(:selected_origin, selected_origin(socket, params, value))
    |> assign_label()
    |> then(&{:noreply, &1})
  end

  def handle_event("reset", _, socket) do
    {:noreply,
     socket
     |> assign(:selected_option, nil)
     |> assign(:selected_origin, nil)
     |> assign_label()}
  end

  def handle_event("update_custom_value", %{"value" => value}, socket) do
    {:noreply, assign(socket, :custom_input_value, value)}
  end

  def handle_event("select_custom_value", _, socket) do
    value = socket.assigns.custom_input_value
    value = if value == "", do: nil, else: value

    socket
    |> assign(:selected_option, value)
    |> assign_label()
    |> then(&{:noreply, &1})
  end

  # The new entry is chosen as a click on its option chooses it, when the
  # refreshed options hold it; options from a filtering provider, a static
  # list or values that are not IDs may not, and the field then keeps its
  # selection.
  defp select_created(socket, entry) do
    id = to_string(entry.id)

    case Enum.find(socket.assigns.input_options, &(to_string(extract_value(&1)) == id)) do
      nil ->
        CreateEntry.notify_created(socket, :not_listed)
        socket

      option ->
        CreateEntry.notify_created(socket, :selected)
        params = if origin = extract_origin(option), do: %{"value" => id, "origin" => origin}, else: %{"value" => id}
        {:noreply, socket} = handle_event("select_option", params, socket)

        socket
        |> assign(created_option: option, open: false)
        |> push_event("js-exec", %{to: "##{socket.assigns.field.id}-created-option", attr: "data-js-select"})
        |> close_picker()
    end
  end

  defp close_picker(%{assigns: %{inline: true}} = socket), do: socket

  defp close_picker(socket),
    do: push_event(socket, "js-exec", %{to: "##{socket.assigns.modal_id}", attr: "data-modal-close"})

  defp maybe_register_mutation_listener(%{assigns: %{initial_run: true, relation_schema: schema}} = socket)
       when not is_nil(schema) do
    myself = socket.assigns.myself
    send(self(), {:register_mutation_listener, schema, myself})
    socket
  end

  defp maybe_register_mutation_listener(socket) do
    socket
  end

  @doc """
  The record an `update_relation: {relation, fetcher}` select puts on the
  relation for `value`. A fetcher returns `{:ok, record}` or the record
  itself (a `get_x!` query); anything else is no record. A `get_x!` query
  raises for a record deleted since or one the editor may not read, and
  that is no record too.
  """
  def fetch_relation(nil, _fetcher_fn), do: nil

  def fetch_relation(value, fetcher_fn) do
    case fetcher_fn.(value) do
      {:ok, fetched_relation} -> fetched_relation
      %_{} = fetched_relation -> fetched_relation
      _ -> nil
    end
  rescue
    Ecto.NoResultsError -> nil
  end

  defp selected_origin(%{assigns: %{origin_field: nil}}, _params, _value), do: nil
  defp selected_origin(_socket, _params, nil), do: nil
  defp selected_origin(_socket, params, _value), do: Map.get(params, "origin", "local")

  defp assign_relation_schema(socket, field) do
    assign_new(socket, :relation_schema, fn ->
      module = field.form.data.__struct__
      update_relation = socket.assigns.update_relation

      if update_relation do
        {relation_field, _} = update_relation
        relation_module!(module, relation_field)
      end
    end)
  end

  defp relation_module!(module, relation_field) do
    %{opts: %{module: rel_module}} = Brando.Blueprint.Relations.__relation__(module, relation_field)

    if !rel_module do
      raise BlueprintError,
        message: """
        Missing relation module for multi select

        The target module in a select with an `:update_relation` option
        must have a `module: MySchema` defined for the associated schema.

        For instance, for this multi select:

            input :category_id, :select,
              options: &__MODULE__.get_categories/2,
              update_relation: {:category, &__MODULE__.get_category/1},
              resetable: true,
              label: t("Category")

        we need the relation to have the `module` defined:

            relations do
              relation :category, :belongs_to, module: Cases.Category

        """
    end

    rel_module
  end
end
