defmodule BrandoAdmin.Hooks do
  @moduledoc false
  use Gettext, backend: Brando.Gettext

  import Phoenix.Component
  import Phoenix.LiveView

  alias BrandoAdmin.Components.Form.WorkingCopy

  def on_mount(:urls, _, %{"user_token" => token}, socket) do
    socket =
      socket
      |> assign_current_user(token)
      |> attach_hook(:params, :handle_params, &handle_params/3)
      |> attach_hook(:form_presence, :handle_info, &handle_info/2)
      |> attach_hook(:content_language, :handle_info, &handle_content_language/2)

    {:cont, socket}
  end

  def on_mount(:urls, _params, _session, socket) do
    {:cont, socket}
  end

  def assign_current_user(socket, token) do
    assign_new(socket, :current_user, fn ->
      Brando.Users.get_user_by_session_token(token)
    end)
  end

  def set_admin_locale(%{assigns: %{current_user: user}} = socket) do
    Gettext.put_locale(to_string(user.language))
    socket
  end

  def handle_params(params, url, %{assigns: %{current_user: user}} = socket) when not is_nil(user) do
    uri = URI.parse(url)
    user_id = user.id

    socket =
      socket
      |> assign(:params, params)
      |> assign(:uri, uri)
      |> default_page_title(uri, user)

    if connected?(socket) do
      # A view can be present at another view's URL: the frontend editor
      # tracks itself at the admin form of the entry it edits (see
      # `BrandoAdmin.FrontendEdit.EditorLive`).
      path = socket.assigns[:presence_path] || present_at(socket, uri.path)
      topic = Brando.Tenant.Topic.scoped("url:#{path}")
      previous = socket.assigns[:previous_presence_path]

      if previous && previous != path do
        Brando.presence().untrack_url(previous, user_id)
        Phoenix.PubSub.unsubscribe(Brando.pubsub(), socket.assigns.presence_topic)
      end

      socket =
        if previous == path do
          socket
        else
          Phoenix.PubSub.subscribe(Brando.pubsub(), topic)
          Brando.presence().track_url(path, user_id, socket.assigns[:presence_meta] || %{})
          # A new meta has no active field, and a write still pending was
          # for the page left (see `LiveView.Form.Hooks`).
          Process.delete(:brando_active_field_written)
          Process.delete(:brando_active_field_write)
          assign_uri_presences(socket, topic)
        end

      {:cont, assign(socket, previous_uri: uri, previous_presence_path: path, presence_topic: topic)}
    else
      {:cont, socket}
    end
  end

  def handle_params(params, url, socket) do
    uri = URI.parse(url)

    socket =
      socket
      |> assign(:params, params)
      |> assign(:uri, uri)

    {:cont, socket}
  end

  # A screen without a title of its own takes the name of its menu item, so
  # the browser tab doesn't just say "Admin". Screens that set `:page_title`
  # (listings, forms) keep theirs.
  defp default_page_title(%{assigns: %{page_title: title}} = socket, _uri, _user) when not is_nil(title),
    do: socket

  defp default_page_title(socket, %URI{path: path}, user) when is_binary(path) do
    case menu_title(BrandoAdmin.Menu.get_menu(user, socket.assigns[:current_site]), path) do
      nil -> socket
      title -> assign(socket, :page_title, title)
    end
  end

  defp default_page_title(socket, _uri, _user), do: socket

  @doc false
  # The name of the menu item whose URL is `path`, or, failing that, the
  # item whose URL is the longest leading part of it ("/admin" only matches
  # itself).
  def menu_title(sections, path) do
    items = sections |> Enum.flat_map(&Map.get(&1, :items, [])) |> flatten_items()

    exact = Enum.find(items, &(url_path(&1.url) == path))

    best =
      exact ||
        items
        |> Enum.filter(fn %{url: url} ->
          url_path = url_path(url)
          url_path not in [nil, "/admin"] and String.starts_with?(path, url_path <> "/")
        end)
        |> Enum.max_by(&String.length(url_path(&1.url)), fn -> nil end)

    best && to_string(best.name)
  end

  defp flatten_items(items) do
    Enum.flat_map(items, fn item ->
      children = item |> Map.get(:items) |> List.wrap()
      if Map.get(item, :url), do: [item | flatten_items(children)], else: flatten_items(children)
    end)
  end

  defp url_path(nil), do: nil
  defp url_path(url), do: url |> URI.parse() |> Map.get(:path)

  @doc """
  Saves the content language picked in the top bar
  (`BrandoAdmin.Components.ContentLanguageSwitch`) for the signed-in user, in
  every admin view. Attached ahead of a view's own hooks; a form detaches it,
  as its own hook tells the form too.
  """
  def handle_content_language({:set_content_language, language}, %{assigns: %{current_user: user}} = socket)
      when not is_nil(user) do
    {:ok, user} =
      Brando.Users.update_user(user, %{config: %{content_language: language}}, :system, show_notification: false)

    BrandoAdmin.Toast.send_to(user, gettext("Content language is now %{language}", language: String.upcase(language)))
    {:halt, assign(socket, :current_user, user)}
  end

  def handle_content_language(_message, socket), do: {:cont, socket}

  # Who came to the place the page has left, or went from it, while the page was saving:
  # that says nothing of who is here
  def handle_info({_, {:uri_presence, %{topic: topic}}}, %{assigns: %{presence_topic: here}} = socket) when topic != here,
    do: {:halt, socket}

  def handle_info({_, {:uri_presence, %{user_joined: presence}}}, socket) do
    {:halt, assign_uri_presence(socket, presence)}
  end

  def handle_info({_, {:uri_presence, %{user_left: presence}}}, socket) do
    if presence.metas == [] do
      {:halt, remove_presence(socket, presence_user_id(presence))}
    else
      # Another of the user's sessions is still here, perhaps in a different
      # place (the admin form or the website).
      {:halt, socket |> assign_uri_presence(presence) |> follow_tabs(presence)}
    end
  end

  def handle_info(%Phoenix.Socket.Broadcast{event: "presence_diff"}, socket) do
    # Swallow presence_diff events
    {:halt, socket}
  end

  def handle_info(_event, socket) do
    {:cont, socket}
  end

  # An editor in a working copy is there, and not in the entry
  defp present_at(%{assigns: %{schema: schema, entry_id: id}}, path) when not is_nil(id) do
    case WorkingCopy.place(schema, id) do
      ^id -> path
      copy -> path <> "?" <> copy
    end
  end

  defp present_at(_socket, path), do: path

  defp assign_uri_presences(socket, topic) do
    socket = assign(socket, presences: %{}, presence_ids: %{})

    Enum.reduce(
      Brando.presence().list(topic),
      socket,
      fn
        {_, %{user: nil}}, updated_socket ->
          updated_socket

        {_, %{metas: []}}, updated_socket ->
          updated_socket

        {_, presence}, updated_socket ->
          # get metas
          metas = Map.get(presence, :metas)
          # find the meta with the latest last_active value
          latest_meta = Enum.max_by(metas, &Map.get(&1, :last_active))

          updated_socket
          |> push_active_fields(presence, metas)
          |> assign_uri_presence(presence)
          |> replay_dirty_fields(presence, latest_meta)
      end
    )
  end

  # The fields another editor's tabs are in, for a form that just opened.
  defp push_active_fields(%{assigns: %{current_user: %{id: user_id}}} = socket, %{user: %{id: user_id}}, _metas),
    do: socket

  defp push_active_fields(socket, presence, metas) do
    for %{active_field: field} = meta when is_binary(field) <- metas, reduce: socket do
      socket -> set_active_field(socket, %{user_id: presence.user.id, field: field, tab: meta[:tab]})
    end
  end

  # A tab of a user who still has others here closed: its field lock goes,
  # theirs stay. Updating a tab's meta (moving to another field) is a leave
  # and a join of the same tab. Who was here has heard that from the tab, and
  # can have heard of more since. Who came before it was written down has the
  # field it `was` in, and follows from there.
  defp follow_tabs(socket, presence) do
    user_id = presence_user_id(presence)
    own? = match?(%{current_user: %{id: ^user_id}}, socket.assigns)
    fields = Map.new(presence.metas, &{Map.get(&1, :tab), Map.get(&1, :active_field)})

    for %{tab: tab} = left when tab != nil and user_id != nil <- Map.get(presence, :left, []), reduce: socket do
      socket ->
        was = Map.get(left, :active_field)

        case fields do
          %{^tab => field} when field == was or own? -> socket
          %{^tab => field} -> set_active_field(socket, %{user_id: user_id, field: field, was: was, tab: tab})
          _closed -> set_active_field(socket, %{user_id: user_id, field: nil, tab: tab})
        end
    end
  end

  defp set_active_field(socket, told), do: push_event(socket, "b:set_active_field", told)

  # A departure's user is nil for an account the presence fetcher can no
  # longer load (deleted). Its field locks reached other editors with its
  # id, so they go by the presence key it also carries.
  defp presence_user_id(%{user: %{id: id}}), do: id
  defp presence_user_id(presence), do: Map.get(presence, :user_id)

  defp replay_dirty_fields(%{assigns: %{current_user: %{id: user_id}}} = socket, %{user: %{id: user_id}}, _meta),
    do: socket

  defp replay_dirty_fields(socket, presence, meta) do
    case Map.get(meta, :dirty_fields) do
      [_ | _] = fields -> push_dirty_fields(socket, presence.user.id, fields)
      _ -> socket
    end
  end

  @doc """
  Pushes another editor's unsaved fields (input names such as `page[title]`)
  to the form, which marks them. An empty list clears that editor's marks.
  """
  def push_dirty_fields(socket, user_id, fields) do
    label =
      case socket.assigns[:presences] do
        %{^user_id => %{name: name}} when is_binary(name) -> gettext("Unsaved changes by %{name}", name: name)
        _ -> gettext("Unsaved changes by another user")
      end

    push_event(socket, "b:set_dirty_fields", %{user_id: user_id, fields: fields, label: label})
  end

  defp assign_uri_presence(socket, %{user: nil}), do: socket

  defp assign_uri_presence(socket, presence) do
    %{user: user} = presence
    metas = Map.get(presence, :metas, [])

    # Someone editing only from the website is shown as such; any admin
    # session at the URL counts as being in the admin.
    user = Map.put(user, :frontend?, metas != [] and Enum.all?(metas, &(Map.get(&1, :frontend) == true)))

    socket
    |> update(:presences, &Map.put(&1, user.id, user))
    |> update(:presence_ids, &Map.put_new(&1, user.id, System.system_time()))
  end

  defp remove_presence(socket, nil), do: socket

  defp remove_presence(socket, user_id) do
    socket
    |> update(:presences, &Map.delete(&1, user_id))
    |> update(:presence_ids, &Map.delete(&1, user_id))
    |> push_event("b:clear_user_presence", %{user_id: user_id})
  end
end
