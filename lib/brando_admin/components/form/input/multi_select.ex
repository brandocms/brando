defmodule BrandoAdmin.Components.Form.Input.MultiSelect do
  use BrandoAdmin, :live_component
  use Gettext, backend: Brando.Gettext
  import BrandoAdmin.Components.Content.List.Row, only: [status_circle: 1]

  import BrandoAdmin.Utils, only: [show_modal: 2, hide_modal: 2, prepare_input_component: 1]

  alias Brando.Authorization.Boundary
  alias Brando.Exception.BlueprintError
  alias BrandoAdmin.Components.Content
  alias BrandoAdmin.Components.Content.Identifier, as: IdentifierRow
  alias BrandoAdmin.Components.Form.Input
  alias BrandoAdmin.Components.Form.Input.CreateEntry
  alias BrandoAdmin.Components.Form.Input.Options
  alias BrandoAdmin.Components.Form.Primitives
  alias Ecto.Changeset

  # prop form, :form
  # prop field, :atom
  # prop label, :string
  # prop placeholder, :string
  # prop instructions, :string
  # prop opts, :list, default: []
  # prop current_user, :map
  # prop parent_form_id, :string # might not be needed?
  # prop subform_id, :string

  # data class, :string
  # data monospace, :boolean
  # data disabled, :boolean
  # data debounce, :integer
  # data compact, :boolean

  # data open, :boolean
  # data selected_options, :list
  # data input_options, :list
  # data select_form, :form
  # data select_changeset, :any
  # data filter_string, :string
  # data modal_id, :string
  # data singular, :string
  # data show_filter, :boolean
  # data narrow, :boolean
  # data creating, :boolean
  # data resetable, :boolean

  # slot default

  use Gettext, backend: Brando.Gettext

  def render(assigns) do
    ~H"""
    <div>
      <Primitives.field_base
        field={@field}
        label={@label}
        instructions={@instructions}
        class={@class}
        compact={@compact}
        locked={@locked}
      >
        <:value>{selected_text(@selected_options, @option_lookup, @relation_key, @relation_type)}</:value>
        <.invalid_options_warning
          :if={@invalid_options != []}
          invalid_options={@invalid_options}
          target={@myself}
        />
        <div id={"#{@field.id}-selected-rows"} phx-hook="Brando.TableRows" data-row-selector=".selected-label, .identifier">
          <.selected_options
            selected_options={@selected_options}
            relation_fields={@relation_fields}
            relation_type={@relation_type}
            relation_key={@relation_key}
            input_options={@option_lookup}
            wrapped_labels={@wrapped_labels}
            sequenced?={@sequenced?}
            field={@field}
            empty_array?={@array_touched || (@presets != [] && is_list(@field.value))}
          />
        </div>

        <details :if={@presets != []} class="tiptap-preset-picker">
          <summary>{gettext("Add preset…")}</summary>
          <p>{gettext("Adds these tools to your current selection. Styles and footnotes stay as configured.")}</p>
          <button
            :for={preset <- @presets}
            type="button"
            phx-click="add_preset"
            phx-value-preset={preset.key}
            phx-target={@myself}
          >
            <span>{preset.label}</span>
            <small>{Enum.map_join(preset.values, ", ", fn value ->
              Enum.find_value(@input_options, value, fn option ->
                if option.value == value, do: Options.label_text(option.label)
              end)
            end)}</small>
          </button>
        </details>

        <div class="multiselect">
          <div>
            <span>
              <%= if @inner_block do %>
                {render_slot(@inner_block)}
              <% else %>
                <%= if @selected_options != [] do %>
                  {@count_label}
                <% else %>
                  {if @presets != [] && !@array_touched && is_nil(@field.value),
                    do: gettext("Default tools"),
                    else: gettext("No selection")}
                <% end %>
              <% end %>
            </span>
          </div>
          <button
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
          <Content.modal
            title={gettext("Select options")}
            id={@modal_id}
            narrow={@narrow}
            close={JS.push("toggle_modal", target: @myself) |> hide_modal("##{@modal_id}")}
          >
            <:header>
              <%= if @select_form do %>
                <button
                  class="btn header-button"
                  type="button"
                  phx-click={JS.push("show_form", target: @myself) |> show_modal("##{@create_modal_id}")}
                >
                  <.icon name="plus" />
                  {gettext("Create %{singular}", singular: @singular_label)}
                </button>
              <% end %>
            </:header>
            <%= if @show_filter && !Enum.empty?(@input_options) && @open do %>
              <div
                class="select-filter"
                id={"#{@field.id}-select-modal-filter"}
                phx-hook="Brando.SelectFilter"
                data-filter-target={"##{@field.id}-options"}
                data-target=".multiselect-option"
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

            <%!-- Options and the selection as identifier rows (Identifier.css):
                  a checkbox, the status dot when there is one, the label and
                  its language. A row is a checkbox button, so Space and Enter
                  toggle it; Brando.SelectFilter hides rows by `data-label`. --%>
            <div
              id={"#{@field.id}-picker"}
              class="select-modal-wrapper multiselect-picker"
              phx-hook="Brando.MultiSelectPicker"
            >
              <%= if @open do %>
                <div class="select-modal">
                  <h2 id={"#{@field.id}-options-heading"} class="multiselect-heading">
                    {gettext("Available options")}
                  </h2>
                  <p :if={Enum.empty?(@input_options)} class="multiselect-empty">{gettext("No options found")}</p>
                  <div
                    :if={@input_options != []}
                    id={"#{@field.id}-options"}
                    class="identifier-list multiselect-list"
                    role="group"
                    aria-labelledby={"#{@field.id}-options-heading"}
                    phx-hook="Brando.RememberScrollPosition"
                  >
                    <%!-- NOTE: no :key here — LV 1.2 keyed :for does not re-render an
                    existing item when only external assigns (@selected_values) change,
                    which broke selected-state updates while the modal stays open. --%>
                    <.option_row
                      :for={opt <- @input_options}
                      id_prefix={"#{@field.id}-option"}
                      opt={opt}
                      selected?={option_selected?(opt, @selected_values)}
                      click={JS.dispatch("b:option:toggle-selected") |> JS.push("select_option", target: @myself)}
                    />
                    <div class="no-results">{gettext("No matching options")}</div>
                  </div>
                </div>
                <div class="multiselect-chosen">
                  <h2 id={"#{@field.id}-chosen-heading"} class="multiselect-heading">
                    {gettext("Currently selected")}
                    <span :if={@selected_options != []} class="badge badge--count" data-testid="multiselect-count">{@count_label}</span>
                  </h2>
                  <.render_chosen_rows
                    id_prefix={"#{@field.id}-chosen"}
                    selected_options={@selected_options}
                    option_lookup={@option_lookup}
                    relation_type={@relation_type}
                    relation_key={@relation_key}
                    relation={@relation}
                    target={@myself}
                  />
                </div>
              <% end %>
            </div>
            <:footer>
              <div class="button-group">
                <button
                  :if={@resetable}
                  type="button"
                  class="btn btn--quiet btn--sm"
                  phx-click={JS.push("reset", target: @myself)}
                >
                  {gettext("Reset value")}
                </button>
                <button
                  type="button"
                  class="btn btn--sm btn--primary"
                  phx-click={JS.push("toggle_modal", target: @myself) |> hide_modal("##{@modal_id}")}
                >
                  OK
                </button>
              </div>
            </:footer>
          </Content.modal>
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
     |> assign_new(:inner_block, fn -> nil end)
     |> assign_new(:subform_id, fn -> nil end)
     |> assign(:open, false)
     |> assign(:wrapped_labels, false)
     |> assign(:initial_run, true)
     |> assign(:array_touched, false)
     |> assign(:filter_string, "")}
  end

  def update(%{action: :open_options}, socket), do: {:ok, Options.finish_open(socket, &open_options/1)}

  def update(%{action: :force_refresh_options}, socket) do
    {:ok, update_input_options(socket)}
  end

  # Apply remote multi-select changes — rebuild selected options from received IDs
  def update(%{event: "apply_remote_selections", selected_ids: selected_ids}, socket) do
    relation_key = socket.assigns.relation_key
    relation = socket.assigns.relation
    option_lookup = socket.assigns.option_lookup
    field = socket.assigns.field
    sequenced? = socket.assigns.sequenced?

    module = field.form.data.__struct__
    %{opts: %{module: rel_module}} = Brando.Blueprint.Relations.__relation__(module, field.field)

    # Build new changesets and structs from the selected IDs
    {selected_options, selected_options_structs} =
      selected_ids
      |> Enum.with_index()
      |> Enum.reduce({[], []}, fn {id, idx}, {cs_acc, struct_acc} ->
        new_rel =
          rel_module
          |> struct!()
          |> Changeset.change([{relation_key, id}])
          |> Map.put(:action, :insert)
          |> maybe_change_sequence?(idx, sequenced?)

        assoc_data = find_option_entry(option_lookup, id)

        struct =
          new_rel
          |> Changeset.apply_changes()
          |> maybe_add_relation(relation, assoc_data)

        {cs_acc ++ [new_rel], struct_acc ++ [struct]}
      end)

    socket
    |> propagate_has_many_update(selected_options, selected_options_structs, true)
    |> then(&{:ok, &1})
  end

  def update(assigns, socket) do
    opening? = assigns[:open] == true and !socket.assigns.open
    show_filter = Keyword.get(assigns.opts, :filter, true)
    wrapped_labels = Keyword.get(assigns.opts, :wrapped_labels, false)
    narrow = Keyword.get(assigns.opts, :narrow)
    resetable = Keyword.get(assigns.opts, :resetable)
    relation_key = Keyword.get(assigns.opts, :relation_key, :id)
    relation = Keyword.get(assigns.opts, :relation, nil)

    update_relation = Keyword.get(assigns.opts, :update_relation)
    changeset = assigns.field.form.source

    {:ok,
     socket
     |> assign(assigns)
     |> prepare_input_component()
     |> assign(:relation_key, relation_key)
     |> assign(:presets, Keyword.get(assigns.opts, :presets, []))
     |> assign(:relation, relation)
     |> assign_relation_type(assigns.field)
     |> assign_selected_options(changeset, assigns.field)
     |> assign_selected_options_structs()
     |> update_input_options(opening?)
     |> assign_sequenced?(assigns.field)
     |> assign_relation_fields(assigns.field)
     |> assign_relation_schema(assigns.field)
     |> assign(:wrapped_labels, wrapped_labels)
     |> assign(:narrow, narrow)
     |> assign(:resetable, resetable)
     |> assign(:show_filter, show_filter)
     |> assign(:update_relation, update_relation)
     |> CreateEntry.assign_create(assigns)
     |> maybe_register_mutation_listener()
     |> assign_new(:modal_id, fn -> "select-#{assigns.id}-modal" end)
     |> assign(:initial_run, false)}
  end

  defp maybe_register_mutation_listener(%{assigns: %{initial_run: true, relation_schema: schema}} = socket)
       when not is_nil(schema) do
    myself = socket.assigns.myself
    send(self(), {:register_mutation_listener, schema, myself})
    socket
  end

  defp maybe_register_mutation_listener(socket) do
    socket
  end

  defp assign_relation_fields(socket, field) do
    assign_new(socket, :relation_fields, fn ->
      relation_fields(field.form.data.__struct__, field.field, socket.assigns.relation_type)
    end)
  end

  defp relation_fields(module, field_name, relation_type) do
    if relation_type in [:has_many, {:subform, :has_many}] do
      %{opts: %{module: rel_module}} =
        Brando.Blueprint.Relations.__relation__(module, field_name)

      # the rel module must have `@allow_mark_as_deleted true`
      if not rel_module.__allow_mark_as_deleted__() do
        raise BlueprintError,
          message: """
          Missing @allow_mark_as_deleted

          A multi select for a :has_many must have @allow_mark_as_deleted true set on the #{inspect(rel_module)}.
          You can set `@allow_mark_as_deleted true` on the #{inspect(rel_module)} module
          """
      end

      fields =
        Enum.map(Brando.Blueprint.Relations.__relations__(rel_module), &:"#{&1.name}_id") ++
          Enum.map(Brando.Blueprint.Assets.__assets__(rel_module), &:"#{&1.name}_id") ++
          Enum.map(Brando.Blueprint.Attributes.__attributes__(rel_module), & &1.name)

      Enum.reject(fields, &(&1 == :sequence))
    else
      []
    end
  end

  defp assign_relation_schema(socket, field) do
    assign_new(socket, :relation_schema, fn ->
      relation_schema(
        field.form.data.__struct__,
        field.field,
        socket.assigns.relation_type,
        socket.assigns.relation
      )
    end)
  end

  defp relation_schema(module, field_name, relation_type, relation) do
    if relation_type in [:has_many, {:subform, :has_many}] do
      %{opts: %{module: join_module}} =
        Brando.Blueprint.Relations.__relation__(module, field_name)

      %{opts: %{module: rel_module}} =
        Brando.Blueprint.Relations.__relation__(join_module, relation)

      if !rel_module do
        raise BlueprintError,
          message: """
          Missing relation module for multi select

          The target module in a select or multi select that targets a :has_many relation
          must have a `module: MySchema` defined for the join schema relation.

          For instance, for this multi select:

              input :case_categories, :multi_select,
                options: &__MODULE__.get_categories/2,
                relation_key: :category_id,
                relation: :category,
                resetable: true,
                wrapped_labels: true,
                label: t("Categories")

          we need the relation to have the `module` defined:

              relations do
                relation :case_categories, :has_many,
                  module: Cases.CaseCategory,
                  preload_order: [{:asc, :sequence}, {:asc, :id}],
                  drop_param: :drop_category_ids,
                  sort_param: :sort_category_ids,
                  on_replace: :delete_if_exists,
                  cast: true
                  # ...
              end

          and inside the CaseCategory's (join schema) blueprint:

              relations do
                relation :category, :belongs_to, module: Cases.Category
                # ...
              end

          """
      end

      rel_module
    end
  end

  defp assign_sequenced?(socket, field) do
    module = field.form.data.__struct__
    relation_type = socket.assigns.relation_type

    sequenced? =
      if relation_type in [:has_many, {:subform, :has_many}] do
        %{opts: %{module: rel_module} = opts} =
          Brando.Blueprint.Relations.__relation__(module, field.field)

        sort_param = Map.get(opts, :sort_param)
        drop_param = Map.get(opts, :drop_param)

        if rel_module.has_trait(Brando.Trait.Sequenced) do
          %{sort_param: sort_param, drop_param: drop_param}
        else
          false
        end
      else
        false
      end

    assign(socket, :sequenced?, sequenced?)
  end

  # A transformer's update_field comes back through the browser. Its row
  # can render an earlier selection after the picker has handled more clicks.
  # Consume those echoes in order, keeping the picker current until the last
  # one. A different value from the parent still replaces the selection.
  defp assign_selected_options(%{assigns: %{selection_echoes: {previous, [next | rest]}}} = socket, changeset, field) do
    selected = get_selected_options(changeset, field, socket.assigns.relation_type)
    values = Enum.map(selected, &to_string/1)

    cond do
      values == next and rest != [] -> assign(socket, :selection_echoes, {values, rest})
      values == previous and values != next -> socket
      true -> assign(socket, selected_options: selected, selection_echoes: nil)
    end
  end

  defp assign_selected_options(socket, changeset, field) do
    relation_type = socket.assigns.relation_type
    selected_options = get_selected_options(changeset, field, relation_type)
    assign(socket, :selected_options, selected_options)
  end

  defp assign_selected_options_structs(socket) do
    assign(socket, :selected_options_structs, selected_options_structs(socket))
  end

  defp selected_options_structs(socket) do
    selected_options = socket.assigns.selected_options

    if socket.assigns.relation_type in [:has_many, {:subform, :has_many}] do
      Enum.map(selected_options, &Changeset.apply_changes/1)
    else
      selected_options
    end
  end

  defp assign_relation_type(socket, field) do
    module = field.form.data.__struct__

    relation_type =
      case Map.get(module.__changeset__(), field.field) do
        {:assoc, %Ecto.Association.Has{cardinality: :many}} -> :has_many
        {:assoc, %Ecto.Association.BelongsTo{}} -> :belongs_to
        {:array, type} -> {:array, type}
        nil -> nil
      end

    relation_type =
      if socket.assigns.subform_id do
        {:subform, relation_type}
      else
        relation_type
      end

    # `Brando.Blueprint.Forms.Verifier` makes a has_many's multi select name
    # its `relation_key` and `relation` when the Blueprint compiles.
    assign(socket, :relation_type, relation_type)
  end

  defp get_selected_options(changeset, field, {:array, _}) do
    Changeset.get_field(changeset, field.field) || []
  end

  defp get_selected_options(changeset, field, :many_to_many) do
    Changeset.get_assoc(changeset, field.field, :struct)
  end

  defp get_selected_options(changeset, field, :has_many) do
    Changeset.get_assoc(changeset, field.field)
  end

  defp get_selected_options(changeset, field, {:subform, :has_many}) do
    Changeset.get_assoc(changeset, field.field)
  end

  defp get_selected_options(changeset, field, :embeds_many) do
    Changeset.get_embed(changeset, field.field, :struct)
  end

  def assign_input_options(socket, force? \\ false) do
    # Preset summaries display option labels even when the picker is closed.
    label_all? = not match?(%{open: false, presets: []}, socket.assigns)
    Options.assign_options(socket, &get_input_options(&1, &2, label_all?), force?)
  end

  def update_input_options(socket, force? \\ true) do
    updated = assign_input_options(socket, force?)
    reload? = force? or updated.assigns.input_options_key != socket.assigns[:input_options_key]

    updated
    |> assign_label(reload?)
    |> assign_invalid_options()
  end

  # Keep the picker in its original order, reversing only the input to
  # Map.new so the first duplicate wins.
  defp index_options(options) do
    if Enum.drop(options, 32) == [], do: options, else: option_map(options)
  end

  defp option_map(options), do: options |> Enum.reverse() |> Map.new(&{option_value(&1), &1})

  defp get_input_options(field, opts, label_all?) do
    case opts |> Keyword.get(:options) |> Options.expand() do
      nil ->
        []

      options_fun when is_function(options_fun) ->
        options_fun.(field.form, opts)

      options ->
        Options.translate_labels(options, field)
    end
    |> Enum.map(&ensure_string_values/1)
    |> Options.preload_identifiers()
    |> Enum.map(&prepare_option(&1, label_all?))
  end

  defp ensure_string_values(%{label: label, value: value}) when not is_binary(value) do
    %{label: label, value: to_string(value)}
  end

  defp ensure_string_values(map), do: map

  # A closed field keeps the full, preloaded entry for live preview. Match
  # on its id even if the entry has a field of its own called "value".
  defp prepare_option(%{label: _, value: _} = opt, _label_all?), do: opt

  defp prepare_option(%module{} = entry, label_all?) do
    if function_exported?(module, :__identifier__, 2) do
      option = %{value: to_string(entry.id), entry: entry}
      if label_all?, do: with_identifier(option), else: option
    else
      entry
    end
  end

  defp prepare_option(opt, _label_all?), do: opt

  defp with_identifier(%{entry: entry} = option) do
    identifier = entry.__struct__.__identifier__(entry, skip_cover: true)
    Map.merge(option, %{label: Brando.Content.Identifier.title_text(identifier), status: identifier.status})
  end

  defp option_value(opt), do: to_string(extract_value(opt))

  defp option_selected?(opt, selected_values), do: MapSet.member?(selected_values, option_value(opt))

  # Resolve the raw entry for an option value — used for relation data on
  # newly built association changesets (live preview needs the full struct).
  defp find_option_entry(option_lookup, value) do
    case lookup_option(option_lookup, to_string(value)) do
      %{entry: entry} -> entry
      other -> other
    end
  end

  # Every selection change, including picks from another editor, passes
  # through here. Reuse the lookup and its labels until the options reload.
  def assign_label(%{assigns: assigns} = socket, reload? \\ false) do
    %{input_options: options, selected_options: selected, relation_type: type} = assigns
    values = compute_selected_values(selected, assigns.relation_key, type)

    socket
    |> assign(:count_label, get_count_label(options, selected, type))
    |> assign(:selected_values, values)
    |> assign(:option_lookup, option_lookup(assigns, values, reload?))
  end

  defp option_lookup(%{selected_values: values, option_lookup: lookup}, values, false), do: lookup
  defp option_lookup(%{open: true, input_options: options}, _values, true), do: index_options(options)
  defp option_lookup(%{open: true, option_lookup: lookup}, _values, false), do: lookup

  # The first closed selection builds the index. Keep it even if the field
  # is cleared, and fill in only newly chosen entries on subsequent edits.
  defp option_lookup(assigns, values, reload?) do
    lookup = if reload?, do: assigns.input_options, else: assigns.option_lookup

    if MapSet.size(values) == 0 do
      lookup
    else
      index = if is_list(lookup), do: option_map(lookup), else: lookup
      Enum.reduce(values, index, &label_selection/2)
    end
  end

  defp label_selection(value, index) do
    case index[value] do
      %{entry: _} = option when not is_map_key(option, :label) -> Map.put(index, value, with_identifier(option))
      _ -> index
    end
  end

  defp compute_selected_values(selected_options, relation_key, relation_type)
       when relation_type in [:has_many, {:subform, :has_many}] do
    selected_options
    |> Enum.reject(&(Changeset.get_change(&1, :marked_as_deleted) == true))
    |> MapSet.new(&to_string(Changeset.get_field(&1, relation_key)))
  end

  defp compute_selected_values(selected_options, _relation_key, _relation_type) do
    MapSet.new(selected_options, &option_value/1)
  end

  defp assign_invalid_options(socket) do
    %{
      selected_options: selected_options,
      option_lookup: option_lookup,
      relation_key: relation_key,
      relation_type: relation_type,
      relation: relation
    } = socket.assigns

    invalid_options =
      for opt <- selected_options,
          not marked_as_deleted?(opt),
          is_nil(get_opt(opt, option_lookup, relation_key, relation_type)) do
        %{title: get_invalid_option_title(opt, relation)}
      end

    assign(socket, :invalid_options, invalid_options)
  end

  defp get_invalid_option_title(%Changeset{} = changeset, relation) when is_atom(relation) and not is_nil(relation) do
    related = Map.get(changeset.data, relation)

    case related do
      %Ecto.Association.NotLoaded{} -> nil
      nil -> nil
      struct -> extract_identifier_title(struct)
    end
  end

  defp get_invalid_option_title(%Changeset{}, _relation), do: nil
  defp get_invalid_option_title(opt, _relation), do: to_string(opt)

  defp extract_identifier_title(struct) do
    identifier = struct.__struct__.__identifier__(struct, skip_cover: true)
    Brando.Content.Identifier.title_text(identifier)
  rescue
    _ -> nil
  end

  def selected_options(%{relation_type: relation_type} = assigns)
      when relation_type in [:has_many, {:subform, :has_many}] do
    ~H"""
    <%= if Enum.empty?(@selected_options) do %>
      <Input.input type={:hidden} field={@field} id={"#{@field.id}-empty"} name={@field.name} value="" />
      <div class="selected-labels">
        <.empty_hint />
      </div>
    <% else %>
      <div
        id={"#{@field.id}-selected-options"}
        class={["selected-labels", @wrapped_labels && "wrapped"]}
        data-sequenced={@sequenced? && @sequenced?.sort_param}
        phx-hook={@sequenced? && @sequenced?.sort_param && "Brando.SortableAssocs"}
        data-sortable-id={"sortable-#{@field.id}-identifiers"}
        data-sortable-handle=".selected-label"
        data-sortable-selector=".selected-label"
        data-sortable-dispatch-event="true"
      >
        <.inputs_for :let={selected_option} field={@field} skip_hidden>
          <%= if Changeset.get_change(selected_option.source, :marked_as_deleted) in [false, nil] do %>
            <.selected_label
              :let={opt}
              selected_option={selected_option}
              input_options={@input_options}
              relation_type={@relation_type}
              relation_key={@relation_key}
            >
              <.get_label opt={opt} />

              <input type="hidden" name={selected_option[:id].name} value={selected_option[:id].value} />
              <input type="hidden" name={selected_option[:_persistent_id].name} value={selected_option.index} />
              <%= if @sequenced? && @sequenced?.sort_param do %>
                <input type="hidden" name={"#{@field.form.name}[#{@sequenced?.sort_param}][]"} value={selected_option.index} />
              <% end %>
              <Input.input :for={efield <- @relation_fields} type={:hidden} field={selected_option[efield]} />
            </.selected_label>
          <% end %>
        </.inputs_for>
      </div>
    <% end %>
    """
  end

  # TODO: Rewrite this to use inputs_for @field
  def selected_options(%{relation_type: _} = assigns) do
    ~H"""
    <input :if={assigns[:empty_array?] && @selected_options == []} type="hidden" name={"#{@field.name}[]"} value="" />
    <Input.input
      :for={opt <- @selected_options}
      type={:hidden}
      field={@field}
      id={"#{@field.id}-#{maybe_slug(opt)}"}
      name={"#{@field.name}[]"}
      value={extract_value(opt)}
    />
    <div class="selected-labels">
      <.labels
        :let={opt}
        selected_options={@selected_options}
        input_options={@input_options}
        relation_type={@relation_type}
        relation_key={@relation_key}
        under_field
      >
        <.get_label opt={opt} />
      </.labels>
    </div>
    """
  end

  # Takes the place of the selected labels under an empty field, so the field
  # lines up with its neighbours and says how to fill it.
  defp empty_hint(assigns) do
    ~H"""
    <div class="empty-label">{gettext("Nothing selected — use Select to add")}</div>
    """
  end

  attr :opt, :any, required: true
  attr :id_prefix, :string, required: true
  attr :selected?, :boolean, default: false
  attr :click, :any, required: true

  # One available option: a checkbox row. `option-selected` is toggled on
  # click for an immediate response (buildApplication.js) and reconciled by
  # the next patch, so the row shows `selected` XOR `option-selected`.
  def option_row(assigns) do
    assigns = assign(assigns, :row, option_view(assigns.opt, assigns.id_prefix))

    ~H"""
    <button
      type="button"
      role="checkbox"
      aria-checked={to_string(@selected?)}
      aria-labelledby={"#{@row.id}-label"}
      aria-describedby={described_by(@row)}
      class={["identifier", "selectable", "multiselect-option", @selected? && "selected"]}
      data-label={Options.label_text(@row.label)}
      value={@row.value}
      phx-click={@click}
    >
      <span class="identifier-check" aria-hidden="true"><.icon name="check" /></span>
      <.option_copy row={@row} />
    </button>
    """
  end

  attr :id_prefix, :string, required: true
  attr :selected_options, :list, required: true
  attr :input_options, :list, required: true
  attr :relation_type, :any, required: true
  attr :relation_key, :atom, required: true
  attr :relation, :atom, default: nil
  attr :target, :any, required: true

  def chosen_rows(assigns) do
    assigns
    |> assign(:option_lookup, index_options(assigns.input_options))
    |> render_chosen_rows()
  end

  # The selection, in its order, as the same rows with a remove button.
  defp render_chosen_rows(assigns) do
    assigns =
      assign(
        assigns,
        :rows,
        assigns.selected_options
        |> Enum.reject(&marked_as_deleted?/1)
        |> Enum.map(fn opt ->
          view =
            opt
            |> get_opt(assigns.option_lookup, assigns.relation_key, assigns.relation_type)
            |> option_view(assigns.id_prefix)

          # A selected value whose option is gone still needs its own value
          # for the remove button, and an id of its own.
          if view.value in [nil, ""] do
            value = selected_value(opt, assigns.relation_key, assigns.relation_type)
            view = %{view | value: value, id: "#{assigns.id_prefix}-#{maybe_slug(value)}"}
            label_missing(view, opt, assigns.relation, assigns.relation_type)
          else
            view
          end
        end)
      )

    ~H"""
    <p :if={@rows == []} class="multiselect-empty">{gettext("None selected")}</p>
    <div :if={@rows != []} class="identifier-list multiselect-list" role="list">
      <div
        :for={row <- @rows}
        class="identifier multiselect-chosen-row"
        role="listitem"
        data-label={Options.label_text(row.label)}
      >
        <.option_copy row={row} />
        <span class="identifier-remove remove">
          <button
            type="button"
            aria-label={gettext("Remove")}
            aria-describedby={"#{row.id}-label"}
            value={row.value}
            phx-click={
              JS.add_class("removing", to: {:closest, ".multiselect-chosen-row"}) |> JS.push("select_option", target: @target)
            }
          >
            <.icon name="x" />
          </button>
        </span>
      </div>
    </div>
    """
  end

  attr :row, :map, required: true

  defp option_copy(assigns) do
    ~H"""
    <span class="identifier-copy">
      <span class="identifier-title">
        <span
          :if={@row.status}
          class="identifier-status"
          data-status={@row.status}
          title={IdentifierRow.status_label(@row.status)}
        >
          <i aria-hidden="true"></i><span id={"#{@row.id}-status"} class="visually-hidden">{IdentifierRow.status_label(
            @row.status
          )}</span>
        </span>
        <span id={"#{@row.id}-label"}>{@row.label}</span>
      </span>
      <span :if={@row.details != []} id={"#{@row.id}-details"} class="identifier-details">
        <span :for={detail <- @row.details}>{detail}</span>
      </span>
    </span>
    """
  end

  # The status and the language, read after the label.
  defp described_by(row) do
    [row.status && "#{row.id}-status", row.details != [] && "#{row.id}-details"]
    |> Enum.filter(& &1)
    |> Enum.join(" ")
    |> case do
      "" -> nil
      ids -> ids
    end
  end

  defp marked_as_deleted?(%Changeset{} = changeset), do: Changeset.get_change(changeset, :marked_as_deleted) == true
  defp marked_as_deleted?(_), do: false

  # What a row shows for any shape of option: a plain label/value map, an
  # entry prepared by `prepare_option/2`, a selected association
  # changeset or a raw entry. The language is its only secondary line: every
  # option of a relation has the same content type, so that is left out.
  defp option_view(nil, id_prefix) do
    %{id: "#{id_prefix}-missing", value: nil, label: gettext("Missing option"), status: nil, details: []}
  end

  defp option_view(%Changeset{data: entry}, id_prefix), do: option_view(entry, id_prefix)

  defp option_view(%{label: label} = opt, id_prefix) do
    value = to_string(extract_value(opt))
    entry = Map.get(opt, :entry)
    language = Map.get(opt, :language) || (is_map(entry) && Map.get(entry, :language)) || nil

    %{
      id: "#{id_prefix}-#{maybe_slug(value)}",
      value: value,
      label: label,
      status: Map.get(opt, :status),
      details: language_details(language)
    }
  end

  defp option_view(%{__struct__: module, id: id} = entry, id_prefix) do
    identifier = module.__identifier__(entry, skip_cover: true)

    %{
      id: "#{id_prefix}-#{id}",
      value: to_string(id),
      label: Brando.Content.Identifier.title_text(identifier),
      status: identifier.status,
      details: language_details(Map.get(entry, :language))
    }
  end

  defp language_details(language) when language in [nil, "", false], do: []
  defp language_details(language), do: [language |> to_string() |> String.upcase()]

  def selected_label(%{relation_type: relation_type} = assigns)
      when relation_type in [:has_many, {:subform, :has_many}] do
    ~H"""
    <div :if={Changeset.get_change(@selected_option.source, :marked_as_deleted) in [false, nil]} class="selected-label">
      <div class="selected-label-text">
        {render_slot(
          @inner_block,
          get_opt(@selected_option.source, @input_options, @relation_key, @relation_type)
        )}
      </div>
    </div>
    """
  end

  def labels(%{relation_type: relation_type} = assigns)
      when relation_type in [:has_many, {:subform, :has_many}] do
    ~H"""
    <%= if Enum.empty?(@selected_options) do %>
      <%= if assigns[:under_field] do %>
        <.empty_hint />
      <% else %>
        <div class="empty-label">{gettext("None selected")}</div>
      <% end %>
    <% else %>
      <div
        :for={opt <- @selected_options}
        :if={Changeset.get_change(opt, :marked_as_deleted) in [false, nil]}
        class="selected-label"
      >
        <div class="selected-label-text">
          {render_slot(@inner_block, get_opt(opt, @input_options, @relation_key, @relation_type))}
        </div>
      </div>
    <% end %>
    """
  end

  def labels(%{relation_type: {:array, _}} = assigns) do
    ~H"""
    <%= if Enum.empty?(@selected_options) do %>
      <%= if assigns[:under_field] do %>
        <.empty_hint />
      <% else %>
        <div class="empty-label">{gettext("None selected")}</div>
      <% end %>
    <% else %>
      <div :for={opt <- @selected_options} class="selected-label">
        <div class="selected-label-text">
          {render_slot(@inner_block, get_opt(opt, @input_options, @relation_key, @relation_type))}
        </div>
      </div>
    <% end %>
    """
  end

  defp get_opt(%{id: _id} = opt, _opts, _relation_key, _relation_type), do: opt

  defp get_opt(opt, options, relation_key, relation_type) do
    lookup_option(options, selected_value(opt, relation_key, relation_type))
  end

  defp lookup_option(options, value) when is_list(options), do: Enum.find(options, &(option_value(&1) == value))
  defp lookup_option(index, value), do: Map.get(index, value)

  # A has_many join whose related entry is loaded keeps that entry's title,
  # with "Missing option" as its secondary line, so each unavailable row says
  # what its Remove removes. Without one, the row is only "Missing option".
  defp label_missing(view, %Changeset{} = changeset, relation, relation_type)
       when relation_type in [:has_many, {:subform, :has_many}] do
    case get_invalid_option_title(changeset, relation) do
      title when is_binary(title) and title != "" -> %{view | label: title, details: [gettext("Missing option")]}
      _ -> view
    end
  end

  defp label_missing(view, _opt, _relation, _relation_type), do: view

  # The value select_option matches a selection by. A has_many selection is a
  # join changeset, matched by its relation key, not by the join row's own id.
  defp selected_value(%Changeset{} = changeset, relation_key, relation_type)
       when relation_type in [:has_many, {:subform, :has_many}] do
    to_string(Changeset.get_field(changeset, relation_key))
  end

  defp selected_value(%{id: _} = opt, _relation_key, _relation_type), do: option_value(opt)
  defp selected_value(opt, _relation_key, _relation_type), do: to_string(opt)

  defp extract_value(%{value: value}), do: value
  defp extract_value(%{id: value}), do: value
  defp extract_value(value), do: value

  # The selected options' labels as text, for the field's value read out
  # while it is locked (`Primitives.field_base/1`'s `:value`), as `labels/1`
  # shows them
  defp selected_text(selected_options, option_lookup, relation_key, relation_type) do
    selected_options
    |> Enum.reject(&marked_as_deleted?/1)
    |> Enum.map(&value_label(get_opt(&1, option_lookup, relation_key, relation_type)))
    |> case do
      [] -> gettext("None selected")
      labels -> Enum.join(labels, ", ")
    end
  end

  defp value_label(%{label: label}), do: Options.label_text(label)
  defp value_label(nil), do: gettext("Missing option")
  defp value_label(%Changeset{data: entry}), do: value_label(entry)

  defp value_label(entry),
    do: Brando.Content.Identifier.title_text(entry.__struct__.__identifier__(entry, skip_cover: true))

  # The labels under the field, in the order chosen.
  defp get_label(%{opt: %{entry: _, status: _}} = assigns) do
    ~H"""
    <span class="status-label"><.status_circle status={@opt.status} /> {@opt.label}</span>
    """
  end

  defp get_label(%{opt: %{label: _}} = assigns) do
    ~H"""
    — {@opt.label}
    """
  end

  defp get_label(%{opt: nil} = assigns) do
    ~H"""
    {gettext("Missing option")}
    """
  end

  defp get_label(%{opt: %Changeset{data: entry}} = assigns), do: get_label(%{assigns | opt: entry})

  defp get_label(%{opt: entry} = assigns) do
    assigns = assign(assigns, :identifier, entry.__struct__.__identifier__(entry, skip_cover: true))

    ~H"""
    <span class="status-label"><.status_circle status={@identifier.status} /> {Brando.Content.Identifier.title_text(
      @identifier
    )}</span>
    """
  end

  defp invalid_options_warning(assigns) do
    titles =
      assigns.invalid_options
      |> Enum.map(& &1.title)
      |> Enum.reject(&is_nil/1)

    message =
      if titles != [] do
        gettext("Unavailable options: %{titles}", titles: Enum.join(titles, ", "))
      else
        ngettext(
          "%{count} selected option is no longer available",
          "%{count} selected options are no longer available",
          length(assigns.invalid_options),
          count: length(assigns.invalid_options)
        )
      end

    assigns = assign(assigns, :message, message)

    ~H"""
    <div class="invalid-options-warning">
      <div class="invalid-options-warning-content">
        <span class="invalid-options-warning-text">{@message}</span>
        <button
          type="button"
          class="btn btn--sm clear-invalid-button"
          phx-click={JS.push("clear_invalid_options", target: @target)}
        >
          {gettext("Remove invalid")}
        </button>
      </div>
    </div>
    """
  end

  defp maybe_slug(%{id: id}), do: id
  defp maybe_slug(opt) when is_atom(opt), do: to_string(opt)
  defp maybe_slug(opt) when is_integer(opt), do: opt
  defp maybe_slug(opt) when is_binary(opt), do: String.replace(opt, ~r/\W/u, "_")

  defp get_count_label(_, [], _) do
    gettext("<None selected>")
  end

  defp get_count_label(_, selected_options, relation_type)
       when relation_type in [:has_many, {:subform, :has_many}] do
    count =
      selected_options
      |> Enum.reject(&(Changeset.get_change(&1, :marked_as_deleted) || &1.action == :replace))
      |> Enum.count()

    gettext("%{count} selected", count: count)
  end

  defp get_count_label(_, selected_options, _) do
    count = Enum.count(selected_options)

    gettext("%{count} selected", count: count)
  end

  def handle_event("toggle_modal", _, socket) do
    was_open = socket.assigns.open
    socket = Options.toggle(socket, &open_options/1)
    if was_open, do: socket |> broadcast_field_focus(false) |> request_field_ship()
    {:noreply, socket}
  end

  def handle_event("save_new_entry", params, socket) do
    case CreateEntry.save(socket, params) do
      # Select what was just made: creating it from this field means wanting
      # it here. One the field's options do not hold leaves the selection.
      {:ok, entry, socket} ->
        socket = update_input_options(socket)
        id = to_string(entry.id)

        if lookup_option(socket.assigns.option_lookup, id) do
          CreateEntry.notify_created(socket, :selected)
          handle_event("select_option", %{"value" => id}, socket)
        else
          CreateEntry.notify_created(socket, :not_listed)
          {:noreply, socket}
        end

      {:error, socket} ->
        {:noreply, socket}
    end
  end

  def handle_event("validate_new_entry", params, socket) do
    {:noreply, CreateEntry.validate(socket, params)}
  end

  def handle_event(
        "select_option",
        %{"value" => value},
        %{assigns: %{relation_type: {:array, _}}} = socket
      ) do
    current_selected_options = socket.assigns.selected_options

    # The click sends a string; an `{:array, Ecto.Enum}` field holds atoms
    exists_at_idx = Enum.find_index(current_selected_options, &(to_string(&1) == value))

    updated_selected_options =
      if exists_at_idx do
        List.delete_at(current_selected_options, exists_at_idx)
      else
        current_selected_options ++ [value]
      end

    {:noreply,
     socket
     |> assign(:selected_options, updated_selected_options)
     |> assign_label()
     |> publish_array_selection()}
  end

  def handle_event("add_preset", %{"preset" => key}, %{assigns: %{relation_type: {:array, _}}} = socket) do
    case Enum.find(socket.assigns.presets, &(&1.key == key)) do
      nil ->
        {:noreply, socket}

      preset ->
        current = socket.assigns.selected_options

        current =
          if current == [] && is_nil(socket.assigns.field.value) && !socket.assigns.array_touched, do: nil, else: current

        values = Brando.Blueprint.Forms.RichText.add_preset(current, preset.key)

        {:noreply,
         socket
         |> assign(:selected_options, values)
         |> assign_label()
         |> publish_array_selection()}
    end
  end

  def handle_event(
        "select_option",
        %{"value" => value},
        %{assigns: %{relation_type: relation_type}} = socket
      )
      when relation_type in [:has_many, {:subform, :has_many}] do
    form = socket.assigns.field.form
    field = socket.assigns.field
    changeset = form.source
    module = form.data.__struct__
    sequenced? = socket.assigns.sequenced?
    selected_options_structs = socket.assigns.selected_options_structs

    %{opts: %{module: rel_module}} = Brando.Blueprint.Relations.__relation__(module, field.field)

    relation_type = socket.assigns.relation_type
    relation_fk = socket.assigns.relation_key
    relation = socket.assigns.relation
    selected_options = get_selected_options(changeset, field, relation_type)

    exists_at_idx =
      Enum.find_index(
        selected_options,
        &(to_string(Changeset.get_field(&1, relation_fk)) == value &&
            Changeset.get_change(&1, :marked_as_deleted) != true)
      )

    {selected_options_structs, selected_options} =
      if exists_at_idx do
        {to_delete, rest} = List.pop_at(selected_options, exists_at_idx)

        updated_selected_options =
          if to_delete.data.id do
            List.replace_at(
              selected_options,
              exists_at_idx,
              to_delete
              |> Changeset.change(marked_as_deleted: true)
              |> Map.put(:action, :delete)
            )
          else
            rest
          end

        # we can't trust the index here since we might have
        # deleted changesets in the `selected_options` list.

        updated_selected_options_structs =
          Enum.reject(selected_options_structs, &(to_string(Map.get(&1, relation_fk)) == value))

        {updated_selected_options_structs, updated_selected_options}
      else
        sequence_count = Enum.count(selected_options)

        new_rel =
          rel_module
          |> struct!()
          |> Changeset.change([{relation_fk, value}])
          |> Map.put(:action, :insert)
          |> maybe_change_sequence?(sequence_count, sequenced?)

        assoc_data = find_option_entry(socket.assigns.option_lookup, value)

        selected_option_struct =
          new_rel
          |> Changeset.apply_changes()
          |> maybe_add_relation(relation, assoc_data)

        {selected_options_structs ++ [selected_option_struct], selected_options ++ [new_rel]}
      end

    socket
    |> propagate_has_many_update(selected_options, selected_options_structs)
    |> then(&{:noreply, &1})
  end

  def handle_event("clear_invalid_options", _, %{assigns: %{relation_type: rt}} = socket)
      when rt in [:has_many, {:subform, :has_many}] do
    %{field: field, option_lookup: opts, relation_key: rk, relation_type: rt} = socket.assigns
    selected = get_selected_options(field.form.source, field, rt)

    {updated, updated_structs} =
      Enum.reduce(selected, {[], socket.assigns.selected_options_structs}, fn opt, {acc, structs} ->
        already_deleted? = Changeset.get_change(opt, :marked_as_deleted) == true
        valid? = already_deleted? or not is_nil(get_opt(opt, opts, rk, rt))

        cond do
          valid? ->
            {acc ++ [opt], structs}

          opt.data.id ->
            deleted = opt |> Changeset.change(marked_as_deleted: true) |> Map.put(:action, :delete)
            fk_val = to_string(Changeset.get_field(opt, rk))
            {acc ++ [deleted], Enum.reject(structs, &(to_string(Map.get(&1, rk)) == fk_val))}

          true ->
            {acc, structs}
        end
      end)

    {:noreply, propagate_has_many_update(socket, updated, updated_structs)}
  end

  def handle_event("clear_invalid_options", _, socket) do
    %{selected_options: selected, option_lookup: opts, relation_key: rk, relation_type: rt} = socket.assigns
    updated = Enum.filter(selected, &(not is_nil(get_opt(&1, opts, rk, rt))))

    {:noreply,
     socket
     |> assign(:selected_options, updated)
     |> assign(:invalid_options, [])
     |> assign_label()
     |> publish_array_selection()}
  end

  def handle_event("reset", _, %{assigns: %{relation_type: relation_type}} = socket)
      when relation_type in [:has_many, {:subform, :has_many}] do
    # Reset must go through the form changeset — select_option rebuilds its list
    # from the changeset, so only clearing the local assigns brings everything back.
    %{field: field} = socket.assigns
    selected_options = get_selected_options(field.form.source, field, relation_type)

    updated_selected_options =
      Enum.reduce(selected_options, [], fn opt, acc ->
        cond do
          Changeset.get_change(opt, :marked_as_deleted) == true ->
            acc ++ [opt]

          opt.data.id ->
            acc ++ [opt |> Changeset.change(marked_as_deleted: true) |> Map.put(:action, :delete)]

          true ->
            acc
        end
      end)

    {:noreply, propagate_has_many_update(socket, updated_selected_options, [])}
  end

  def handle_event("reset", _, %{assigns: %{input_options: input_options}} = socket) do
    label = get_count_label(input_options, [], socket.assigns.relation_type)

    {:noreply,
     socket
     |> assign(:selected_options, [])
     |> assign(:count_label, label)
     |> assign_label()
     |> publish_array_selection()}
  end

  def handle_event("show_form", _, socket) do
    {:noreply, CreateEntry.open(socket)}
  end

  def handle_event("hide_form", _, socket) do
    {:noreply, CreateEntry.close(socket)}
  end

  def handle_event("focus", _, socket) do
    {:noreply, socket}
  end

  defp open_options(socket), do: socket |> update_input_options() |> broadcast_field_focus()

  defp request_field_ship(socket) do
    field = socket.assigns.field
    entry_id = Changeset.get_field(field.form.source, :id)
    current_user = socket.assigns[:current_user]

    if entry_id do
      # Ship scalar field changes via the Form component
      form_id = socket.assigns[:form_id] || BrandoAdmin.Utils.derive_form_id(field.form.name)

      if form_id do
        send_update_after(
          BrandoAdmin.Components.Form,
          [id: form_id, event: "ship_field_changes"],
          200
        )
      end

      # For has_many multi-selects, broadcast the selected values directly
      # so the receiver's multi-select can rebuild its state
      relation_type = socket.assigns.relation_type

      if relation_type in [:has_many, {:subform, :has_many}] && current_user &&
           Boundary.may_update?(current_user, field.form.data) do
        selected_ids = selected_ids(socket)

        Phoenix.PubSub.broadcast(
          Brando.pubsub(),
          Brando.Tenant.Topic.entry("field_sync", field.form.data.__struct__, entry_id),
          {:multi_select_changed,
           %{
             field: field.field,
             component_id: socket.assigns.id,
             selected_ids: selected_ids,
             user_id: current_user.id,
             tab: BrandoAdmin.Presence.tab()
           }}
        )
      end
    end
  end

  # The rows marked to be removed stay in the list until the save.
  defp selected_ids(%{assigns: %{selected_options: options, relation_key: relation_key}}) do
    for option <- options,
        not marked_as_deleted?(option),
        do: option |> Changeset.get_field(relation_key) |> to_string()
  end

  # Others see the field as locked while the options are open; closing them
  # (`open?` false) releases it.
  defp broadcast_field_focus(socket, open? \\ true) do
    field = socket.assigns.field
    entry_id = Changeset.get_field(field.form.source, :id)
    current_user = socket.assigns[:current_user]
    field_name = if open?, do: "#{field.form.name}[#{field.field}]"

    # Closing always tells: a lock taken before a demotion has to come off.
    if entry_id && current_user && (is_nil(field_name) || Boundary.may_update?(current_user, field.form.data)) do
      BrandoAdmin.Presence.broadcast_active_field(field.form.data.__struct__, entry_id, field_name, current_user.id)
    end

    socket
  end

  def maybe_add_relation(struct, nil, _assoc_data), do: struct

  def maybe_add_relation(struct, relation_key, assoc_data) do
    put_in(struct, [Access.key(relation_key)], assoc_data)
  end

  # A newer validation can keep the visible form locked when this event arrives.
  # Publish the values too, so transformers do not read stale hidden inputs.
  # Rows share input names, so identify this field's own container.
  defp publish_array_selection(%{assigns: %{relation_type: {:array, _}, field: field}} = socket) do
    socket
    |> assign(:array_touched, true)
    |> remember_selection(field)
    |> push_event("b:validate", %{
      scope: "#{field.id}-selected-rows",
      target: "#{field.name}[]",
      values: socket.assigns.selected_options
    })
  end

  defp publish_array_selection(socket), do: socket

  defp remember_selection(socket, %{form: %{name: "transformer_item"}} = field) do
    {previous, pending} = socket.assigns[:selection_echoes] || {Enum.map(field.value || [], &to_string/1), []}
    values = Enum.map(socket.assigns.selected_options, &to_string/1)
    assign(socket, :selection_echoes, {previous, pending ++ [values]})
  end

  defp remember_selection(socket, _field), do: socket

  # `remote?`: the picks are another editor's (`apply_remote_selections`).
  defp propagate_has_many_update(socket, selected_options, selected_options_structs, remote? \\ false) do
    %{field: field, subform_id: subform_id, on_change: on_change, relation: relation, relation_type: relation_type} =
      socket.assigns

    form = field.form
    changeset = form.source

    path =
      if subform_id do
        socket.assigns.path ++ [field.field]
      else
        [field.field]
      end

    # A subform passes its rows' inputs no `on_change`: the picks reach the
    # form through the row's subform below.
    if relation && on_change do
      on_change.(%{
        event: "update_entry_relation",
        path: path,
        force_live_preview_update: true,
        updated_relation: selected_options_structs
      })
    end

    # Validation may already have changed a sibling input before its
    # patch reaches this picker. Let the form put just the selection on
    # its current changeset, including in the row identified by its key.
    if subform_id do
      send_update(BrandoAdmin.Components.Form.Subform,
        id: subform_id,
        action: :put_selection,
        field: field,
        entries: selected_options,
        remote: remote?
      )
    else
      on_change.(%{
        action: :update_changeset,
        path: path,
        selection: {field.field, selected_options},
        # Standalone pickers also use this callback.
        changeset: update_relation(changeset, field.field, selected_options, relation_type),
        remote: remote?
      })
    end

    socket
    |> assign(:selected_options, selected_options)
    |> assign(:selected_options_structs, selected_options_structs)
    |> assign_label()
  end

  defp update_relation(changeset, field, updated_relation, relation_type)
       when relation_type in [:has_many, :many_to_many, {:subform, :has_many}] do
    # TODO: Implement :update_relation support for multi_select (already works in select.ex).
    # The `update_relation: {relation_field, fetcher_fn}` opt is assigned but unused here.
    # For a :has_many through a join table (e.g. article_contributors -> contributors),
    # we should fetch and put the full "through" structs on the changeset, similar to how
    # select.ex uses the fetcher_fn to update the belongs_to relation after selection.

    Changeset.put_assoc(changeset, field, updated_relation)
  end

  defp update_relation(changeset, field, updated_relation, :embeds_many) do
    Changeset.put_embed(changeset, field, updated_relation)
  end

  defp maybe_change_sequence?(changeset, _, false) do
    changeset
  end

  defp maybe_change_sequence?(changeset, sequence_count, _) do
    Changeset.change(changeset, [{:sequence, sequence_count}])
  end
end
