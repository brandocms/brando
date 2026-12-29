defmodule BrandoAdmin.Components.Content.SelectIdentifier do
  @moduledoc false
  use BrandoAdmin, :live_component
  use Gettext, backend: Brando.Gettext

  alias Brando.Content.Identifier
  alias Brando.RichText
  alias BrandoAdmin.Components.Content
  alias BrandoAdmin.Components.Content.Identifier, as: IdentifierRow
  alias BrandoAdmin.Components.Content.List.Row
  alias BrandoAdmin.Components.Form.Input
  alias BrandoAdmin.Components.Form.Input.SubformHelpers

  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:field, fn -> nil end)
     |> assign_new(:selected_identifier_id, fn ->
       case assigns do
         %{field: %{} = field} ->
           changeset = field.form.source
           Ecto.Changeset.get_field(changeset, field.field)

         %{selected_identifier_id: id} ->
           id

         _ ->
           nil
       end
     end)
     |> assign_new(:selected_identifier, fn
       %{selected_identifier_id: nil} -> nil
       %{selected_identifier_id: id} -> Brando.Content.get_identifier!(id)
     end)
     |> assign_new(:details, fn -> [] end)
     |> assign_new(:on_change, fn -> nil end)
     |> assign_new(:wanted_schemas, fn -> [] end)
     |> assign_new(:var_key, fn -> nil end)
     |> assign_new(:var_type, fn -> nil end)
     |> assign_new(:language, fn -> nil end)
     |> assign_new(:layout, fn -> :default end)
     |> assign_new(:statuses, fn -> nil end)
     |> assign_new(:require_url, fn -> false end)
     # Enter on a filter left with one entry picks it and closes the modal around it
     |> assign_new(:enter_select, fn -> false end)
     |> sync_selection(assigns)
     |> refresh_filters()}
  end

  defp refresh_filters(socket) do
    %{wanted_schemas: wanted, language: language, statuses: statuses, layout: layout, require_url: require_url} =
      socket.assigns

    key = {Enum.map(wanted, &wanted_module/1), language, statuses, layout, require_url}

    if socket.assigns[:identifier_filters] == key do
      socket
    else
      socket
      |> assign_available_schemas()
      |> assign_selected_schema()
      |> assign(:identifier_filters, key)
    end
  end

  def assign_available_schemas(socket) do
    wanted_schemas = socket.assigns.wanted_schemas

    socket = assign(socket, :available_schemas, schema_options(wanted_schemas))

    if socket.assigns.layout == :workspace do
      schemas = Enum.map(socket.assigns.available_schemas, &elem(&1, 1))

      query =
        identifier_query(schemas, socket.assigns.language, socket.assigns.statuses, socket.assigns.require_url)
        |> Ecto.Query.exclude(:order_by)

      counts = schema_counts(query, socket.assigns.require_url)
      available_schemas = counted_schemas(socket.assigns.available_schemas, counts, socket.assigns.require_url)
      assign(socket, schema_counts: counts, available_schemas: available_schemas)
    else
      socket
    end
  end

  defp schema_counts(query, require_url) do
    import Ecto.Query, only: [from: 2]

    if require_url do
      # Use the same URI policy as selection and application, including for
      # counts. Fetch only the fields needed to validate destinations.
      Brando.Repo.all(
        from identifier in query,
          select: %{schema: identifier.schema, url: identifier.url, external_url: identifier.external_url}
      )
      |> filter_urls(true)
      |> Enum.frequencies_by(& &1.schema)
    else
      Brando.Repo.all(
        from identifier in query, group_by: identifier.schema, select: {identifier.schema, count(identifier.id)}
      )
      |> Map.new()
    end
  end

  defp counted_schemas(available_schemas, counts, require_url) do
    if require_url,
      do: Enum.filter(available_schemas, fn {_, schema} -> Map.get(counts, schema, 0) > 0 end),
      else: available_schemas
  end

  defp schema_options([]) do
    :include_brando
    |> Brando.Content.Identifier.Registry.list_persistent_identifier_modules()
    |> Enum.map(&{Brando.Blueprint.get_plural(&1), &1})
  end

  # `wanted_schemas` arrives as module atoms, strings or path lists — normalise to
  # module atoms so the rest of the component only deals with one shape.
  defp schema_options(wanted_schemas) do
    for schema <- wanted_schemas, module = wanted_module(schema) do
      {Brando.Blueprint.get_plural(module), module}
    end
  end

  # A var's schemas can come from its unsaved form: a name that is no
  # Blueprint is left out, and no atom is made of it.
  defp wanted_module(schema) when is_atom(schema), do: schema

  defp wanted_module(schema) do
    schema
    |> List.wrap()
    |> Enum.map_join(".", &(&1 |> to_string() |> String.replace_prefix("Elixir.", "")))
    |> Brando.Blueprint.from_name()
  end

  # Preserve the user's chosen tab only while it belongs to the current filter.
  # A filter change reloads results even when that tab itself stays the same.
  def assign_selected_schema(socket) do
    %{available_schemas: available, layout: layout, selected_identifier: current} = socket.assigns
    schemas = Enum.map(available, &elem(&1, 1))
    selected = socket.assigns[:selected_schema]

    schema =
      if layout == :workspace,
        do: workspace_schema(selected, schemas, current, socket.assigns[:initial_schema]),
        else: inline_schema(selected, schemas)

    socket
    |> assign(:selected_schema, schema)
    |> assign(:selected_schema_raw, schema && to_string(schema))
    |> assign(:identifiers, selected_identifiers(socket, schema, schemas))
  end

  defp workspace_schema(selected, schemas, current, initial_schema) do
    cond do
      selected == :all -> :all
      selected in schemas -> selected
      current && current.schema in schemas -> current.schema
      initial_schema == :all -> :all
      true -> List.first(schemas)
    end
  end

  defp inline_schema(selected, schemas) do
    cond do
      selected in schemas -> selected
      length(schemas) == 1 -> List.first(schemas)
      true -> nil
    end
  end

  defp selected_identifiers(socket, schema, schemas) do
    if schema do
      query_schemas = if schema == :all, do: schemas, else: schema

      {:ok, identifiers} =
        list_identifiers_for_schema(
          query_schemas,
          socket.assigns.language,
          socket.assigns.statuses,
          socket.assigns.require_url
        )

      identifiers
    else
      []
    end
  end

  def render(assigns) do
    ~H"""
    <div>
      <%= if @layout == :workspace do %>
        <div class="identifier-picker">
          <nav class="identifier-picker-nav" aria-label={gettext("Content types")}>
            <h3>{gettext("Content types")}</h3>
            <.schema_buttons
              available_schemas={@available_schemas}
              selected_schema_raw={@selected_schema_raw}
              myself={@myself}
              workspace
              schema_counts={@schema_counts}
            />
          </nav>
          <div class="identifier-picker-results">
            <.entries_list
              id={@id}
              identifiers={@identifiers}
              selected_identifier_id={@selected_identifier_id}
              myself={@myself}
              enter_select={@enter_select}
              workspace
            />
          </div>
          <aside class="identifier-picker-details">
            <h3>{gettext("Selected destination")}</h3>
            <p :if={@selected_identifier_id && !@selected_identifier} class="modal-muted">
              {gettext("The selected entry is unavailable.")}
            </p>
            <%= if @selected_identifier do %>
              <div class="identifier-destination-heading">
                <h4>{Identifier.title_text(@selected_identifier)}</h4>
                <p class="identifier-destination"><IdentifierRow.destination identifier={@selected_identifier} /></p>
              </div>
              <dl class="modal-metadata">
                <div>
                  <dt>{gettext("Content type")}</dt><dd>
                    <span>{Brando.Blueprint.get_plural(@selected_identifier.schema)}</span><span
                      :if={@selected_identifier.language}
                      class="badge"
                    >{String.upcase(to_string(@selected_identifier.language))}</span>
                  </dd>
                </div>
                <div>
                  <dt>{gettext("Status")}</dt><dd><.status_value status={@selected_identifier.status} /></dd>
                </div>
                <div>
                  <dt>{gettext("Last updated")}</dt><dd>
                    <BrandoAdmin.Dates.time at={@selected_identifier.updated_at} format={:long} />
                  </dd>
                </div>
              </dl>
              <Content.modal_person :if={@selected_creator} user={@selected_creator} caption={gettext("Creator")} />
            <% else %>
              <p :if={!@selected_identifier_id} class="modal-muted">{gettext("Select an entry to see its details.")}</p>
            <% end %>
            <div :if={@details != []} class="identifier-link-settings">{render_slot(@details)}</div>
          </aside>
        </div>
      <% else %>
        <%= if @layout == :columns && @selected_schema do %>
          <div class="panels">
            <div class="panel">
              <div :if={@selected_identifier} class="selected-identifier">
                <h2 class="titlecase">{gettext("Current selected identifier")}</h2>
                <.identifier identifier={@selected_identifier} />
              </div>
              <h2 class="titlecase">{gettext("Select content type")}</h2>
              <.schema_buttons
                available_schemas={@available_schemas}
                selected_schema_raw={@selected_schema_raw}
                myself={@myself}
              />
            </div>
            <div class="panel">
              <.entries_list
                id={@id}
                identifiers={@identifiers}
                selected_identifier_id={@selected_identifier_id}
                myself={@myself}
                enter_select={@enter_select}
              />
            </div>
          </div>
        <% else %>
          <div :if={@selected_identifier} class="selected-identifier">
            <h2 class="titlecase">{gettext("Current selected identifier")}</h2>
            <.identifier identifier={@selected_identifier} />
          </div>
          <h2 class="titlecase">{gettext("Select content type")}</h2>
          <.schema_buttons
            available_schemas={@available_schemas}
            selected_schema_raw={@selected_schema_raw}
            myself={@myself}
          />

          <%= if @selected_schema do %>
            <.entries_list
              id={@id}
              identifiers={@identifiers}
              selected_identifier_id={@selected_identifier_id}
              myself={@myself}
              enter_select={@enter_select}
            />
          <% end %>
        <% end %>
      <% end %>
      <Input.input :if={@field} type={:hidden} field={@field} value={@selected_identifier_id} publish />
    </div>
    """
  end

  defp schema_buttons(assigns) do
    assigns = assigns |> assign_new(:workspace, fn -> false end) |> assign_new(:schema_counts, fn -> %{} end)

    ~H"""
    <div class="button-group-vertical">
      <button
        :if={@workspace}
        type="button"
        class={["menu-item identifier-picker-option", @selected_schema_raw == "all" && "is-selected"]}
        aria-pressed={to_string(@selected_schema_raw == "all")}
        phx-click={JS.push("select_schema", target: @myself)}
        phx-value-schema="all"
      >
        <.icon name="layout-grid" />
        <span class="identifier-scope-label">{gettext("All content")}</span>
        <span class="menu-item-hint">{Enum.sum(Map.values(@schema_counts))}</span>
      </button>
      <button
        :for={{label, schema} <- @available_schemas}
        :key={schema}
        type="button"
        class={["menu-item identifier-picker-option", @selected_schema_raw == to_string(schema) && "is-selected"]}
        aria-pressed={to_string(@selected_schema_raw == to_string(schema))}
        phx-click={JS.push("select_schema", target: @myself)}
        phx-value-schema={schema}
      >
        <.icon :if={@workspace} name={Brando.Blueprint.get_icon(schema)} />
        <span class={@workspace && "identifier-scope-label"}>{label}</span>
        <span :if={@workspace} class="menu-item-hint">{Map.get(@schema_counts, schema, 0)}</span>
      </button>
    </div>
    """
  end

  defp entries_list(assigns) do
    assigns = assign_new(assigns, :workspace, fn -> false end)

    ~H"""
    <div
      id={"#{@id}-select-modal-filter"}
      phx-hook="Brando.SelectFilter"
      data-target=".identifier"
      data-enter-select={@enter_select}
      data-filter-target={"##{@id}-identifier-options"}
      data-count-target={@workspace && "##{@id}-result-count"}
    >
      <h2 :if={!@workspace} class="titlecase">{gettext("Available entries")}</h2>

      <div class="select-filter">
        <div class="field-wrapper">
          <div class="label-wrapper">
            <label for={"#{@id}-identifier-filter"} class="control-label">
              <span>{gettext("Filter identifiers")}</span>
            </label>
          </div>
          <div class="field-base">
            <div class="filter-input-wrapper">
              <.icon name="search" class="filter-icon" />
              <input
                class="text"
                id={"#{@id}-identifier-filter"}
                phx-update="ignore"
                name="identifier-filter"
                type="text"
                aria-label={if @workspace, do: gettext("Search by title or URL"), else: gettext("Filter identifiers")}
                value=""
                placeholder={if @workspace, do: gettext("Search by title or URL…"), else: gettext("Filter identifiers…")}
                autocomplete="off"
              />
              <button type="button" class="filter-clear" aria-label={gettext("Clear filter")} tabindex="-1">
                <.icon name="x" />
              </button>
            </div>
          </div>
        </div>
      </div>

      <div :if={@workspace} class="identifier-results-heading">
        <span class="identifier-results-count"><span id={"#{@id}-result-count"}>{length(@identifiers)}</span> {gettext(
          "Entries"
        )}</span>
        <span>{gettext("Title")} / {gettext("URL")}</span>
      </div>
      <div id={"#{@id}-identifier-options"} class="identifier-options identifier-list">
        <div class="no-results">{gettext("No matching identifiers")}</div>
        <.identifier
          :for={identifier <- @identifiers}
          :key={identifier.id}
          identifier={identifier}
          workspace={@workspace}
          selected_identifier_id={@selected_identifier_id}
          select={
            JS.push("select_identifier",
              target: @myself,
              value: %{id: identifier.id, pick: identifier.id != @selected_identifier_id}
            )
          }
        />
      </div>
    </div>
    """
  end

  attr :identifier, :any, required: true
  attr :selected_identifier_id, :integer, default: nil
  attr :select, :any, default: false
  attr :workspace, :boolean, default: false
  slot :delete

  def identifier(assigns) do
    ~H"""
    <button
      type="button"
      data-id={@identifier.id}
      class={[
        "identifier",
        @select && "selectable",
        @identifier.id == @selected_identifier_id && "selected"
      ]}
      data-label={
        if @workspace,
          do: "#{Identifier.title_text(@identifier)} #{Identifier.link_url(@identifier)}",
          else: Identifier.title_text(@identifier)
      }
      aria-pressed={@select && to_string(@identifier.id == @selected_identifier_id)}
      phx-click={@select}
      phx-value-param={@identifier.id}
    >
      <IdentifierRow.content
        identifier={@identifier}
        selectable={!!@select}
        selected={@identifier.id == @selected_identifier_id}
        show_url={@workspace}
      >
        <:delete :if={@delete != []}>{render_slot(@delete)}</:delete>
      </IdentifierRow.content>
    </button>
    """
  end

  def handle_event("select_schema", %{"schema" => "all"}, %{assigns: %{layout: :workspace}} = socket) do
    schemas = Enum.map(socket.assigns.available_schemas, &elem(&1, 1))

    {:ok, identifiers} =
      list_identifiers_for_schema(schemas, socket.assigns.language, socket.assigns.statuses, socket.assigns.require_url)

    {:noreply,
     socket |> assign(:identifiers, identifiers) |> assign(:selected_schema, :all) |> assign(:selected_schema_raw, "all")}
  end

  def handle_event("select_schema", %{"schema" => schema}, socket) do
    case Enum.find(socket.assigns.available_schemas, &(to_string(elem(&1, 1)) == schema)) do
      nil ->
        {:noreply, socket}

      {_label, schema_module} ->
        {:ok, identifiers} =
          list_identifiers_for_schema(
            schema_module,
            socket.assigns.language,
            socket.assigns.statuses,
            socket.assigns.require_url
          )

        {:noreply,
         socket
         |> assign(:identifiers, identifiers)
         |> assign(:selected_schema, schema_module)
         |> assign(:selected_schema_raw, schema)}
    end
  end

  # Clicking the chosen entry again lets go of it
  def handle_event("select_identifier", %{"id" => id} = params, socket) do
    chosen? = to_string(socket.assigns.selected_identifier_id) == to_string(id)

    case {SubformHelpers.pick?(params, chosen?), chosen?} do
      {true, false} -> pick_identifier(socket, id)
      {false, true} -> select_identifier(socket, nil)
      _ -> {:noreply, socket}
    end
  end

  defp pick_identifier(socket, id) do
    with {:ok, identifier} <- Brando.Content.get_identifier(id),
         true <- !socket.assigns.require_url || RichText.allowed_uri?(Identifier.link_url(identifier)) do
      select_identifier(socket, identifier)
    else
      _ -> {:noreply, socket |> assign_available_schemas() |> assign_selected_schema()}
    end
  end

  defp select_identifier(socket, identifier) do
    on_change = socket.assigns.on_change

    if on_change do
      var_key = socket.assigns.var_key
      var_type = socket.assigns.var_type

      params = %{
        event: "update_block_var",
        var_key: var_key,
        var_type: var_type,
        data: %{identifier: identifier}
      }

      on_change.(params)
    end

    socket
    |> assign(:selected_identifier, identifier)
    |> assign(:selected_identifier_id, identifier && identifier.id)
    |> assign(:loaded_identifier_id, identifier && identifier.id)
    |> assign(:selected_creator, selected_creator(identifier))
    |> then(&{:noreply, &1})
  end

  defp sync_selection(socket, assigns) do
    id =
      case assigns do
        %{field: %Phoenix.HTML.FormField{} = field} -> Ecto.Changeset.get_field(field.form.source, field.field)
        %{selected_identifier_id: id} -> id
        _ -> socket.assigns.selected_identifier_id
      end

    # By id: a selection the account may not read has an id and no identifier,
    # and stays stored until someone chooses another. `assign/2` has already put
    # an incoming id on the socket, so what was read is tracked on its own.
    if Map.fetch(socket.assigns, :loaded_identifier_id) != {:ok, id} do
      identifier = if id, do: Brando.Content.get_identifier!(id)

      socket
      |> assign(:selected_identifier_id, id)
      |> assign(:loaded_identifier_id, id)
      |> assign(:selected_identifier, identifier)
      |> assign(:selected_creator, selected_creator(identifier))
    else
      socket
    end
  end

  defp selected_creator(nil), do: nil

  defp selected_creator(%{schema: schema, entry_id: entry_id} = identifier) do
    import Ecto.Query, only: [from: 2]

    if schema.has_trait(Brando.Trait.Creator) do
      # User and avatar are shared. Only the entry follows the identifier.
      prefix = schema.__schema__(:prefix) || identifier.__meta__.prefix

      Brando.Repo.one(
        from user in Brando.Users.User,
          join: entry in ^schema,
          prefix: ^prefix,
          on: entry.creator_id == user.id,
          where: entry.id == ^entry_id,
          preload: [:avatar]
      )
    end
  end

  defp status_value(assigns) do
    ~H"""
    <span class="modal-status" data-status={@status}><Row.status_circle status={@status} /><span>{status_label(@status)}</span></span>
    """
  end

  defp status_label(:published), do: gettext("Published")
  defp status_label(:draft), do: gettext("Draft")
  defp status_label(:pending), do: gettext("Pending")
  defp status_label(:disabled), do: gettext("Deactivated")
  defp status_label(:deleted), do: gettext("Deleted")
  defp status_label(_), do: gettext("Not set")

  defp list_identifiers_for_schema(schema_module, language, statuses, require_url) do
    identifiers =
      List.wrap(schema_module)
      |> identifier_query(language, statuses, require_url)
      |> Brando.Repo.all()
      |> filter_urls(require_url)

    {:ok, identifiers}
  end

  defp filter_urls(identifiers, true), do: Enum.filter(identifiers, &RichText.allowed_uri?(Identifier.link_url(&1)))
  defp filter_urls(identifiers, false), do: identifiers

  defp identifier_query(schemas, language, statuses, require_url) do
    import Ecto.Query, only: [from: 2, where: 3]

    query =
      from(t in Brando.Content.Identifier,
        where: t.schema in ^schemas,
        order_by: [asc: t.language, asc: t.title]
      )

    query =
      if language do
        where(query, [t], t.language == ^language or is_nil(t.language))
      else
        query
      end

    query =
      if statuses do
        where(query, [t], t.status in ^statuses)
      else
        query
      end

    query =
      if require_url do
        # Entries with a page here, or a destination elsewhere (`link_others_to:`).
        where(query, [t], (not is_nil(t.url) and t.url != "") or (not is_nil(t.external_url) and t.external_url != ""))
      else
        query
      end

    Brando.Authorization.Boundary.identifiers(query)
  end
end
