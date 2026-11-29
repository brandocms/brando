defmodule BrandoAdmin.Components.Content.List do
  @moduledoc false
  use BrandoAdmin, :live_component
  use BrandoAdmin.Translator
  use Gettext, backend: Brando.Gettext
  use Brando.Tracing.Decorator

  alias Brando.Blueprint.Listings
  alias Brando.ListingViews
  alias Brando.ListingViews.View, as: ListingView
  alias Brando.Query
  alias Brando.Tracing
  alias Brando.Trait.Creator
  alias Brando.Trait.Sequenced
  alias Brando.Trait.SoftDelete
  alias Brando.Trait.Status
  alias Brando.Trait.Translatable
  alias BrandoAdmin.Alert
  alias BrandoAdmin.Components.CircleDropdown
  alias BrandoAdmin.Components.Content.List.Row
  alias BrandoAdmin.Components.Content.List.SavedViews

  NimbleCSV.define(Brando.CSVParser, separator: "\t", escape: "\"")

  def mount(socket) do
    {:ok,
     socket
     |> assign(:selected_rows, [])
     |> assign(:selection_trashed_at, %{})
     |> assign(:last_selected_row_id, nil)
     |> assign(:translation_dialog, nil)}
  end

  def update(%{action: :update_entries} = assigns, socket) do
    {:ok, assign_entries(socket, assigns)}
  end

  def update(%{action: :clear_selection}, socket) do
    {:ok, socket |> assign(:selected_rows, []) |> assign(:last_selected_row_id, nil)}
  end

  def update(%{action: :translation_progress, translation_dialog: dialog}, socket) do
    {:ok, assign(socket, :translation_dialog, dialog)}
  end

  def update(assigns, socket) do
    assigns = maybe_open_default_view(assigns, socket)

    {:ok,
     socket
     |> assign_defaults(assigns)
     |> assign_filter(assigns)
     |> assign_sort()
     |> assign_entries(assigns)}
  end

  def push_query_params(%{assigns: %{uri: uri}} = socket, extra_params, drop_fields \\ []) do
    current_params = URI.decode_query(uri.query || "")

    new_params =
      current_params
      |> Map.drop(drop_fields)
      |> Map.merge(extra_params)

    push_patch(socket, to: listing_url(uri.path, new_params))
  end

  @doc """
  The listing at `path` with `params` in its query, empty values left out,
  and `:`, `[` and `]` left readable.
  """
  def listing_url(path, params) do
    query =
      params
      |> Enum.filter(fn {_k, v} -> v != "" end)
      |> Plug.Conn.Query.encode()
      |> String.replace("%3A", ":")
      |> String.replace("%5B", "[")
      |> String.replace("%5D", "]")

    if String.length(query) > 0, do: path <> "?" <> query, else: path
  end

  def handle_event("close_translation_dialog", _, socket) do
    {:noreply, assign(socket, :translation_dialog, nil)}
  end

  def handle_event("export", %{"name" => export_name}, socket) do
    if Brando.Authorization.Boundary.authorize(socket.assigns.current_user, :export, socket.assigns.schema) == :ok do
      export_entries(export_name, socket)
    else
      {:noreply,
       Phoenix.LiveView.put_flash(socket, :error, gettext("You do not have permission to export these entries."))}
    end
  end

  def handle_event("next_filter_key", _, socket) do
    filters = socket.assigns.listing.filters

    current_key_idx =
      Enum.find_index(
        filters,
        &(&1.key == socket.assigns.active_filter.key)
      )

    current_key_idx =
      (current_key_idx >= Enum.count(filters) - 1 && 0) ||
        current_key_idx + 1

    {:noreply, assign(socket, :active_filter, Enum.at(filters, current_key_idx))}
  end

  def handle_event("delete_filter", %{"filter" => filter_key}, socket) do
    {:noreply, push_query_params(socket, %{"filter:#{filter_key}" => ""})}
  end

  def handle_event("update_filter", %{"filter" => filter_key, "q" => ""}, socket) do
    {:noreply, push_query_params(socket, %{"filter:#{filter_key}" => ""})}
  end

  def handle_event("update_filter", %{"filter" => filter_key, "q" => query}, socket) do
    {:noreply, push_query_params(socket, %{"filter:#{filter_key}" => query})}
  end

  # Enter in a text filter applies what was typed, ahead of the input's
  # debounce. When that leaves one entry, and the editor may open it, the
  # listing (the `Brando.Listing` hook) opens it from its row's link: this
  # render shows the row, as a patch of the URL would only after the event.
  # A row without that link stays, and the hook patches the URL to `patch`.
  def handle_event("submit_filter", %{"filter" => filter_key, "q" => query} = params, socket) do
    filtered_params = filter_params(socket, filter_key, query)

    case only_match(socket, filtered_params, query) do
      nil ->
        handle_event("update_filter", params, socket)

      entry ->
        {:noreply,
         socket
         |> assign(:params, filtered_params)
         |> assign_entries(nil)
         |> push_event("brando:open_entry", %{
           listing: "listing-#{socket.assigns.listing.name}",
           url: entry.__struct__.__admin_route__(:update, [entry.id]),
           patch: filter_url(socket, filter_key, query)
         })}
    end
  end

  # Toggle boolean filter
  def handle_event("toggle_boolean_filter", %{"filter" => filter_key}, socket) do
    filter = Enum.find(socket.assigns.listing.filters, &(&1.key == filter_key))
    current_value = get_in(socket.assigns, [:list_opts, :filter, String.to_existing_atom(filter_key)])
    # What off sends is the filter's to decide (see `Listings.off_value/1`).
    new_value = if current_value in [true, "true"], do: Listings.off_value(filter), else: "true"
    {:noreply, push_query_params(socket, %{"filter:#{filter_key}" => new_value})}
  end

  # Update select filter - params come as %{"filter" => %{"key" => "value"}}
  def handle_event("update_select_filter", %{"filter" => filter_map}, socket) do
    [{filter_key, value}] = Map.to_list(filter_map)
    {:noreply, push_query_params(socket, %{"filter:#{filter_key}" => value})}
  end

  # Reset all advanced filters
  def handle_event("reset_filters", _, socket) do
    filters = socket.assigns.listing.filters
    advanced = Enum.filter(filters, &(&1.type in [:boolean, :select]))

    filter_params =
      Map.new(advanced, fn f ->
        {"filter:#{f.key}", ""}
      end)

    {:noreply, push_query_params(socket, filter_params)}
  end

  # A function order cannot go in the URL, so its sort goes by key
  def handle_event("update_sort", %{"sort_key" => sort_key}, socket) do
    sorts = socket.assigns.listing.sorts
    sort = Enum.find(sorts, &(&1.key == String.to_existing_atom(sort_key)))
    order_params = ["order[asc]", "order[desc]", "order", "sort"]

    params =
      if is_function(sort.order, 1),
        do: %{"sort" => sort_key},
        else: %{"order" => Query.order_string_to_list(sort.order)}

    {:noreply,
     socket
     |> assign_sort(sort)
     |> push_query_params(params, order_params)}
  end

  def handle_event("update_status", %{"status" => status}, %{assigns: %{list_opts: list_opts}} = socket) do
    status_atom = String.to_existing_atom(status)
    new_list_opts = update_status(list_opts, status_atom)

    if Map.get(new_list_opts, :status) do
      {:noreply, push_query_params(socket, %{"status" => status})}
    else
      {:noreply, push_query_params(socket, %{"status" => ""})}
    end
  end

  def handle_event("change_page", %{"page" => page}, socket) do
    page_number = String.to_integer(page)
    {:noreply, push_query_params(socket, %{"page" => page_number + 1})}
  end

  def handle_event("change_limit", %{"limit" => limit}, socket) do
    {:noreply, push_query_params(socket, %{"limit" => limit})}
  end

  def handle_event("select_row", %{"id" => id} = params, socket) do
    shift? = truthy?(Map.get(params, "shift") || Map.get(params, "shiftKey"))

    command? =
      truthy?(
        Map.get(params, "meta") || Map.get(params, "metaKey") || Map.get(params, "ctrl") ||
          Map.get(params, "ctrlKey")
      )

    parsed_id = String.to_integer(id)

    cond do
      shift? and command? ->
        {:noreply, socket |> select_row(parsed_id, :range) |> put_selection_trashed_at()}

      shift? ->
        {:noreply, socket |> select_row(parsed_id, :toggle) |> put_selection_trashed_at()}

      true ->
        {:noreply, socket}
    end
  end

  def handle_event("clear_selection", _, socket) do
    {:noreply, socket |> assign(:selected_rows, []) |> assign(:last_selected_row_id, nil)}
  end

  def handle_event("sequenced", %{"sortable_id" => sortable_id} = params, %{assigns: %{schema: schema}} = socket) do
    case String.split(sortable_id, "|") do
      ["child_listing", _parent_entry_id, child_field] ->
        relation =
          Brando.Blueprint.Relations.__relation__(schema, String.to_existing_atom(child_field))

        {:noreply, resequence(socket, relation.opts.module, params)}

      ["content_listing", _] ->
        {:noreply, resequence(socket, schema, params)}
    end
  end

  # A refusal changed nothing, so it reports nothing either. The list reads back
  # the order the store has in both cases.
  defp resequence(socket, module, params) do
    case Sequenced.sequence(module, params, nil, user: socket.assigns.current_user) do
      {:error, _} -> :ok
      _ -> send(self(), {:toast, gettext("Sequence updated")})
    end

    assign_entries(socket, socket.assigns)
  end

  # When each selected row in the trash went there, as the row showed it:
  # Delete permanently deletes it only if that has not changed since
  defp put_selection_trashed_at(%{assigns: %{selected_rows: selected}} = socket) do
    shown = for %{id: id, deleted_at: %{} = at} <- page_entries(socket.assigns.entries), into: %{}, do: {id, at}
    trashed_at = socket.assigns.selection_trashed_at |> Map.merge(shown) |> Map.take(selected)
    assign(socket, :selection_trashed_at, trashed_at)
  end

  defp page_entries(%{entries: entries}), do: entries
  defp page_entries(entries) when is_list(entries), do: entries
  defp page_entries(_entries), do: []

  defp select_row(socket, id, :toggle) do
    selected_rows = socket.assigns.selected_rows

    updated_selected_rows =
      if id in selected_rows do
        List.delete(selected_rows, id)
      else
        Enum.uniq([id | selected_rows])
      end

    new_last_selected_row_id = if(updated_selected_rows == [], do: nil, else: id)

    socket
    |> assign(:selected_rows, updated_selected_rows)
    |> assign(:last_selected_row_id, new_last_selected_row_id)
  end

  defp select_row(socket, id, :range) do
    selected_rows = socket.assigns.selected_rows
    anchor_id = socket.assigns.last_selected_row_id
    range_ids = range_ids_between(socket, anchor_id, id)

    updated_selected_rows =
      if range_ids == [] do
        Enum.uniq([id | selected_rows])
      else
        Enum.uniq(selected_rows ++ range_ids)
      end

    socket
    |> assign(:selected_rows, updated_selected_rows)
    |> assign(:last_selected_row_id, id)
  end

  defp range_ids_between(_socket, nil, _id), do: []

  defp range_ids_between(%{assigns: %{entries: %{entries: entries}}}, from_id, to_id) do
    ids = Enum.map(entries, & &1.id)
    from_idx = Enum.find_index(ids, &(&1 == from_id))
    to_idx = Enum.find_index(ids, &(&1 == to_id))

    if is_integer(from_idx) and is_integer(to_idx) do
      start_idx = min(from_idx, to_idx)
      end_idx = max(from_idx, to_idx)
      Enum.slice(ids, start_idx..end_idx)
    else
      []
    end
  end

  defp range_ids_between(_socket, _from_id, _to_id), do: []

  defp truthy?(value) when value in [true, "true", "1", 1], do: true
  defp truthy?(_value), do: false

  defp export_entries(export_name, socket) when is_binary(export_name) do
    case Enum.find(socket.assigns.listing.exports, &(to_string(&1.name) == export_name)) do
      nil -> {:noreply, Phoenix.LiveView.put_flash(socket, :error, gettext("This export is not available."))}
      selected_export -> export_entries(socket, selected_export)
    end
  end

  defp export_entries(socket, selected_export) do
    send(self(), {:toast, gettext("Exporting entries...")})
    schema = socket.assigns.schema
    context = schema.__modules__().context
    plural = schema.__naming__().plural

    {:ok, entries} =
      Brando.Authorization.Boundary.with_query_action(:export, schema, fn ->
        apply(context, :"list_#{plural}", [selected_export.query])
      end)

    headers = Enum.map(selected_export.fields, &to_string/1)

    rows =
      List.wrap([headers]) ++
        Enum.map(entries, fn entry ->
          for key <- selected_export.fields, do: Map.get(entry, key)
        end)

    csv_content = Brando.CSVParser.dump_to_iodata(rows)

    date =
      :timezone
      |> Brando.config()
      |> DateTime.now!()
      |> Calendar.strftime("%Y%m%d_%H%M%S")

    target_filename = "#{plural}_export_#{date}.csv"
    # Return the export only to this authenticated LiveView. Persisting a
    # predictable file below /media bypasses access checks on later downloads.
    download_path = "data:text/csv;charset=utf-8;base64," <> Base.encode64(IO.iodata_to_binary(csv_content))

    html = """
    #{Alert.escape(gettext("Download exports: "))}
    <a href="#{Alert.escape(download_path)}" download="#{Alert.escape(target_filename)}">
      #{Alert.escape(gettext("Download"))}
    </a>
    """

    {:noreply,
     push_event(socket, "b:alert", %{
       title: gettext("Download ready"),
       type: "info",
       html: html
     })}
  end

  # A listing opened as the menu links to it, without parameters or with
  # only its own query, opens with the person's default view
  # (`Brando.ListingViews`), once, when it connects: its URL is replaced with
  # the view's, and this render already shows it. A listing the person has
  # emptied themselves stays empty.
  defp maybe_open_default_view(%{schema: schema, uri: %URI{} = uri, current_user: user} = assigns, socket) do
    with false <- Map.has_key?(socket.assigns, :listing),
         true <- connected?(socket) and Map.get(assigns, :saved_views, true) and listing_view?(socket.view),
         %{} = listing <- Enum.find(schema.__listings__(), &(&1.name == Map.get(assigns, :listing, :default))),
         true <- as_linked?(uri, listing),
         %ListingView{} = view <- ListingViews.default_view(user, schema, listing.name) do
      url = SavedViews.view_url(uri.path, view, listing, schema)
      send(self(), {:open_listing_view, url})
      %URI{query: query} = URI.parse(url)

      assigns
      |> Map.put(:uri, %{uri | query: query})
      |> Map.put(:params, URI.decode_query(query || ""))
    else
      _ -> assigns
    end
  end

  defp maybe_open_default_view(assigns, _socket), do: assigns

  defp as_linked?(%URI{query: query}, _listing) when query in [nil, ""], do: true

  defp as_linked?(%URI{query: query}, %{query: listing_query}) when is_map(listing_query) do
    URI.decode_query(query) == URI.decode_query(BrandoAdmin.Menu.encode_listing_query(listing_query))
  end

  defp as_linked?(_uri, _listing), do: false

  # Only the listing LiveViews handle the message that patches the URL
  defp listing_view?(view) do
    Code.ensure_loaded?(view) and function_exported?(view, :__authorization_resource__, 0) and
      match?({:listing, _}, view.__authorization_resource__())
  end

  defp assign_defaults(socket, assigns) do
    schema = assigns.schema
    context = schema.__modules__().context
    singular = schema.__naming__().singular
    plural = schema.__naming__().plural
    listings = schema.__listings__()

    socket =
      socket
      |> assign(:uri, assigns.uri)
      |> assign(:params, assigns.params)
      |> assign(:current_user, assigns.current_user)
      |> assign(:extra_selection_actions, Map.get(assigns, :extra_selection_actions, []))
      |> assign(:hidden_filters, Map.get(assigns, :hidden_filters, []))
      |> assign(:column_header, Map.get(assigns, :column_header, []))
      |> assign(:empty_title, Map.get(assigns, :empty_title))
      |> assign(:empty_description, Map.get(assigns, :empty_description))
      |> assign(:saved_views?, Map.get(assigns, :saved_views, true))
      |> assign_new(:schema, fn -> schema end)
      |> assign_new(:context, fn -> context end)
      |> assign_new(:singular, fn -> singular end)
      |> assign_new(:plural, fn -> plural end)
      |> assign_new(:listings, fn -> listings end)
      |> assign_new(:soft_delete?, fn -> schema.has_trait(SoftDelete) end)
      |> assign_new(:status?, fn -> schema.has_trait(Status) end)
      |> assign_new(:alternates?, fn -> alternates_button?(schema) end)
      |> assign_new(:creator?, fn -> schema.has_trait(Creator) end)
      |> assign_new(:editor?, fn -> Brando.Blueprint.admin_editor?(schema) end)
      |> assign_new(:listing, fn ->
        listing_name = Map.get(assigns, :listing, :default)
        listing = Enum.find(listings, &(&1.name == listing_name))

        if !listing do
          raise "No listing `#{inspect(listing_name)}` found for `#{inspect(schema)}`"
        end

        listing
      end)

    socket
    |> assign_new(:sortable?, fn ->
      socket.assigns.listing.sortable && schema.has_trait(Sequenced) &&
        BrandoAdmin.Authorization.allowed?(:reorder, schema)
    end)
    |> assign_new(:permanent_delete?, fn ->
      socket.assigns.listing.default_actions && deletes_permanently?(socket.view)
    end)
  end

  # Delete permanently is the listing view's to handle, as its hooks decide
  # (`BrandoAdmin.LiveView.Listing.Hooks.deletes_permanently?/1`)
  defp deletes_permanently?(view),
    do:
      Code.ensure_loaded?(view) and function_exported?(view, :__deletes_permanently__, 0) and
        view.__deletes_permanently__()

  defp assign_filter(%{assigns: %{listing: %{filters: filters}}} = socket, _assigns) do
    assign_new(socket, :active_filter, fn -> List.first(filters) end)
  end

  # From the URL each time: a saved view or the browser's back button can
  # change the sort as well as the sort menu.
  defp assign_sort(%{assigns: %{listing: %{sorts: sorts}, params: params, schema: schema}} = socket) do
    assign(socket, :active_sort, active_sort(sorts, params, schema))
  end

  @doc """
  The sort the listing shows for the URL's `params`: the one `sort` names, or
  the one whose order is the URL's `order`, or the first. An `order` no sort
  has (a menu link carries the listing's `query.order`, which may be none of
  them) is the order the rows are in, so it is shown as it is: "Manual order"
  when it orders by `:sequence`, otherwise "Custom order", rather than as the
  first sort the rows are not in. An `order` that is not of `schema`'s fields
  is ignored, as the query ignores it.
  """
  def active_sort([], _params, _schema), do: nil

  def active_sort(sorts, params, schema) do
    case params["sort"] && Enum.find(sorts, &(to_string(&1.key) == params["sort"])) do
      nil -> find_active_sort(sorts, parse_order(params["order"], schema))
      sort -> sort
    end
  end

  defp find_active_sort(sorts, nil), do: List.first(sorts)

  defp find_active_sort(sorts, order) do
    Enum.find(sorts, fn sort -> Query.order_string_to_list(sort.order) == order end) || url_order(order)
  end

  # A string, or grouped by direction: `order[asc]=title`
  defp parse_order(nil, _schema), do: nil

  defp parse_order(order, schema) do
    case Query.resolve_order(order, schema) do
      {:ok, order} -> order
      :error -> nil
    end
  end

  defp url_order(order) do
    label =
      if Row.ordered_by_sequence?(%{order: order}),
        do: gettext("Manual order"),
        else: gettext("Custom order")

    %{key: nil, label: label, order: order}
  end

  defp assign_sort(socket, sort) do
    assign(socket, :active_sort, sort)
  end

  @decorate span("brando.list.assign_entries", schema: :schema)
  defp assign_entries(
         %{assigns: %{schema: schema, listing: listing, params: params, current_user: current_user}} = socket,
         _
       ) do
    {list_opts, entries} = list_entries(socket, params)
    content_language = current_user.config.content_language

    entries =
      entries
      |> decorate(listing.decorate, current_user)
      |> decorate(&Row.with_copy_languages/1)
      |> decorate(&put_translation_status(&1, schema, current_user))
      |> decorate(&put_trashed_by(&1, schema))

    Tracing.set_attributes(%{"brando.entry_count": entry_count(entries)})

    socket
    |> assign(:list_opts, list_opts)
    |> assign(:status_counts, Map.get(entries, :status_counts))
    |> assign(:entries, entries)
    |> assign(:content_language, content_language)
  end

  # The listing's URL with the text filter `filter_key` set to `query`, from
  # its first page. Built from the URL, as `params` may hold values a listing
  # view derived from it, such as the media libraries' folders.
  defp filter_url(%{assigns: %{uri: uri}}, filter_key, query) do
    params =
      (uri.query || "")
      |> URI.decode_query()
      |> Map.delete("page")
      |> Map.put("filter:#{filter_key}", query)

    listing_url(uri.path, params)
  end

  # The listing's query with the text filter `filter_key` set to `query`, from its first page
  defp filter_params(socket, filter_key, query) do
    socket.assigns.params
    |> Map.delete("page")
    |> Map.put("filter:#{filter_key}", query)
  end

  # The one entry the listing shows under `params`, if it has an editor the
  # user may open
  defp only_match(socket, params, query) do
    with false <- String.trim(query) == "",
         {_, %{entries: [entry], pagination_meta: %{total_entries: 1}}} <- list_entries(socket, params),
         true <- socket.assigns.editor?,
         :ok <- Brando.Authorization.Boundary.authorize(socket.assigns.current_user, :update, entry) do
      entry
    else
      _ -> nil
    end
  end

  # The listing's entries under the URL query `params`, as the context lists them
  defp list_entries(
         %{assigns: %{schema: schema, context: context, plural: plural, listing: listing, current_user: current_user}} =
           socket,
         params
       ) do
    content_language = current_user.config.content_language

    list_opts =
      listing
      |> build_list_opts(schema, content_language)
      |> params_to_list_opts(params, listing, schema)

    Tracing.set_attributes(%{"brando.list.limit": list_opts[:limit], "brando.list.offset": list_opts[:offset]})

    # "off" only overrides a switched-on default; the context never sees it.
    sanitized_list_opts = list_opts |> Listings.drop_switched_off(listing) |> sanitize_list_opts(listing)

    # The context's filter clauses may take the user (see `Brando.Query.filters/2`).
    # A listing with status filters also gets each status's count, in one query.
    context_opts =
      sanitized_list_opts
      |> Map.put(:current_user, current_user)
      |> then(&if socket.assigns.status?, do: Map.put(&1, :status_counts, true), else: &1)

    {:ok, entries} = apply(context, :"list_#{plural}", [context_opts])
    {list_opts, entries}
  end

  defp entry_count(%{entries: page}) when is_list(page), do: length(page)
  defp entry_count(entries) when is_list(entries), do: length(entries)
  defp entry_count(_entries), do: nil

  # Synchronized translations show each language version's open work, fetched
  # for the whole page at once. A version in the trash is not one to show; its
  # language is kept apart (`:translations_in_trash`), so the row's menu asks
  # before a new version replaces it.
  defp put_translation_status(entries, schema, user) do
    case Brando.Translations.listing_status(schema, entries, user) do
      status when map_size(status) == 0 ->
        entries

      status ->
        Enum.map(entries, fn entry ->
          {in_trash, shown} = Enum.split_with(status[entry.id] || [], & &1.in_trash)

          entry
          |> Map.put(:translation_status, status[entry.id] && shown)
          |> Map.put(:translations_in_trash, Enum.map(in_trash, &to_string(&1.language)))
        end)
    end
  end

  # Who moved each trashed entry there, from the activity log; the row
  # otherwise has only the last editor to go by.
  defp put_trashed_by(entries, schema) do
    ids = for %{deleted_at: deleted_at, id: id} <- entries, not is_nil(deleted_at), do: id

    case Brando.Activity.trashed_by(schema, ids) do
      by when map_size(by) == 0 -> entries
      by -> Enum.map(entries, &if(user = by[&1.id], do: Map.put(&1, :trashed_by, user), else: &1))
    end
  end

  # A paginated listing wraps the page in a map; decorate only the entries.
  defp decorate(entries, decorate, user \\ nil)
  defp decorate(entries, nil, _user), do: entries
  defp decorate(%{entries: page} = paginated, decorate, user), do: %{paginated | entries: decorate(page, decorate, user)}
  defp decorate(entries, decorate, user) when is_function(decorate, 2), do: decorate.(entries, user)
  defp decorate(entries, decorate, _user) when is_list(entries), do: decorate.(entries)

  # Text a user types is escaped for ilike. A select's or a toggle's value is
  # one the listing declared, compared as it is: escaped, `not_rejected` would
  # arrive as `not\_rejected`.
  defp sanitize_list_opts(%{filter: filters} = list_opts, listing) do
    exact = for %{type: type, key: key} <- listing.filters, type in [:boolean, :select], into: MapSet.new(), do: key

    sanitized_filters =
      Map.new(filters, fn {k, v} ->
        if MapSet.member?(exact, to_string(k)), do: {k, v}, else: {k, Query.sanitize_ilike_pattern(v)}
      end)

    Map.put(list_opts, :filter, sanitized_filters)
  end

  defp sanitize_list_opts(list_opts, _listing) do
    list_opts
  end

  defp build_list_opts(listing, schema, content_language) do
    %{paginate: true, limit: listing.limit}
    |> maybe_merge_listing_query(listing)
    |> Listings.merge_filter_defaults(listing)
    |> maybe_merge_content_language(schema, content_language)
    |> maybe_preload_creator(schema)
    |> maybe_preload_alternates(schema)
    |> preload_assets(schema)
    |> maybe_order_by(schema, listing)
  end

  defp maybe_merge_listing_query(query_params, listing) do
    # check if preload is a function
    listing_query_preloads = Brando.Utils.try_path(listing, [:query, :preload])

    preloads =
      cond do
        listing_query_preloads && is_function(listing_query_preloads) ->
          listing_query_preloads.()

        listing_query_preloads ->
          listing_query_preloads

        true ->
          []
      end

    query = put_in(listing.query, [:preload], preloads)

    Map.merge(query_params, query)
  end

  defp maybe_merge_content_language(query_params, schema, content_language) do
    if schema.has_trait(Brando.Trait.Translatable) do
      Brando.Utils.deep_merge(query_params, %{language: content_language})
    else
      query_params
    end
  end

  defp params_to_list_opts(list_opts, params, listing, schema) do
    Enum.reduce(params, list_opts, fn
      {"page", page_number}, new_list_opts ->
        page_number =
          page_number
          |> String.to_integer()
          |> Kernel.-(1)
          |> max(0)

        offset = Map.get(list_opts, :limit, 25) * page_number
        Map.put(new_list_opts, :offset, offset)

      {"limit", "0"}, new_list_opts ->
        Map.put(new_list_opts, :limit, 0)

      {"limit", limit}, new_list_opts ->
        Map.put(new_list_opts, :limit, String.to_integer(limit))

      {"sort", key}, new_list_opts ->
        case Enum.find(listing.sorts, &(to_string(&1.key) == key)) do
          nil -> new_list_opts
          sort -> Map.put(new_list_opts, :order, sort.order)
        end

      # Only the schema's own fields: anything else keeps the default sort
      {"order", order}, new_list_opts ->
        case Query.resolve_order(order, schema) do
          {:ok, order} -> Map.put(new_list_opts, :order, order)
          :error -> new_list_opts
        end

      {"status", value}, new_list_opts ->
        Map.put(new_list_opts, :status, String.to_existing_atom(value))

      {"filter:" <> filter_key, value}, %{filter: filters} = new_list_opts ->
        filter_atom = String.to_existing_atom(filter_key)
        filters = Map.put(filters, filter_atom, value)
        Map.put(new_list_opts, :filter, filters)

      {"filter:" <> filter_key, value}, new_list_opts ->
        filter_atom = String.to_existing_atom(filter_key)
        Map.put(new_list_opts, :filter, %{filter_atom => value})

      # Anything else in the URL (an old bookmark, a parameter the page uses
      # itself) is not the listing's
      _, new_list_opts ->
        new_list_opts
    end)
  end

  defp maybe_order_by(list_opts, schema, listing) do
    if listing.sorts == [] do
      if schema.has_trait(Sequenced) && !Map.get(list_opts, :order) do
        Map.put(list_opts, :order, [{:asc, :sequence}, {:desc, :inserted_at}])
      else
        list_opts
      end
    else
      # set the first sort as default
      first_sort = List.first(listing.sorts)
      Map.put(list_opts, :order, first_sort.order)
    end
  end

  defp maybe_preload_creator(list_opts, schema) do
    if schema.has_trait(Creator) do
      list_opts
      |> add_preload(creator: :avatar)
      |> add_preload(updated_by: :avatar)
    else
      list_opts
    end
  end

  # A synchronized schema lists its language versions with the translation
  # chips, so its rows leave out the alternates button that shows the same.
  defp alternates_button?(schema) do
    schema.has_trait(Translatable) and schema.has_alternates?() and not Brando.Translations.synchronized?(schema)
  end

  # The alternates button names each alternate by its identifier
  defp maybe_preload_alternates(list_opts, schema) do
    if alternates_button?(schema) do
      preloads =
        case Enum.uniq(schema.__absolute_url_preloads__() ++ schema.__identifier_preloads__()) do
          [] ->
            :alternate_entries

          extracted_preloads ->
            [alternate_entries: extracted_preloads]
        end

      add_preload(list_opts, preloads)
    else
      list_opts
    end
  end

  defp preload_assets(list_opts, schema) do
    preloads =
      schema
      |> Brando.Blueprint.Assets.__assets__()
      |> Enum.filter(&(&1.type == :image))
      |> Enum.map(& &1.name)

    add_preloads(list_opts, preloads)
  end

  defp add_preload(list_opts, preload) do
    Map.update(list_opts, :preload, [preload], fn preloads ->
      if preload in preloads, do: preloads, else: preloads ++ [preload]
    end)
  end

  defp add_preloads(list_opts, preloads) do
    Map.update(list_opts, :preload, preloads, fn existing_preloads ->
      Enum.uniq(existing_preloads ++ preloads)
    end)
  end

  defp update_status(%{status: current_status} = list_opts, status) when current_status == status do
    Map.delete(list_opts, :status)
  end

  defp update_status(%{status: _} = list_opts, status) do
    Map.put(list_opts, :status, status)
  end

  defp update_status(list_opts, status) do
    Map.put(list_opts, :status, status)
  end

  defp active_filters(assigns) do
    ~H"""
    <div class="active-filters">
      {gettext("Active filters")} &rarr;
      <button :for={{name, value} <- @active_filters} :key={name} class="filter" phx-click={@delete} phx-value-filter={name}>
        <div class="icon-wrapper"><.icon name="circle-x" /></div>
        {filter_chip(@schema, @filters, name, value)}
      </button>
    </div>
    """
  end

  # The filters to show as chips: not hidden, and changed from where they rest.
  defp display_filters(filters, listing_filters, hidden) do
    filters
    |> Map.drop(hidden)
    |> Enum.reject(fn {key, value} ->
      case Enum.find(listing_filters, &(to_string(&1.key) == to_string(key))) do
        nil -> false
        filter -> resting?(filter, value)
      end
    end)
    |> Map.new()
  end

  # A filter reads by its label: a switched-on toggle as the label alone, any
  # other filter as "Label: value". Keys the listing does not declare keep
  # their key.
  defp filter_chip(schema, filters, name, value) do
    case Enum.find(filters, &(to_string(&1.key) == to_string(name))) do
      %{type: :boolean} = filter when value in [true, "true"] -> label(schema, filter)
      %{type: :boolean} = filter when value in [false, "false"] -> "#{label(schema, filter)}: #{gettext("no")}"
      %{type: :boolean} = filter -> "#{label(schema, filter)}: #{gettext("off")}"
      %{} = filter -> "#{label(schema, filter)}: #{value}"
      nil -> "#{name}: #{inspect(value)}"
    end
  end

  defp label(schema, filter), do: schema |> g(filter.label) |> Phoenix.HTML.safe_to_string()

  # Pagination button component
  attr :page_number, :integer, required: true
  attr :current_page, :integer, required: true
  attr :change_page, :any, required: true

  def pagination_button(assigns) do
    ~H"""
    <button
      type="button"
      class={[@page_number == @current_page && "active"]}
      phx-click={@change_page}
      phx-value-page={@page_number - 1}
    >
      {@page_number}
    </button>
    """
  end

  @page_sizes [25, 50]

  # The page sizes to offer: 25, 50 and the listing's own if it is another,
  # then All (0).
  defp page_size_options(page_size) do
    sizes = if page_size in [0 | @page_sizes], do: @page_sizes, else: Enum.sort([page_size | @page_sizes])
    Enum.map(sizes, &{to_string(&1), &1}) ++ [{gettext("All"), 0}]
  end

  defp pagination(
         %{
           pagination_meta: %{
             page_size: page_size,
             current_page: current_page,
             total_entries: total_entries,
             total_pages: total_pages
           },
           change_page: change_page,
           change_limit: change_limit
         } = assigns
       ) do
    showing_start = get_showing_start(page_size, current_page)
    showing_end = get_showing_end(page_size, current_page, total_entries)
    has_entries = total_entries > 0
    page_numbers = page_window(current_page, total_pages)

    assigns =
      assigns
      |> assign(:change_page, change_page)
      |> assign(:change_limit, change_limit)
      |> assign(:current_page, current_page)
      |> assign(:total_entries, total_entries)
      |> assign(:page_size, page_size)
      |> assign(:page_size_options, page_size_options(page_size))
      |> assign(:has_entries, has_entries)
      |> assign(:showing_start, showing_start)
      |> assign(:showing_end, showing_end)
      |> assign(:page_numbers, page_numbers)
      |> assign(:total_pages, total_pages)

    ~H"""
    <footer class="pagination" data-testid="listing-footer">
      <div class="pagination-summary">
        <span class="pagination-count" data-testid="listing-count">
          {ngettext("%{count} entry", "%{count} entries", @total_entries)}
        </span>
        <span :if={@total_pages > 1} class="pagination-range" data-testid="listing-range">
          {gettext("%{first}–%{last} of %{total}", first: @showing_start, last: @showing_end, total: @total_entries)}
        </span>
      </div>
      <nav :if={@total_pages > 1} class="pagination-buttons" aria-label={gettext("Pages")}>
        <button
          type="button"
          class="pagination-step"
          aria-label={gettext("Previous page")}
          disabled={@current_page <= 1}
          phx-click={@change_page}
          phx-value-page={@current_page - 2}
        >
          <.icon name="chevron-left" />
        </button>
        <%= for {page_number, index} <- Enum.with_index(@page_numbers) do %>
          <span :if={page_number == :gap} :key={"gap-#{index}"} class="pagination-gap" aria-hidden="true">…</span>
          <.pagination_button
            :if={page_number != :gap}
            :key={page_number}
            page_number={page_number}
            current_page={@current_page}
            change_page={@change_page}
          />
        <% end %>
        <button
          type="button"
          class="pagination-step"
          aria-label={gettext("Next page")}
          disabled={@current_page >= @total_pages}
          phx-click={@change_page}
          phx-value-page={@current_page}
        >
          <.icon name="chevron-right" />
        </button>
      </nav>
      <%!-- The page size lives in the URL, so a reconnect has nothing to recover. --%>
      <form
        :if={@has_entries}
        id={"#{@id}-limit-form"}
        class="pagination-limit"
        phx-change={@change_limit}
        phx-auto-recover="ignore"
      >
        <label for={"#{@id}-limit"}>{gettext("Per page")}</label>
        <select id={"#{@id}-limit"} name="limit" class="admin-select">
          <option
            :for={{label, size} <- @page_size_options}
            :key={size}
            value={size}
            selected={size == @page_size}
          >
            {label}
          </option>
        </select>
      </form>
    </footer>
    """
  end

  @doc """
  The pages to offer: the first and the last, and the current one with two on
  each side. A skipped run shows as `:gap`, unless it is a single page, which
  is shown instead.
  """
  def page_window(_current, total) when total <= 7, do: Enum.to_list(1..max(total, 1)//1)

  def page_window(current, total) do
    [1, total | Enum.to_list(max(current - 2, 1)..min(current + 2, total))]
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.chunk_every(2, 1)
    |> Enum.flat_map(fn
      [a, b] when b - a == 2 -> [a, a + 1]
      [a, b] when b - a > 2 -> [a, :gap]
      [a | _] -> [a]
    end)
  end

  # Helper functions for pagination
  defp get_showing_start(page_size, current_page) do
    page_size * current_page - page_size + 1
  end

  defp get_showing_end(page_size, current_page, total_entries) do
    showing_end = min(page_size * current_page, total_entries)
    # If showing_end is 0 and we have entries, show the total
    if showing_end == 0 and total_entries > 0, do: total_entries, else: showing_end
  end

  # Filter input component
  attr :filter, :map, required: true
  attr :active_filter, :map, required: true
  attr :schema, :atom, required: true
  attr :update_filter, :any, required: true
  attr :submit_filter, :any, required: true
  attr :next_filter_key, :any, required: true
  attr :filters_count, :integer, required: true

  def filter_input(assigns) do
    ~H"""
    <div class={[
      "filter",
      @filter.key == @active_filter.key && "visible"
    ]}>
      <button class="filter-key" phx-click={@next_filter_key}>
        <span>
          {g(@schema, @filter.label)}
          <%= if @filters_count > 1 do %>
            &darr;
          <% end %>
        </span>
      </button>
      <.form
        id={"listing-filter-form-#{@schema}-#{@filter.key}"}
        for={%{}}
        as={:filter_form}
        phx-auto-recover="ignore"
        phx-change={@update_filter}
        phx-submit={@submit_filter}
      >
        <input
          id={"listing-filter-#{@filter.key}"}
          type="text"
          name="q"
          value=""
          placeholder={gettext("Filter")}
          aria-label={gettext("Filter by %{field}", field: Phoenix.HTML.safe_to_string(g(@schema, @filter.label)))}
          autocomplete="off"
          phx-debounce="300"
        />
        <input type="hidden" name="filter" value={@active_filter.key} />
      </.form>
    </div>
    """
  end

  # Helper functions for filter types
  defp text_filters(filters), do: Enum.filter(filters, &(&1.type == :text))
  defp advanced_filters(filters), do: Enum.filter(filters, &(&1.type in [:boolean, :select]))

  defp resolve_options(filter, opts) do
    cond do
      is_function(filter.options) ->
        filter.options.(opts)

      is_list(filter.options) and filter.options != [] ->
        Enum.map(filter.options, &{&1.label, &1.value})

      true ->
        []
    end
  end

  defp get_filter_value(list_opts, filter_key) do
    list_opts
    |> Map.get(:filter, %{})
    |> Map.get(String.to_existing_atom(filter_key), nil)
  end

  # Advanced filters bar component
  attr :advanced_filters, :list, required: true
  attr :has_active_advanced_filters?, :boolean, required: true
  attr :schema, :atom, required: true
  attr :list_opts, :map, required: true
  attr :content_language, :string, required: true
  attr :toggle_boolean_filter, :any, required: true
  attr :update_select_filter, :any, required: true
  attr :reset_filters, :any, required: true

  def advanced_filters_bar(assigns) do
    ~H"""
    <form :if={@advanced_filters != []} class="advanced-filters-bar">
      <%= for filter <- @advanced_filters do %>
        <%= case filter.type do %>
          <% :boolean -> %>
            <.boolean_filter
              filter={filter}
              schema={@schema}
              list_opts={@list_opts}
              toggle_filter={@toggle_boolean_filter}
            />
          <% :select -> %>
            <.select_filter
              filter={filter}
              schema={@schema}
              list_opts={@list_opts}
              content_language={@content_language}
              update_filter={@update_select_filter}
            />
        <% end %>
      <% end %>
      <button
        :if={@has_active_advanced_filters?}
        type="button"
        class="reset-filters-btn"
        phx-click={@reset_filters}
      >
        {gettext("Reset filters")}
      </button>
    </form>
    """
  end

  # Active means changed from where the filter rests when untouched.
  defp has_active_advanced_filters?(list_opts, filters) do
    Enum.any?(filters, fn f ->
      filter_atom = String.to_existing_atom(f.key)
      value = Map.get(list_opts[:filter] || %{}, filter_atom)
      not resting?(f, value)
    end)
  end

  defp resting?(filter, value) do
    blank = &(&1 in [nil, ""])
    resting = Listings.resting_value(filter)
    if blank.(resting), do: blank.(value), else: to_string(value) == to_string(resting)
  end

  # Boolean filter component (toggle switch)
  attr :filter, :map, required: true
  attr :schema, :atom, required: true
  attr :list_opts, :map, required: true
  attr :toggle_filter, :any, required: true

  def boolean_filter(assigns) do
    filter_key = assigns.filter.key
    current_value = get_filter_value(assigns.list_opts, filter_key)
    is_active = current_value == "true"

    assigns =
      assigns
      |> assign(:is_active, is_active)
      |> assign(:filter_key, filter_key)

    ~H"""
    <div class={["tiny-toggle-wrapper", "boolean-filter", @is_active && "active"]}>
      <label class="switch small">
        <input
          type="checkbox"
          checked={@is_active}
          phx-click={@toggle_filter}
          phx-value-filter={@filter_key}
        />
        <div class="slider round"></div>
        <span class="tiny-toggle-label">{g(@schema, @filter.label)}</span>
      </label>
    </div>
    """
  end

  # Select filter component (dropdown)
  attr :filter, :map, required: true
  attr :schema, :atom, required: true
  attr :list_opts, :map, required: true
  attr :content_language, :string, required: true
  attr :update_filter, :any, required: true

  def select_filter(assigns) do
    filter_key = assigns.filter.key
    current_value = get_filter_value(assigns.list_opts, filter_key)
    options = resolve_options(assigns.filter, %{language: assigns.content_language})

    assigns =
      assigns
      |> assign(:current_value, current_value)
      |> assign(:filter_key, filter_key)
      |> assign(:resolved_options, options)

    ~H"""
    <div class="list-filter-select">
      <label class="filter-label">{g(@schema, @filter.label)}</label>
      <select
        name={"filter[#{@filter_key}]"}
        phx-change={@update_filter}
      >
        <%= for {label, value} <- @resolved_options do %>
          <option
            value={value || ""}
            selected={to_string(value) == @current_value || (is_nil(value) && is_nil(@current_value))}
          >
            {label}
          </option>
        <% end %>
      </select>
    </div>
    """
  end

  # Export button component
  attr :exports, :list, required: true
  attr :schema, :atom, required: true
  attr :select_export, :any, required: true

  def export_dropdown(assigns) do
    ~H"""
    <div :if={@exports != [] && BrandoAdmin.Authorization.allowed?(:export, @schema)} class="exports">
      {gettext("Export")}
      <CircleDropdown.render id="listing-exports-dropdown">
        <button
          :for={export <- @exports}
          :key={export.name}
          type="button"
          class="menu-item"
          phx-value-name={export.name}
          phx-click={@select_export}
        >
          {g(@schema, export.label)} <span class="menu-item-hint">{export.type}</span>
        </button>
      </CircleDropdown.render>
    </div>
    """
  end

  defp tools(assigns) do
    # Only show text filters in the header tools area
    all_filters = assigns.listing.filters
    txt_filters = text_filters(all_filters)
    adv_filters = advanced_filters(all_filters)

    assigns =
      assigns
      |> assign(:active_filter, assigns.active_filter)
      |> assign(:active_sort, assigns.active_sort)
      |> assign(:list_opts, assigns.list_opts)
      |> assign(:display_filters, display_filters(assigns.list_opts[:filter] || %{}, all_filters, assigns.hidden_filters))
      |> assign(:advanced_filters, adv_filters)
      |> assign(:has_active_advanced_filters?, has_active_advanced_filters?(assigns.list_opts, adv_filters))
      |> assign_new(:has_status?, fn -> assigns.schema.has_trait(Brando.Trait.Status) end)
      |> assign_new(:schema, fn -> assigns.schema end)
      |> assign_new(:listing, fn -> assigns.listing end)
      |> assign_new(:update_sort, fn -> assigns.update_sort end)
      |> assign_new(:update_filter, fn -> assigns.update_filter end)
      |> assign_new(:submit_filter, fn -> assigns.submit_filter end)
      |> assign_new(:delete_filter, fn -> assigns.delete_filter end)
      |> assign_new(:update_status, fn -> assigns.update_status end)
      |> assign_new(:next_filter_key, fn -> assigns.next_filter_key end)
      |> assign_new(:statuses, fn -> get_statuses(assigns.schema) end)
      |> assign_new(:filters, fn -> txt_filters end)
      |> assign_new(:sorts, fn -> assigns.listing.sorts end)
      |> assign_new(:sortable?, fn -> false end)

    ~H"""
    <div class={[
      "list-tools-wrapper",
      @display_filters != %{} && "has-active-filters",
      @advanced_filters != [] && "has-advanced-filters"
    ]}>
      <div class="list-tools">
        <%= if @has_status? do %>
          <div class="statuses">
            <.status
              :for={status <- @statuses}
              :key={status}
              status={status}
              count={@status_counts && @status_counts[status]}
              list_opts={@list_opts}
              on_update_status={@update_status}
            />
          </div>
        <% end %>

        <div class="filters">
          <.filter_input
            :for={filter <- @filters}
            :key={filter.key}
            filter={filter}
            active_filter={@active_filter}
            schema={@schema}
            update_filter={@update_filter}
            submit_filter={@submit_filter}
            next_filter_key={@next_filter_key}
            filters_count={Enum.count(@filters)}
          />
        </div>

        <.export_dropdown exports={@exports} schema={@schema} select_export={@select_export} />
      </div>
      <.advanced_filters_bar
        advanced_filters={@advanced_filters}
        has_active_advanced_filters?={@has_active_advanced_filters?}
        schema={@schema}
        list_opts={@list_opts}
        content_language={@content_language}
        toggle_boolean_filter={@toggle_boolean_filter}
        update_select_filter={@update_select_filter}
        reset_filters={@reset_filters}
      />
      <div class="list-filters-and-sorts">
        <.sorts
          :if={@sorts != []}
          active_sort={@active_sort}
          sorts={@sorts}
          sortable?={@sortable?}
          schema={@schema}
          on_update={@update_sort}
        />
        <.live_component
          :if={@saved_views?}
          module={SavedViews}
          id={"listing-#{@listing.name}-views"}
          schema={@schema}
          listing={@listing}
          uri={@uri}
          params={@params}
          current_user={@current_user}
          active_sort={@active_sort}
        />
      </div>
    </div>
    <.active_filters
      :if={@display_filters != %{}}
      active_filters={@display_filters}
      filters={@listing.filters}
      schema={@schema}
      delete={@delete_filter}
    />
    """
  end

  attr :active_sort, :map, required: true
  attr :sorts, :list, required: true
  attr :schema, :atom, required: true
  attr :on_update, :any, required: true
  attr :sortable?, :boolean, default: false

  # A sortable list's rows can only be dragged under a sort that shows their
  # stored order, so that sort says so where the editor picks it.
  def sorts(assigns) do
    ~H"""
    <div class="sorts">
      <span class="sorts-label">{gettext("Sort by")}</span>
      <.simple_dropdown id="sorts-dropdown" label={g(@schema, @active_sort.label)}>
        <:options>
          <li :for={sort <- @sorts} :key={sort.key}>
            <button
              type="button"
              class={["menu-item", @active_sort && sort.key == @active_sort.key && "is-selected"]}
              phx-click={@on_update}
              phx-value-sort_key={sort.key}
            >
              <span>
                {g(@schema, sort.label)}
                <small :if={@sortable? && Row.ordered_by_sequence?(sort)}>
                  {gettext("Rows can be dragged in this order")}
                </small>
              </span>
            </button>
          </li>
        </:options>
      </.simple_dropdown>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, default: gettext("Select")
  slot :options, required: true

  def simple_dropdown(assigns) do
    assigns = assign(assigns, :label, assigns.label)

    ~H"""
    <div class="simple-dropdown wrapper">
      <button
        class="simple-dropdown-button"
        data-testid="simple-dropdown-button"
        type="button"
        phx-click={toggle_dropdown("##{@id}")}
        phx-click-away={hide_dropdown("##{@id}")}
      >
        <span>{@label}</span><.icon name="chevron-down" class="dropdown-chevron" />
      </button>
      <ul data-testid="simple-dropdown-content" class="simple-dropdown-content hidden" id={@id}>
        {render_slot(@options, @id)}
      </ul>
    </div>
    """
  end

  attr :status, :atom, required: true
  attr :count, :integer, default: nil, doc: "entries with this status, under the listing's other filters"
  attr :on_update_status, :any, required: true
  attr :list_opts, :list, required: true

  def status(assigns) do
    rendered_status_label = render_status_label(assigns.status)
    active_class = active_status_class(assigns.list_opts, assigns.status)

    assigns =
      assigns
      |> assign(:active_class, active_class)
      |> assign(:rendered_status_label, rendered_status_label)

    ~H"""
    <button
      phx-click={@on_update_status}
      phx-value-status={@status}
      aria-pressed={to_string(@active_class != "")}
      class={[
        "status",
        @active_class,
        @count == 0 && "is-empty"
      ]}
      type="button"
    >
      <svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 12 12">
        <circle class={@status} r="6" cy="6" cx="6" />
      </svg>
      <span class="label">{@rendered_status_label}</span>
      <span :if={@count && @count > 0} class="pill-tabs-count status-count">{@count}</span>
    </button>
    """
  end

  def entries(assigns) do
    assigns = assign_new(assigns, :empty, fn -> nil end)

    ~H"""
    <div
      id={"sortable-#{@listing_name}"}
      data-target={@target}
      class="sort-container"
      phx-hook="Brando.Sortable"
      data-sortable-id={"content_listing|#{@listing_name}"}
      data-sortable-handle=".sequence-handle"
      data-sortable-offset={@pagination_meta.offset}
      data-sortable-selector=".list-row"
    >
      <%= if Enum.empty?(@entries) do %>
        {render_slot(@empty)}
      <% end %>
      <%= for entry <- @entries do %>
        {render_slot(@inner_block, entry)}
      <% end %>
    </div>
    """
  end

  defp get_duplication_langs(_, false), do: []

  defp get_duplication_langs(content_language, true) do
    Brando.Languages.languages()
    |> Enum.map(& &1[:value])
    |> Enum.reject(&(&1 == content_language))
  end

  @doc """
  The selection actions `user` may use: a declared action can be limited with
  `visible: fn user -> … end`.
  """
  def visible_actions(actions, user) do
    Enum.filter(actions, fn action ->
      case Map.get(action, :visible) do
        visible when is_function(visible, 1) -> visible.(user)
        _ -> true
      end
    end)
  end

  defp confirm_text(schema, confirm) when is_binary(confirm) do
    {:safe, text} = g(schema, confirm)
    text
  end

  defp confirm_text(_schema, _confirm), do: false

  defp delete_selected_confirm(Brando.Forms.Form) do
    gettext("Deleting the last language of a form also deletes its submissions. This can't be undone.")
  end

  # Brando.Pages.delete_page/3's default for the fragments, which a bulk
  # delete has no dialog to ask about
  defp delete_selected_confirm(Brando.Pages.Page) do
    gettext(
      "The fragments of the pages deleted move to the nearest page above them that is not deleted, or to the homepage in their language. With neither, they stay on the site with no page."
    )
  end

  defp delete_selected_confirm(_schema), do: false

  # Selection action button component
  attr :id, :string, default: nil
  attr :event, :any, required: true
  attr :encoded_ids, :string, required: true
  attr :language, :string, default: nil
  attr :confirm, :any, default: false
  attr :confirm_title, :string, default: nil
  attr :confirm_label, :string, default: nil
  attr :destructive, :boolean, default: false, doc: "the dialog's confirm button is red, and Cancel takes the focus"
  attr :danger, :boolean, default: false, doc: "a row that destroys something (`menu-item--danger`)"
  slot :inner_block, required: true

  def selection_action_button(%{confirm: confirm} = assigns) when is_binary(confirm) do
    # ConfirmClick runs the event after the dialog; the ids go with it
    assigns =
      assign(
        assigns,
        :confirm_event,
        if(is_binary(assigns.event), do: JS.push(assigns.event, value: %{ids: assigns.encoded_ids}), else: assigns.event)
      )

    ~H"""
    <button
      id={@id}
      type="button"
      class={["menu-item", @danger && "menu-item--danger"]}
      phx-hook="Brando.ConfirmClick"
      phx-confirm-click-message={@confirm}
      phx-confirm-click-title={@confirm_title}
      phx-confirm-click-confirm={@confirm_label}
      phx-confirm-click-destructive={@destructive}
      phx-confirm-click={@confirm_event}
      phx-value-ids={@encoded_ids}
    >
      {render_slot(@inner_block)}
    </button>
    """
  end

  def selection_action_button(assigns) do
    ~H"""
    <button
      class={["menu-item", @danger && "menu-item--danger"]}
      phx-click={@event}
      phx-value-ids={@encoded_ids}
      {%{phx_value_language: @language} |> filter_nil_attrs()}
    >
      {render_slot(@inner_block)}
    </button>
    """
  end

  # Helper function to filter out nil attributes
  defp filter_nil_attrs(attrs) do
    attrs
    |> Enum.filter(fn {_, v} -> not is_nil(v) end)
    |> Enum.into(%{})
  end

  attr :content_language, :string, required: true
  attr :schema, :atom, required: true
  attr :selected_rows, :list, required: true
  attr :selection_actions, :list, required: true
  attr :target, :any, required: true
  attr :trash?, :boolean, default: false, doc: "the selection is in the trash: its delete is Delete permanently"

  attr :permanent_delete?, :boolean,
    default: false,
    doc: "the listing offers Delete permanently (`default_actions`, and its view handles it)"

  attr :selection_trashed_at, :map, default: %{}, doc: "each selected row's `deleted_at`, as shown"

  def selected_rows(assigns) do
    ctx = assigns.schema.__modules__().context
    singular = assigns.schema.__naming__().singular

    has_duplicate_fn? = {:"duplicate_#{singular}", 2} in ctx.__info__(:functions)
    duplicate_langs? = assigns.schema.has_trait(Brando.Trait.Translatable) && has_duplicate_fn?

    assigns =
      assigns
      |> assign(:encoded_selected_rows, Jason.encode!(assigns.selected_rows))
      |> assign(
        :encoded_trashed_rows,
        Jason.encode!(for id <- assigns.selected_rows, do: %{id: id, deleted_at: assigns.selection_trashed_at[id]})
      )
      |> assign(:selected_rows_count, Enum.count(assigns.selected_rows))
      |> assign(
        :duplicate_langs,
        get_duplication_langs(assigns.content_language, duplicate_langs?)
      )

    ~H"""
    <div class={[
      "selected-rows",
      @selected_rows == [] && "hidden"
    ]}>
      <div class="clear-selection">
        <button phx-click="clear_selection" phx-target={@target} type="button" class="selection-clear">
          {gettext("Clear selection")}
        </button>
      </div>
      <div class="selection-actions">
        <span class="selection-count"><strong>{@selected_rows_count}</strong>{gettext("Selected")}</span>
        <div id="selected_rows_dropdown" class="circle-dropdown wrapper">
          <button
            class="circle-dropdown-button"
            data-testid="circle-dropdown-button"
            phx-click={toggle_dropdown("#selected-actions-dropdown-content")}
            phx-click-away={hide_dropdown("#selected-actions-dropdown-content")}
            type="button"
          >
            {gettext("Actions")}<.icon name="chevron-up" />
          </button>
          <ul
            data-testid="circle-dropdown-content"
            class="dropdown-content hidden over"
            id="selected-actions-dropdown-content"
          >
            <%= for lang <- @duplicate_langs do %>
              <.selection_action_button
                event="duplicate_selected_to_language"
                language={lang}
                encoded_ids={@encoded_selected_rows}
              >
                {gettext("Duplicate selected to")} [{String.upcase(lang)}]
              </.selection_action_button>
            <% end %>
            <.selection_action_button
              :if={!@trash? && BrandoAdmin.Authorization.allowed?(:delete, @schema)}
              id="selection-action-delete"
              event="delete_selected"
              confirm={delete_selected_confirm(@schema)}
              encoded_ids={@encoded_selected_rows}
              danger
            >
              {gettext("Delete selected")}
            </.selection_action_button>
            <.selection_action_button
              :if={@trash? && @permanent_delete? && BrandoAdmin.Authorization.allowed?(:delete, @schema)}
              id="selection-action-delete-permanently"
              event={JS.push("delete_selected_permanently", value: %{entries: @encoded_trashed_rows})}
              confirm={gettext("Their revisions and notes are deleted with them. This can't be undone.")}
              confirm_title={
                ngettext("Delete 1 entry permanently?", "Delete %{count} entries permanently?", @selected_rows_count)
              }
              confirm_label={gettext("Delete permanently")}
              encoded_ids={@encoded_selected_rows}
              destructive
              danger
            >
              {gettext("Delete permanently")}
            </.selection_action_button>
            <%= for {%{event: event, label: label} = action, idx} <- Enum.with_index(@selection_actions) do %>
              <.selection_action_button
                id={"selection-action-#{idx}"}
                event={event}
                confirm={confirm_text(@schema, Map.get(action, :confirm))}
                encoded_ids={@encoded_selected_rows}
              >
                {g(@schema, label)}
              </.selection_action_button>
            <% end %>
          </ul>
        </div>
      </div>
    </div>
    """
  end

  @translation_steps [:duplicating, :fetching, :collecting, :translating, :applying, :rendering, :complete]

  attr :dialog, :map, required: true
  attr :target, :any, required: true

  def translation_dialog(assigns) do
    current_step = assigns.dialog.step
    entry_url = assigns.dialog.entry_url
    language = Map.get(assigns.dialog, :language)

    error = translation_error(current_step)
    step_atom = translation_step_atom(current_step)
    steps = Enum.map(@translation_steps, &{&1, translation_step_status(&1, step_atom, error)})

    assigns =
      assigns
      |> assign(:steps, steps)
      |> assign(:error, error)
      |> assign(:entry_url, entry_url)
      |> assign(:language, language)
      |> assign(:complete?, step_atom == :complete)

    ~H"""
    <div class="translation-dialog-backdrop">
      <div class="translation-dialog">
        <header class="translation-dialog-header">
          <.icon name="sparkles" />
          <%= if @complete? do %>
            {gettext("Translation complete!")}
          <% else %>
            {gettext("Translating entry")}
          <% end %>
        </header>
        <div class="translation-dialog-steps">
          <div :for={{step, status} <- @steps} :key={step} class={["translation-step", "step-#{status}"]}>
            <span class="translation-step-icon">
              <%= case status do %>
                <% :done -> %>
                  <.icon name="circle-check" />
                <% :active -> %>
                  <span class="spinner" />
                <% :error -> %>
                  <.icon name="circle-x" />
                <% :pending -> %>
                  <span class="pending-dot" />
              <% end %>
            </span>
            <span class="translation-step-label">{step_label(step)}</span>
          </div>
        </div>
        <div :if={@error} class="translation-dialog-error">
          {gettext("Translation failed:")} {@error}
        </div>
        <footer class="translation-dialog-footer">
          <a :if={@complete? and @entry_url} href={@entry_url} class="translation-dialog-link">
            {gettext("Open translated entry")} &rarr;
          </a>
          <button type="button" phx-click="close_translation_dialog" phx-target={@target}>
            {gettext("Close")}
          </button>
        </footer>
      </div>
    </div>
    """
  end

  defp step_label(:duplicating), do: gettext("Duplicating entry...")
  defp step_label(:fetching), do: gettext("Fetching entry...")
  defp step_label(:collecting), do: gettext("Collecting content...")
  defp step_label(:translating), do: gettext("Translating content...")
  defp step_label(:applying), do: gettext("Applying translations...")
  defp step_label(:rendering), do: gettext("Re-rendering entry...")
  defp step_label(:complete), do: gettext("Complete!")

  defp translation_error({:error, reason}), do: reason
  defp translation_error(_step), do: nil

  defp translation_step_atom(current_step) do
    case current_step do
      {:translating, _, _} -> :translating
      {:error, _} -> :error
      atom -> atom
    end
  end

  defp translation_step_status(step, step_atom, error) when error in [nil, false] do
    cond do
      step == step_atom && step == :complete -> :done
      step == step_atom -> :active
      step_reached?(step, step_atom) -> :done
      true -> :pending
    end
  end

  defp translation_step_status(step, step_atom, _error) do
    cond do
      step_reached?(step, step_atom) -> :done
      step == step_atom -> :error
      true -> :pending
    end
  end

  defp step_reached?(step, current) do
    step_idx = Enum.find_index(@translation_steps, &(&1 == step))
    current_idx = Enum.find_index(@translation_steps, &(&1 == current))
    step_idx != nil and current_idx != nil and step_idx < current_idx
  end

  defp get_statuses(schema) do
    soft_delete? = schema.has_trait(SoftDelete)

    if soft_delete? do
      [:published, :disabled, :draft, :pending, :deleted]
    else
      [:published, :disabled, :draft, :pending]
    end
  end

  defp active_status_class(list_opts, status) do
    if active_status?(list_opts, status) do
      " active"
    else
      ""
    end
  end

  defp active_status?(%{status: current_status}, status) when current_status == status, do: true
  defp active_status?(_, _), do: false

  defp render_status_label(:disabled), do: gettext("Deactivated")
  defp render_status_label(:draft), do: gettext("Draft")
  defp render_status_label(:pending), do: gettext("Pending")
  defp render_status_label(:published), do: gettext("Published")
  defp render_status_label(:deleted), do: gettext("Deleted")
end
