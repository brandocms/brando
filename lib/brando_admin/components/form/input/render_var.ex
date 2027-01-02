defmodule BrandoAdmin.Components.Form.Input.RenderVar do
  @moduledoc false
  use BrandoAdmin, :live_component
  use Gettext, backend: Brando.Gettext

  import BrandoAdmin.Components.Content.List.Row, only: [status_circle: 1]
  import Ecto.Changeset
  import Ecto.Query, only: [from: 2]

  alias Brando.Repo
  alias Brando.Type.I18nString
  alias Brando.Utils
  alias BrandoAdmin.Components.Assets.MediaField
  alias BrandoAdmin.Components.Assets.ProviderVideoUpload
  alias BrandoAdmin.Components.Content
  alias BrandoAdmin.Components.Form.Block
  alias BrandoAdmin.Components.Form.Chain
  alias BrandoAdmin.Components.Form.Input
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias BrandoAdmin.Components.Form.Kind
  alias BrandoAdmin.Components.Form.Primitives
  alias BrandoAdmin.LiveView.Form.ProcessingWatch
  alias Phoenix.HTML

  require Logger

  # prop var, :any
  # prop render, :atom, values: [:all, :content, :config], default: :all
  # prop edit, :boolean, default: false
  # prop list, :form_field — with `edit` in an entry's form, the list the
  #   variable is a row of, where "Add option" adds one. Else `target` gets
  #   the event, or the LiveView

  # data should_render?, :boolean
  # data label, :string
  # data type, :string
  # data instructions, :string (in the editor's language)
  # data placeholder, :string
  # data value, :any
  # data visible, :boolean
  # data publish, :boolean
  # data compact, :boolean (the small switch of a block's dense rows; a
  #   global set's form passes false)

  def mount(socket) do
    {:ok, assign(socket, :publish, false)}
  end

  def update_many(assigns_sockets) do
    original_assigns_sockets = assigns_sockets

    {processed_events, assigns_sockets} =
      Enum.split_with(assigns_sockets, fn {assigns, _} -> assigns[:event] in ["image_processed", "video_processed"] end)

    processed_results = Enum.map(processed_events, &apply_processed/1)

    {upload_events, rest} =
      Enum.split_with(assigns_sockets, fn {assigns, _socket} ->
        Map.has_key?(assigns, :event) && assigns.event == "upload_complete"
      end)

    # Entry-level link vars route SelectIdentifier picks back here (no owning
    # block to receive "update_block_var") — apply them through on_change/2 so
    # the nil-on_change clause syncs the FK into the parent form.
    {var_change_events, remaining_updates} =
      Enum.split_with(rest, fn {assigns, _socket} ->
        Map.has_key?(assigns, :event) && assigns.event == "update_block_var"
      end)

    # The video picker hands a video over: created from a URL or a provider's
    # library (`video_created_from_url`), or uploaded in it (`select_video`).
    {video_created_events, var_updates} =
      Enum.split_with(remaining_updates, fn {assigns, _socket} ->
        assigns[:event] in ["video_created_from_url", "select_video"]
      end)

    var_change_results =
      Enum.map(var_change_events, fn {assigns, socket} ->
        on_change(socket, assigns.data)
      end)

    video_created_results = Enum.map(video_created_events, &apply_video_created/1)

    # Handle upload_complete events directly (no DB lookups needed)
    upload_results = Enum.map(upload_events, &apply_upload_complete/1)

    lookups = batch_lookups(var_updates)
    var_results = Enum.map(var_updates, &assemble_socket(&1, lookups))

    results =
      Map.new(
        processed_results ++ upload_results ++ var_change_results ++ video_created_results ++ var_results,
        &{&1.assigns.id, &1}
      )

    Enum.map(original_assigns_sockets, fn {assigns, socket} ->
      results |> Map.fetch!(result_key(assigns, socket)) |> watch_processing()
    end)
  end

  # `select_video`'s `id` is the video's, not this component's
  defp result_key(%{event: "select_video"}, socket), do: socket.assigns.id
  defp result_key(assigns, socket), do: assigns[:id] || socket.assigns.id

  # An image var, or a gallery var's images, set by another editor may still
  # be processing here; follow them until they are done (`image_processed`).
  # So is a video var's video while it is with its provider, uploaded here or
  # by another editor (`video_processed`).
  defp watch_processing(socket) do
    images =
      case socket.assigns[:type] do
        :image -> [socket.assigns[:image]]
        :gallery -> Enum.map(gallery_objects(socket.assigns[:gallery]), &Map.get(&1, :image))
        _ -> []
      end

    videos = if socket.assigns[:type] == :video, do: [socket.assigns[:video]], else: []

    socket
    |> ProcessingWatch.watch(__MODULE__, :image, images)
    |> ProcessingWatch.watch(__MODULE__, :video, videos)
  end

  # Not an edit: the var keeps its video id, so nothing goes to the block.
  # Only the card is refreshed, and the live preview once the video is ready.
  defp apply_processed({%{event: "video_processed", video: video}, socket}) do
    if socket.assigns[:type] == :video && match?(%{id: id} when id == video.id, socket.assigns[:video]) do
      Block.reload_live_preview_when_ready(socket.assigns[:form_id], socket.assigns.video, video)
      assign(socket, :video, video)
    else
      socket
    end
  end

  defp apply_processed({%{image: image}, socket}) do
    cond do
      socket.assigns[:image_id] == image.id ->
        assign(socket, :image, image)

      socket.assigns[:type] == :gallery && socket.assigns[:gallery] ->
        replace_gallery_image(socket, image)

      true ->
        socket
    end
  end

  defp replace_gallery_image(socket, image) do
    gallery = socket.assigns.gallery

    objects =
      Enum.map(gallery_objects(gallery), fn object ->
        if object.image_id == image.id, do: %{object | image: image}, else: object
      end)

    assign(socket, :gallery, %{gallery | gallery_objects: objects})
  end

  # A gallery var adds the video, once; a video var takes it, unless an upload
  # finished after another video, or another var, was chosen here. An upload
  # leaves the pickers alone: the video picker, which may be open for another
  # target by now, marks it itself.
  defp apply_video_created({assigns, socket}) do
    video_id = handed_video_id(assigns)

    cond do
      socket.assigns.type == :gallery ->
        objects = gallery_objects(socket.assigns.gallery)
        new_object = %{video_id: video_id, creator_id: socket.assigns.current_user_id}

        if Enum.any?(objects, &(Map.get(&1, :video_id) == video_id)),
          do: socket,
          else: persist_gallery(socket, objects ++ [new_object], notify_pickers?: assigns.event != "select_video")

      not handed_to_shown?(assigns, socket) ->
        socket

      true ->
        {:ok, video} = Brando.Videos.get_video(%{matches: %{id: video_id}, preload: [:thumbnail, :file]})

        socket
        |> assign(:video, video)
        |> assign(:video_id, video.id)
        |> on_change(%{video: video, video_id: video.id})
    end
  end

  defp handed_to_shown?(assigns, socket) do
    assigns[:pick_context] in [nil, socket.assigns.key] and
      Brando.Uploads.AssetIntent.current_selection?(assigns[:expected_asset_id], socket.assigns[:video_id])
  end

  defp handed_video_id(%{event: "select_video", id: id}), do: normalize_id(id)
  defp handed_video_id(%{video_data: %{id: id}}), do: normalize_id(id)

  defp apply_upload_complete({assigns, socket}) do
    current_id = socket.assigns[assigns.asset_type] && socket.assigns[assigns.asset_type].id

    if Brando.Uploads.AssetIntent.current_selection?(assigns[:expected_asset_id], current_id) do
      assign_uploaded_asset(socket, assigns)
    else
      socket
    end
  end

  defp assign_uploaded_asset(socket, assigns) do
    case {socket.assigns.type, assigns.asset_type} do
      {:gallery, media_type} ->
        id_field = if media_type == :image, do: :image_id, else: :video_id
        objects = gallery_objects(socket.assigns.gallery)

        persist_gallery(
          socket,
          objects ++ [%{id_field => assigns.asset.id, creator_id: socket.assigns.current_user_id}]
        )

      {_, :image} ->
        socket
        |> assign(:image, assigns.asset)
        |> assign(:image_id, assigns.asset.id)
        |> on_change(%{image: assigns.asset, image_id: assigns.asset.id})

      {_, :file} ->
        socket
        |> assign(:file, assigns.asset)
        |> assign(:file_id, assigns.asset.id)
        |> on_change(%{file: assigns.asset, file_id: assigns.asset.id})

      {_, :video} ->
        socket
        |> assign(:video, assigns.asset)
        |> assign(:video_id, assigns.asset.id)
        |> on_change(%{video: assigns.asset, video_id: assigns.asset.id})
    end
  end

  @media_types [:image, :file, :video, :gallery]

  defp batch_lookups(updates) do
    updates
    |> Enum.reduce(%{}, &collect_lookup/2)
    |> Map.new(fn
      {:form, _} ->
        {:form, form_options()}

      {type, ids} ->
        {:ok, assets} = fetch_assets(type, Enum.uniq(ids))
        {type, Map.new(assets, &{&1.id, &1})}
    end)
  end

  defp collect_lookup({%{var: %{source: changeset}}, socket}, batch) do
    case get_field(changeset, :type) do
      :form ->
        if socket.assigns[:form_options_loaded?], do: batch, else: Map.put(batch, :form, true)

      :link ->
        collect_id(batch, :identifier, get_field(changeset, :identifier_id))

      type when type in @media_types ->
        id = extract_value(type, changeset)
        if showing?(socket, type, id), do: batch, else: collect_id(batch, type, id)

      _ ->
        batch
    end
  end

  defp collect_id(batch, _type, nil), do: batch
  defp collect_id(batch, type, id), do: Map.update(batch, type, [id], &[id | &1])

  defp fetch_assets(:image, ids) do
    Brando.Images.list_images(%{filter: %{ids: ids}, cache: {:ttl, :timer.minutes(5)}})
  end

  defp fetch_assets(:file, ids) do
    Brando.Files.list_files(%{filter: %{ids: ids}, cache: {:ttl, :timer.minutes(5)}})
  end

  defp fetch_assets(:video, ids) do
    Brando.Videos.list_videos(%{filter: %{ids: ids}, preload: [:thumbnail, :file]})
  end

  defp fetch_assets(:gallery, ids) do
    Brando.Galleries.list_galleries(%{
      filter: %{ids: ids},
      preload: [gallery_objects: [:image, video: [:thumbnail, :file]]]
    })
  end

  defp fetch_assets(:identifier, ids) do
    Brando.Content.list_identifiers(%{
      filter: %{ids: ids},
      cache: {:ttl, :timer.minutes(5)},
      order: {:array_position, ids}
    })
  end

  # Made independent, a translation gets its own copy of each gallery it
  # shared with the source (`Brando.Translations.make_independent/3`), in
  # the database. The form still holds the source's. When the lock lifts, the
  # var takes a gallery of its own (`own_gallery/2`) if the one it shows is
  # used elsewhere, so the edits that follow and the save use it. Made the
  # source instead, the row stores a gallery the others still use, and
  # nothing changes, but for a var it has not saved yet, which gets a copy
  # the other versions follow from its next save.
  defp take_own_gallery(
         %{assigns: %{type: :gallery, source_locked: false, gallery: %Brando.Galleries.Gallery{id: shown}}} = socket,
         true
       ) do
    stored = stored_gallery_id(socket)

    cond do
      stored == shown -> socket
      not shown_elsewhere?(socket, shown) -> socket
      stored && used_by_others?(socket, stored) -> socket
      true -> take_gallery(socket, stored)
    end
  end

  defp take_own_gallery(socket, _was_locked?), do: socket

  # Before a gallery write: a var whose row now stores another gallery than
  # the one it shows, which other rows use, writes its own instead (a form
  # opened before Make independent, or a settings dialog that mounted
  # since): the gallery its row stores, when that holds what it shows.
  # `objects`, built from the shown gallery, are moved onto it. Otherwise
  # the write is refused: the gallery shown is another entry's (a form that
  # names it, or one that changed since).
  defp own_gallery_first(%{assigns: %{gallery: %Brando.Galleries.Gallery{id: shown} = gallery}} = socket, objects) do
    stored = stored_gallery_id(socket)

    if stored && stored != shown && shown_elsewhere?(socket, shown) do
      case own_gallery(socket, stored, false) do
        # The form takes it too, should the write that follows be refused
        {:ok, own} -> {adopt_gallery(socket, own, true), move_objects(objects, gallery, own)}
        _ -> :refuse
      end
    else
      {socket, objects}
    end
  end

  defp own_gallery_first(socket, objects), do: {socket, objects}

  defp shown_elsewhere?(socket, gallery_id),
    do: Brando.Galleries.gallery_in_use?(gallery_id, except: {Brando.Content.Var, var_id(socket)})

  defp used_by_others?(socket, gallery_id),
    do: Brando.Galleries.gallery_in_use?(gallery_id, except: {Brando.Content.Var, var_id(socket)})

  defp var_id(socket) do
    case socket.assigns.var[:id].value do
      id when id in [nil, ""] -> nil
      id -> normalize_id(id)
    end
  end

  @own_gallery_preload [gallery_objects: [:image, video: [:thumbnail, :file]]]

  defp take_gallery(socket, stored) do
    case own_gallery(socket, stored, true) do
      {:ok, own} -> adopt_gallery(socket, own, true)
      _ -> socket
    end
  end

  # The gallery the row stores, when nothing else uses it and it holds what
  # the form shows (media, order and each item's settings), or else, with
  # `copy?`, a copy of what the form shows (a source change it has not saved
  # yet). The block's changeset ignores a value equal to the one it loaded,
  # so that one is copied too.
  defp own_gallery(socket, stored, copy?) do
    shown = socket.assigns.gallery
    loaded = socket.assigns.var.source.data.gallery_id

    reusable =
      with true <- not is_nil(stored) and stored != loaded and not used_by_others?(socket, stored),
           {:ok, own} <- Brando.Galleries.get_gallery(%{matches: %{id: stored}, preload: @own_gallery_preload}),
           true <- contents_of(own) == contents_of(shown) do
        own
      else
        _ -> nil
      end

    result =
      cond do
        reusable -> {:ok, reusable}
        copy? -> Brando.Galleries.duplicate_gallery(shown, copy_creator(socket))
        true -> :error
      end

    with {:ok, own} <- result, do: {:ok, Repo.preload(own, @own_gallery_preload, force: true)}
  end

  # The copy's items keep their creators; the gallery takes the view's user
  # (a user id: `gallery_actor/1` may be a scope)
  defp copy_creator(socket) do
    case {socket.assigns[:current_user_id], BrandoAdmin.Authorization.current_actor()} do
      {id, _} when is_integer(id) or is_binary(id) -> normalize_id(id)
      {_, %{user_id: id}} when is_integer(id) -> id
      _ -> :system
    end
  end

  defp adopt_gallery(socket, own, notify?) do
    socket =
      socket
      |> assign(:own_gallery_ids, MapSet.put(Map.get(socket.assigns, :own_gallery_ids, MapSet.new()), own.id))
      |> assign(:gallery, own)
      |> assign(:gallery_id, own.id)

    if notify?, do: on_change(socket, %{gallery: own, gallery_id: own.id}), else: socket
  end

  # The shown gallery's objects in the order they were given, as the own
  # copy's: it holds the same items in the same order
  defp move_objects(objects, shown, own) do
    ids = Enum.zip(Enum.map(gallery_objects(shown), & &1.id), Enum.map(gallery_objects(own), & &1.id)) |> Map.new()

    Enum.map(objects, fn object ->
      case Map.get(object, :id) do
        nil -> object
        id -> object |> Map.put(:id, Map.get(ids, id)) |> Map.put(:gallery_id, own.id)
      end
    end)
  end

  defp contents_of(gallery),
    do: gallery |> gallery_objects() |> Enum.map(&{&1.image_id, &1.video_id, &1.config})

  # The displayed struct decides whether to reload. A missing asset still has
  # a foreign key, and a processed one can be newer than the database.
  defp showing?(socket, key, id) do
    case Map.fetch(socket.assigns, key) do
      {:ok, %_{id: shown}} -> shown == id
      {:ok, _} -> is_nil(id)
      :error -> false
    end
  end

  defp refresh_media(socket, type, changeset, lookups) do
    Enum.reduce(@media_types, socket, fn key, socket ->
      id = extract_value(key, changeset)

      cond do
        showing?(socket, key, id) -> socket
        type == key -> assign(socket, key, lookups[key][id])
        true -> assign(socket, key, nil)
      end
    end)
  end

  defp assemble_socket({assigns, socket}, lookups) do
    was_locked? = socket.assigns[:source_locked] == true
    var = assigns.var
    changeset = var.source
    type = get_field(changeset, :type)
    identifier_id = get_field(changeset, :identifier_id)
    placement = get_field(changeset, :placement) || :content
    value = type |> extract_value(changeset) |> then(&control_value(type, &1))

    socket
    |> refresh_media(type, changeset, lookups)
    |> assign(:identifier, if(type == :link, do: lookups[:identifier][identifier_id]))
    |> assign(assigns)
    |> assign_new(:visible, fn -> Map.get(assigns, :initially_open, false) end)
    |> assign(:id, assigns.id)
    |> assign(:edit, Map.get(assigns, :edit, false))
    |> assign(:modal_editor, Map.get(assigns, :modal_editor, false))
    |> assign(:upload_kind, if(Map.get(assigns, :on_change), do: "block_var", else: "entry_var"))
    # Where an upload is delivered: a table row's variable names its block,
    # which finds the row by its key (`Block.Render.table/1`)
    |> assign(:upload_component_id, Map.get(assigns, :upload_component_id) || assigns.id)
    |> assign(:target, Map.get(assigns, :target, nil))
    |> assign_new(:list, fn -> nil end)
    |> assign(:should_render?, should_render?(Map.get(assigns, :render, :all), placement))
    # Blank, not just nil: after a validate round trip the id comes back as the
    # "" this component's own hidden input submitted. See `Render.carried_var/1`,
    # which carries the same distinction for vars with no UI at all.
    |> assign(:unsaved_var?, var[:id].value in [nil, ""])
    |> assign(:placement, placement)
    # A field that owns the var (a menu item's link) names it with its own,
    # translated label rather than the var's stored one ("Link")
    |> assign(:label, Map.get(assigns, :label_override) || I18nString.localized(get_field(changeset, :label)))
    |> assign(:key, var[:key].value)
    |> assign(:type, type)
    |> assign(:value, value)
    |> assign_new(:width_options, fn -> width_options() end)
    |> assign_link_schema_options()
    |> assign_new(:form_id, fn -> nil end)
    |> assign_new(:current_user_id, fn -> get_field(changeset, :creator_id) end)
    |> assign_new(:on_change, fn -> nil end)
    |> assign_new(:images, fn -> nil end)
    |> assign_new(:files, fn -> nil end)
    |> assign_new(:videos, fn -> nil end)
    |> assign_new(:galleries, fn -> nil end)
    |> assign_new(:inner_block, fn -> nil end)
    |> assign_new(:identifiers, fn -> nil end)
    |> assign_new(:compact, fn -> true end)
    # Its row in the entry's form, when nothing around it says so
    |> assign_new(:row_key, fn -> nil end)
    |> assign_new(:row_name, fn -> nil end)
    # A locked `:link` input (`Input.Link`): its link is shown, not edited
    |> assign_new(:locked, fn -> false end)
    # A synchronized translation's variable, in a block (`Block.Render`) or
    # the entry's own (`Fieldset.Field`): its media follows the source, so
    # its gallery is not written here
    |> assign_new(:source_locked, fn -> false end)
    |> assign(:value_id, value)
    |> assign_media_ids(type, value)
    |> assign_form_options(type, lookups[:form])
    |> assign(:identifier_id, identifier_id)
    |> assign(:instructions, I18nString.localized(get_field(changeset, :instructions)))
    |> assign(:placeholder, get_field(changeset, :placeholder))
    |> assign(:palette_colors, if(type == :color, do: Input.palette_colors(get_field(changeset, :palette_id))))
    |> assign(:var, var)
    |> assign_provider_hook(type, var)
    |> take_own_gallery(was_locked?)
  end

  # Only the link definition's schema picker needs to scan the application's modules.
  defp assign_link_schema_options(%{assigns: assigns} = socket) do
    if assigns.should_render? && assigns.edit && assigns.type == :link do
      assign_new(socket, :blueprint_schema_opts, fn ->
        Enum.map(Brando.Blueprint.list_blueprints(), &%{label: &1.__naming__().singular, value: &1})
      end)
    else
      socket
    end
  end

  defp assign_media_ids(socket, type, value) do
    socket
    |> assign(:image_id, if(type == :image, do: value))
    |> assign(:file_id, if(type == :file, do: value))
    |> assign(:video_id, if(type == :video, do: value))
    |> assign(:gallery_id, if(type == :gallery, do: value))
    |> assign_new(:own_gallery_ids, fn -> MapSet.new(List.wrap(if(type == :gallery, do: value))) end)
  end

  # A video var's provider upload hook, looked up again when its config
  # target changes. The video picker creates the upload, so only a var in an
  # entry form (`form_id`), which always has the picker, takes one; a global
  # set's or a module's default value does not. Nor does a var in a block's
  # settings (`render: :config`): they render only while the block's config
  # modal is open, and closing it would destroy the hook mid-transfer.
  defp assign_provider_hook(%{assigns: %{render: :config}} = socket, _type, _var), do: clear_provider_hook(socket)

  # A table row's vars share their keys with every other row's, and rows move
  # by index, so an upload finishing after a row was inserted or moved could
  # land in another row. They upload through the picker.
  defp assign_provider_hook(%{assigns: %{provider_upload: false}} = socket, _type, _var),
    do: clear_provider_hook(socket)

  defp assign_provider_hook(%{assigns: %{form_id: form_id}} = socket, :video, var) when not is_nil(form_id) do
    config_target = var[:config_target].value || "default"

    if socket.assigns[:provider_config_target] == config_target do
      socket
    else
      socket
      |> assign(:provider_config_target, config_target)
      |> assign(:provider_hook, ProviderVideoUpload.hook(config_target))
    end
  end

  defp assign_provider_hook(socket, _type, _var), do: clear_provider_hook(socket)

  defp clear_provider_hook(socket) do
    socket
    |> assign(:provider_config_target, nil)
    |> assign(:provider_hook, nil)
  end

  # Only ever called from the section guarded by `@type in [:color, :link,
  # :select]`, so there is no other type to fall back for.
  defp type_settings_heading(:color), do: gettext("Color settings")
  defp type_settings_heading(:link), do: gettext("Link settings")
  defp type_settings_heading(:select), do: gettext("Choices")

  # A select var's options for the editor, their labels in its language. An
  # option is a struct, a changeset while being edited, or params.
  @doc false
  def select_options(options) do
    Enum.map(options || [], fn
      %Ecto.Changeset{} = changeset -> select_option(Ecto.Changeset.apply_changes(changeset))
      option -> select_option(option)
    end)
  end

  # Params arrive with string keys; structs and applied changesets use atoms.
  defp select_option(option) when is_map_key(option, "value") or is_map_key(option, "label"),
    do: select_option(%{value: option["value"], label: option["label"]})

  # The label is text an admin typed in the module editor. It stays a plain
  # string: Select escapes it, in the page and in `data-select-label`.
  # `text` is the label as typed, for the filter to match.
  defp select_option(option) do
    value = Map.get(option, :value)
    label = I18nString.localized(Map.get(option, :label)) || to_string(value)
    %{label: label, text: label, value: value}
  end

  defp width_options do
    [
      %{label: gettext("Full row"), value: "full"},
      %{label: gettext("Half — 6 units"), value: "half"},
      %{label: gettext("Third — 4 units"), value: "third"},
      %{label: gettext("Quarter — 3 units"), value: "fourth"},
      %{label: gettext("Auto — fits its content"), value: "auto"},
      %{label: gettext("Fill — takes what is left"), value: "fill"}
    ]
  end

  # A form var's choices load once per component, also when its type changes
  # to `:form` in the module editor after it mounted as another type.
  defp assign_form_options(%{assigns: %{form_options_loaded?: true}} = socket, :form, _options), do: socket

  defp assign_form_options(socket, :form, options) do
    socket
    |> assign(:form_options_loaded?, true)
    |> assign(:form_options, options)
  end

  defp assign_form_options(socket, _type, _options), do: assign_new(socket, :form_options, fn -> [] end)

  # A form var chooses a form by key; each key is listed once, in the
  # language its first version was made in, since rendering resolves the
  # page's language anyway.
  defp form_options do
    Brando.Repo.all(
      from f in Brando.Forms.Form,
        distinct: f.key,
        order_by: [asc: f.key, asc: f.id],
        select: %{label: f.title, value: f.id}
    )
  end

  defp extract_value(:image, changeset), do: get_field(changeset, :image_id)
  defp extract_value(:file, changeset), do: get_field(changeset, :file_id)
  defp extract_value(:video, changeset), do: get_field(changeset, :video_id)
  defp extract_value(:gallery, changeset), do: get_field(changeset, :gallery_id)
  defp extract_value(:form, changeset), do: get_field(changeset, :form_id)
  defp extract_value(:boolean, changeset), do: get_field(changeset, :value_boolean)
  defp extract_value(_type, changeset), do: get_field(changeset, :value)

  # `:all` is the authoring render — the module editor's edit modal — and has to
  # include `:hidden` vars: it is where placement is changed, and a var whose
  # inputs leave the form loses its params on the next submit. The surface
  # renders are the consumption side, and there `:hidden` shows nothing.
  defp should_render?(:all, _placement), do: true
  defp should_render?(_render, :hidden), do: false
  defp should_render?(placement, placement), do: true
  defp should_render?(_render, _placement), do: false

  defp control_value(nil, nil), do: ""
  defp control_value(:string, value) when is_binary(value), do: value
  defp control_value(:string, _value), do: ""

  defp control_value(:text, value) when is_binary(value), do: value
  defp control_value(:text, _value), do: ""

  defp control_value(:datetime, %DateTime{} = value), do: value
  defp control_value(:datetime, %Date{} = value), do: value
  defp control_value(:datetime, _value), do: DateTime.utc_now()

  defp control_value(:date, value) when is_binary(value), do: value
  defp control_value(:date, _value), do: ""

  defp control_value(:boolean, value) when is_boolean(value), do: value
  defp control_value(:boolean, _value), do: false

  defp control_value(:color, "#" <> value), do: "##{value}"
  defp control_value(:color, _value), do: "#000000"

  defp control_value(:select, value) when is_binary(value), do: value
  defp control_value(:select, _value), do: ""

  defp control_value(:rich_text, value) when is_binary(value), do: value
  defp control_value(:rich_text, _value), do: "<p></p>"

  defp control_value(:image, value) when is_binary(value), do: nil
  defp control_value(:image, value) when is_boolean(value), do: nil
  defp control_value(:image, value), do: value

  defp control_value(:file, value) when is_binary(value), do: nil
  defp control_value(:file, value) when is_boolean(value), do: nil
  defp control_value(:file, value), do: value

  defp control_value(:video, value) when is_binary(value), do: nil
  defp control_value(:video, value) when is_boolean(value), do: nil
  defp control_value(:video, value), do: value

  defp control_value(:gallery, value) when is_binary(value), do: nil
  defp control_value(:gallery, value) when is_boolean(value), do: nil
  defp control_value(:gallery, value), do: value

  defp control_value(:form, value) when is_integer(value), do: value
  defp control_value(:form, _value), do: nil

  defp control_value(:link, value) when is_binary(value), do: nil
  defp control_value(:link, value) when is_boolean(value), do: nil
  defp control_value(:link, value), do: value

  attr :var, :any, required: true

  # The variable's current value in its collapsed header, so a list of them
  # can be read without opening each.
  defp value_summary(assigns) do
    var = assigns.var
    type = to_string(var[:type].value)

    assigns =
      assign(assigns, type: type, summary: summary(type, var), color: type == "color" && present(var[:value].value))

    ~H"""
    <span class={["variable-value", !@summary && "is-empty"]}>
      <span :if={@color} class="variable-swatch" style={"background: #{@color}"}></span>
      <span class="variable-value-text">{@summary || gettext("Empty")}</span>
    </span>
    """
  end

  defp summary("boolean", var),
    do: if(var[:value_boolean].value in [true, "true"], do: gettext("Yes"), else: gettext("No"))

  defp summary(type, var) when type in ~w(image video gallery file form) do
    if present(var[:"#{type}_id"].value), do: gettext("Chosen")
  end

  defp summary("link", var) do
    if to_string(var[:link_type].value) == "identifier",
      do: present(var[:identifier_id].value) && gettext("Linked to an entry"),
      else: text_summary(var[:value].value)
  end

  defp summary(_type, var), do: text_summary(var[:value].value)

  defp text_summary(value) do
    case present(value) do
      nil -> nil
      text -> text |> String.replace(~r/<[^>]*>/, " ") |> String.replace(~r/\s+/, " ") |> String.trim() |> truncate()
    end
  end

  defp truncate(text) when byte_size(text) > 80, do: String.slice(text, 0, 80) <> "…"
  defp truncate(text), do: text

  defp present(value) when value in [nil, ""], do: nil
  defp present(value), do: to_string(value)

  # A switch has little in common with a colour
  def render(%{type: type, should_render?: shown?, edit: edit} = assigns),
    do: assigns |> render_var() |> Kind.of({type, shown?, edit})

  defp render_var(assigns) do
    ~H"""
    <div
      id={@id}
      class={["variable", @var[:type].value, @source_locked && "is-source-locked"]}
      data-size={@var[:width].value}
      data-id={@var[:id].value}
      data-row-key={@row_key}
      data-row-name={@row_name}
    >
      <%= if @inner_block do %>
        {render_slot(@inner_block)}
      <% end %>
      <%= if @should_render? do %>
        <%= if @edit do %>
          <div id={"#{@var.id}-edit"} class="variable-editor">
            <%!-- Still a disclosure: the entry-var editor (Input.Vars) stacks
                  several of these and opens them one at a time. In a modal
                  `initially_open` makes it moot. --%>
            <button
              type="button"
              class="variable-header"
              aria-expanded={to_string(@visible)}
              aria-controls={"#{@var.id}-variable-content"}
              phx-click={JS.push("toggle_visible", target: @myself)}
            >
              <span class="variable-type">{@var[:type].value}</span>
              <span class="variable-key">
                <code>&lcub;&lcub; {@var[:key].value} &rcub;&rcub;</code>
                <span>{I18nString.localized(@var[:label].value) || gettext("No label")}</span>
              </span>
              <.value_summary var={@var} />
              <span class={["variable-chevron", @visible && "is-open"]} aria-hidden="true">
                <.icon name="chevron-down" />
              </span>
            </button>

            <div id={"#{@var.id}-variable-content"} class={["variable-content", !@visible && "hidden"]}>
              <Content.modal_sections id={"#{@var.id}-editor-sections"} enabled={@modal_editor}>
                <:section id="definition" label={gettext("Definition")} icon="code">
                  <section class="variable-section">
                    <h3>{gettext("Naming")}</h3>
                    <div class="variable-grid">
                      <Input.text
                        field={@var[:key]}
                        label={gettext("Key")}
                        instructions={gettext("How the template refers to it")}
                      />
                      <Input.i18n_text
                        field={@var[:label]}
                        label={gettext("Label")}
                        instructions={gettext("What the editor sees above the field")}
                      />
                    </div>
                    <div class="variable-grid">
                      <Input.i18n_text field={@var[:instructions]} label={gettext("Instructions")} />
                      <Input.text field={@var[:placeholder]} label={gettext("Placeholder")} />
                    </div>
                  </section>

                  <section class="variable-section">
                    <h3>{gettext("Type and placement")}</h3>
                    <div class="variable-grid">
                      <.live_component
                        module={Input.Select}
                        id={"#{@var.id}-select-type"}
                        label={gettext("Type")}
                        field={@var[:type]}
                        opts={[
                          options: [
                            %{label: gettext("Boolean"), value: "boolean"},
                            %{label: gettext("Color"), value: "color"},
                            %{label: gettext("Date"), value: "date"},
                            %{label: gettext("Datetime"), value: "datetime"},
                            %{label: gettext("File"), value: "file"},
                            %{label: gettext("Form"), value: "form"},
                            %{label: gettext("Gallery"), value: "gallery"},
                            %{label: gettext("Rich text"), value: "rich_text"},
                            %{label: gettext("Image"), value: "image"},
                            %{label: gettext("Link"), value: "link"},
                            %{label: gettext("String"), value: "string"},
                            %{label: gettext("Select"), value: "select"},
                            %{label: gettext("Text"), value: "text"},
                            %{label: gettext("Video"), value: "video"}
                          ]
                        ]}
                        publish={@publish}
                      />

                      <.live_component
                        module={Input.Select}
                        id={"#{@var.id}-select-placement"}
                        label={gettext("Shown")}
                        field={@var[:placement]}
                        opts={[
                          options: [
                            %{label: gettext("In the block"), value: "content"},
                            %{label: gettext("Configure modal"), value: "config"},
                            %{label: gettext("Hidden from editors"), value: "hidden"}
                          ]
                        ]}
                        publish={@publish}
                      />
                    </div>

                    <div class="variable-grid">
                      <.live_component
                        module={Input.Select}
                        id={"#{@var.id}-select-width"}
                        label={gettext("Width")}
                        field={@var[:width]}
                        opts={[options: @width_options]}
                        publish={@publish}
                      />

                      <Input.toggle field={@var[:new_row]} label={gettext("Start a new row")} />
                    </div>

                    <p class="variable-note">
                      {gettext("Width and row breaks are easier to judge on the layout canvas.")}
                    </p>
                  </section>
                </:section>
                <:section id="default" label={gettext("Default value")} icon="square-pen">
                  <section class="variable-section">
                    <h3>{gettext("Default value")}</h3>

                    <.render_value_inputs
                      language={assigns[:language]}
                      edit
                      id={@id}
                      type={@type}
                      palette_colors={@palette_colors}
                      form_options={@form_options}
                      var={@var}
                      image={@image}
                      images={@images}
                      file={@file}
                      files={@files}
                      video={@video}
                      videos={@videos}
                      gallery={@gallery}
                      galleries={@galleries}
                      label={@label}
                      value_id={@value_id}
                      image_id={@image_id}
                      file_id={@file_id}
                      video_id={@video_id}
                      gallery_id={@gallery_id}
                      identifier={@identifier}
                      identifier_id={@identifier_id}
                      placeholder={@placeholder}
                      instructions={@instructions}
                      target={@myself}
                      publish={@publish}
                      on_change={@on_change}
                      component_id={@upload_component_id}
                      var_key={@key}
                      upload_kind={@upload_kind}
                      provider_hook={@provider_hook}
                    />
                  </section>
                </:section>
                <:section
                  :if={@type in [:color, :link, :select]}
                  id="behavior"
                  label={type_settings_heading(@type)}
                  icon="sliders-horizontal"
                >
                  <section class="variable-section">
                    <h3>{type_settings_heading(@type)}</h3>

                    <%= case @type do %>
                      <% :color -> %>
                        <Input.toggle field={@var[:color_picker]} label={gettext("Allow picking custom colors")} />
                        <Input.toggle field={@var[:color_opacity]} label={gettext("Allow setting opacity")} />
                        <Input.number field={@var[:palette_id]} label={gettext("ID of palette to choose colors from")} />
                      <% :link -> %>
                        <%!-- Empty is URL (`FollowLinkDefault` stores URL as empty) --%>
                        <Input.radios
                          field={%{@var[:link_default_type] | value: @var[:link_default_type].value || :url}}
                          label={gettext("Default tab")}
                          instructions={
                            gettext("Where the link dialog opens while no link is set. Editors can still switch.")
                          }
                          opts={[
                            options: [
                              %{label: gettext("URL"), value: :url},
                              %{label: gettext("Content"), value: :identifier}
                            ]
                          ]}
                        />
                        <.live_component
                          module={Input.MultiSelect}
                          id={"#{@var.id}-select-link-schemas"}
                          label={gettext("Allowed identifier schemas")}
                          field={@var[:link_identifier_schemas]}
                          opts={[options: @blueprint_schema_opts]}
                        />
                        <Input.toggle field={@var[:link_allow_custom_text]} label={gettext("Allow setting custom link text")} />
                      <% :select -> %>
                        <Primitives.field_base
                          field={@var[:options]}
                          label={gettext("Options")}
                          left_justify_meta
                          skip_presence
                        >
                          <%!-- Sortable moves only what is directly in its element --%>
                          <div
                            phx-hook="Brando.SortableInputsFor"
                            id={"#{@var.id}-variable-options"}
                            data-sortable-id={"sortable-#{@var.id}-variable-options"}
                            data-sortable-handle=".sort-handle"
                            data-sortable-selector=".input-group"
                          >
                            <.inputs_for :let={opt} field={@var[:options]}>
                              <input
                                :if={SubformHelpers.new_row_key(opt)}
                                type="hidden"
                                name={opt[:_key].name}
                                value={SubformHelpers.new_row_key(opt)}
                              />
                              <div
                                id={"#{opt.id}-option"}
                                class="input-group variable-option draggable drag-item"
                                {SubformHelpers.row_attrs(opt, @var[:options])}
                              >
                                <button
                                  type="button"
                                  class="sort-handle"
                                  aria-label={gettext("Reorder option")}
                                  data-tooltip={gettext("Drag to reorder")}
                                >
                                  <span class="drag-grip" aria-hidden="true"></span>
                                </button>

                                <Input.i18n_text field={opt[:label]} label={gettext("Label")} />
                                <Input.text field={opt[:value]} label={gettext("Value")} />

                                <input
                                  type="hidden"
                                  name={"#{@var.name}[sort_option_ids][]"}
                                  value={opt.index}
                                  data-sort-input
                                />
                                <button
                                  class="module-item-action module-danger"
                                  type="button"
                                  name={"#{@var.name}[drop_option_ids][]"}
                                  value={opt.index}
                                  aria-label={gettext("Delete option")}
                                  data-tooltip={gettext("Delete")}
                                  phx-click={JS.dispatch("change")}
                                >
                                  <.icon name="x" />
                                </button>
                              </div>
                            </.inputs_for>
                          </div>

                          <button
                            type="button"
                            class="btn"
                            phx-click={
                              JS.push("add_select_var_option", value: %{var_key: @key}, target: @target || (@list && @myself))
                            }
                          >
                            <.icon name="plus" />
                            {gettext("Add option")}
                          </button>
                        </Primitives.field_base>
                    <% end %>
                  </section>
                </:section>
              </Content.modal_sections>
            </div>
          </div>
        <% else %>
          <div id={"#{@var.id}-value"}>
            <Input.input type={:hidden} field={@var[:id]} />
            <Input.input type={:hidden} field={@var[:_persistent_id]} value={@var.index} />
            <%!-- A var's *definition* — key, label, type, placement, layout,
                  a link's or a media var's settings — is copied from the module and never edited here; this screen
                  only edits `value`. It has to round-trip anyway while the var
                  is unsaved, because `cast_assoc` matches by primary key and
                  rebuilds a pk-less record from whatever params arrive. Once
                  the var has an id, cast matches it and leaves every field the
                  params don't mention alone — so eight inputs per var stop
                  being emitted for the entries editors actually open.
                  Measured: 227 KB of a 4 313 KB mount at 115 blocks. --%>
            <%= if @unsaved_var? do %>
              <Input.input type={:hidden} field={@var[:key]} />
              <Input.hidden_i18n field={@var[:label]} />
              <Input.input type={:hidden} field={@var[:type]} />
              <Input.input type={:hidden} field={@var[:placement]} />
              <Input.input type={:hidden} field={@var[:new_row]} />
              <Input.hidden_i18n field={@var[:instructions]} />
              <Input.input type={:hidden} field={@var[:placeholder]} />
              <Input.input type={:hidden} field={@var[:width]} />
              <%= if @type == :link do %>
                <Input.input type={:hidden} field={@var[:link_allow_custom_text]} />
                <Input.input type={:hidden} field={@var[:link_default_type]} />
                <input
                  :for={schema <- @var[:link_identifier_schemas].value || []}
                  type="hidden"
                  name={@var[:link_identifier_schemas].name <> "[]"}
                  value={schema}
                />
                <%!-- The text the module gives a link that keeps its text
                      for itself: `link_modal/1` has no input for it --%>
                <Input.input
                  :if={!get_field(@var.source, :link_allow_custom_text)}
                  type={:hidden}
                  field={@var[:link_text]}
                />
              <% end %>
              <Input.input :if={@type in [:image, :file, :video]} type={:hidden} field={@var[:config_target]} />
              <%= if @type == :gallery do %>
                <Input.input type={:hidden} field={@var[:gallery_image_config_target]} />
                <Input.input type={:hidden} field={@var[:gallery_video_config_target]} />
                <input
                  :for={type <- @var[:gallery_allowed_types].value || []}
                  type="hidden"
                  name={@var[:gallery_allowed_types].name <> "[]"}
                  value={type}
                />
              <% end %>
            <% end %>

            <.render_value_inputs
              language={assigns[:language]}
              locked={@locked}
              type={@type}
              palette_colors={@palette_colors}
              form_options={@form_options}
              var={@var}
              image={@image}
              images={@images}
              file={@file}
              files={@files}
              video={@video}
              videos={@videos}
              gallery={@gallery}
              galleries={@galleries}
              label={@label}
              value_id={@value_id}
              image_id={@image_id}
              file_id={@file_id}
              video_id={@video_id}
              gallery_id={@gallery_id}
              identifier={@identifier}
              identifier_id={@identifier_id}
              placeholder={@placeholder}
              instructions={@instructions}
              target={@myself}
              publish={@publish}
              compact={@compact}
              on_change={@on_change}
              component_id={@upload_component_id}
              var_key={@key}
              upload_kind={@upload_kind}
              provider_hook={@provider_hook}
            />
          </div>
        <% end %>
      <% end %>
    </div>
    """
  end

  attr(:edit, :boolean, default: false)
  attr(:id, :any)
  attr(:type, :any)
  attr(:palette_colors, :string, default: nil)
  # A form var's choices load in update_many/1
  attr(:form_options, :list, default: [])
  attr(:var, :any)
  attr(:identifier, :any)
  attr(:image, :any)
  attr(:images, :any)
  attr(:file, :any)
  attr(:files, :any)
  attr(:video, :any)
  attr(:videos, :any)
  attr(:gallery, :any)
  attr(:galleries, :any)
  attr(:label, :any)
  attr(:value_id, :any)
  attr(:image_id, :any)
  attr(:file_id, :any)
  attr(:video_id, :any)
  attr(:gallery_id, :any)
  attr(:identifier_id, :any)
  attr(:placeholder, :any)
  attr(:instructions, :any)
  attr(:target, :any)
  attr(:publish, :any)
  attr(:compact, :boolean, default: true)
  attr(:on_change, :any)
  attr(:component_id, :any, default: nil)
  attr(:var_key, :any, default: nil)
  attr(:upload_kind, :string, default: "entry_var")
  # A video var's provider upload hook (`ProviderVideoUpload.hook/1`)
  attr(:provider_hook, :string, default: nil)
  # The entry's language: the link picker offers entries in it
  attr(:language, :string, default: nil)
  # A locked `:link` input: the link is shown, not edited
  attr(:locked, :boolean, default: false)

  def render_value_inputs(%{type: nil} = assigns) do
    ~H"""
    <Input.hidden field={@var[:value]} />
    """
  end

  def render_value_inputs(%{type: :string} = assigns) do
    ~H"""
    <div class="brando-input">
      <Input.text field={@var[:value]} label={@label} placeholder={@placeholder} instructions={@instructions} />
    </div>
    """
  end

  def render_value_inputs(%{type: :rich_text} = assigns) do
    ~H"""
    <div class="brando-input">
      <Input.rich_text field={@var[:value]} label={@label} placeholder={@placeholder} opts={[]} instructions={@instructions} />
    </div>
    """
  end

  def render_value_inputs(%{type: :text} = assigns) do
    ~H"""
    <div class="brando-input">
      <Input.textarea field={@var[:value]} label={@label} placeholder={@placeholder} instructions={@instructions} />
    </div>
    """
  end

  # The switch sits inside a control box the same height as a text input so a
  # toggle and a text field placed on the same row share a baseline. The
  # instructions are demoted to a tooltip — that, plus narrow widths, is what
  # lets several toggles sit side by side on one row.
  def render_value_inputs(%{type: :boolean} = assigns) do
    ~H"""
    <div class="brando-input">
      <Primitives.field_base field={@var[:value_boolean]} label={@label} left_justify_meta>
        <div class="boolean-control">
          <Primitives.label field={@var[:value_boolean]} class={["switch", @compact && "small"]} skip_presence>
            <Input.input type={:checkbox} field={@var[:value_boolean]} />
            <div class="slider round"></div>
          </Primitives.label>
          <span :if={@instructions} class="boolean-instructions" title={@instructions}>
            <.icon name="info" />
          </span>
        </div>
      </Primitives.field_base>
    </div>
    """
  end

  def render_value_inputs(%{type: :datetime} = assigns) do
    ~H"""
    <div class="brando-input">
      <Input.datetime
        field={@var[:value]}
        label={@label}
        instructions={@instructions}
        opts={if @edit, do: [], else: [alt_format: "j M Y, H:i"]}
      />
    </div>
    """
  end

  def render_value_inputs(%{type: :date} = assigns) do
    ~H"""
    <div class="brando-input">
      <Input.date field={@var[:value]} label={@label} instructions={@instructions} />
    </div>
    """
  end

  def render_value_inputs(%{type: :color} = assigns) do
    changeset = assigns.var.source

    assigns =
      assigns
      |> assign(:color_opacity, get_field(changeset, :color_opacity))
      |> assign(:color_picker, get_field(changeset, :color_picker))
      |> assign(:palette_id, get_field(changeset, :palette_id))

    ~H"""
    <div class="brando-input">
      <Input.color
        palette_colors={@palette_colors}
        field={@var[:value]}
        label={@label}
        placeholder={@placeholder}
        instructions={@instructions}
        opts={[
          opacity: @color_opacity,
          picker: @color_picker,
          palette_id: @palette_id
        ]}
      />
      <%= unless @edit do %>
        <Input.input type={:hidden} field={@var[:color_picker]} />
        <Input.input type={:hidden} field={@var[:color_opacity]} />
        <Input.input type={:hidden} field={@var[:palette_id]} />
      <% end %>
    </div>
    """
  end

  def render_value_inputs(%{type: :select} = assigns) do
    ~H"""
    <div class="brando-input">
      <.live_component
        module={Input.Select}
        id={"#{@var.id}-select"}
        label={@label}
        field={@var[:value]}
        inline={true}
        opts={[options: select_options(@var[:options].value)]}
        publish={@publish}
      />

      <Chain.inputs_for :let={opt} field={@var[:options]}>
        <Input.hidden_i18n field={opt[:label]} />
        <Input.hidden field={opt[:value]} id_prefix="hidden_opts" />
      </Chain.inputs_for>
    </div>
    """
  end

  def render_value_inputs(%{type: :image} = assigns) do
    ~H"""
    <div class="brando-input">
      <Primitives.field_base field={@var[:image_id]} label={@label} instructions={@instructions} skip_presence>
        <div class="input-image">
          <MediaField.field
            id={"#{@var.id}-image-media"}
            presentation={if @edit, do: :field, else: :line}
            type={:image}
            asset={@image}
            kind={@upload_kind}
            component_id={@component_id}
            var_key={@var_key}
            config_target={@var[:config_target].value || "default"}
            configure={show_modal("#var-#{@var.id}-image-config")}
            browse={JS.push("set_target", target: @target) |> toggle_drawer("#image-picker")}
            remove={JS.push("reset_image", target: @target)}
            label={@label}
          >
            <Input.input type={:hidden} field={@var[:image_id]} value={@image_id || ""} publish />
          </MediaField.field>
          <.image_modal
            field={@var}
            image={@image}
            target={@target}
            component_id={@component_id}
            var_key={@var_key}
            upload_kind={@upload_kind}
          />
        </div>
      </Primitives.field_base>
      <div :if={@edit} class="brando-input">
        <Input.text
          field={@var[:config_target]}
          label={gettext("Config target")}
          instructions={gettext("i.e: `image:Elixir.MyApp.Schema:function:fn_name`")}
          monospace
        />
      </div>
    </div>
    """
  end

  def render_value_inputs(%{type: :form} = assigns) do
    ~H"""
    <div class="brando-input">
      <.live_component
        module={Input.Select}
        id={"#{@var.id}-form"}
        label={@label}
        field={@var[:form_id]}
        inline={true}
        opts={[options: @form_options, instructions: gettext("Shown in the page's language when the form has a translation.")]}
        publish={@publish}
      />
    </div>
    """
  end

  def render_value_inputs(%{type: :file} = assigns) do
    ~H"""
    <div class="brando-input">
      <Primitives.field_base field={@var[:file_id]} label={@label} instructions={@instructions} skip_presence>
        <div class="input-file">
          <MediaField.field
            id={"#{@var.id}-file-media"}
            presentation={if @edit, do: :field, else: :line}
            type={:file}
            asset={@file}
            kind={@upload_kind}
            component_id={@component_id}
            var_key={@var_key}
            config_target={@var[:config_target].value || "default"}
            configure={show_modal("#var-#{@var.id}-file-config")}
            browse={JS.push("set_file_target", target: @target) |> toggle_drawer("#file-picker")}
            remove={JS.push("reset_file", target: @target)}
            label={@label}
          >
            <Input.input type={:hidden} field={@var[:file_id]} value={@file_id || ""} publish />
          </MediaField.field>
          <.file_modal
            field={@var}
            file={@file}
            target={@target}
            component_id={@component_id}
            var_key={@var_key}
            upload_kind={@upload_kind}
          />
        </div>
      </Primitives.field_base>
      <div :if={@edit} class="brando-input">
        <Input.text
          field={@var[:config_target]}
          label={gettext("Config target")}
          instructions={gettext("i.e: `file:Elixir.MyApp.Schema:function:fn_name`")}
          monospace
        />
      </div>
    </div>
    """
  end

  def render_value_inputs(%{type: :video} = assigns) do
    ~H"""
    <div class="brando-input">
      <Primitives.field_base field={@var[:video_id]} label={@label} instructions={@instructions} skip_presence>
        <MediaField.field
          id={"#{@var.id}-video-media"}
          presentation={if @edit, do: :field, else: :line}
          type={:video}
          asset={@video}
          kind={@upload_kind}
          component_id={@component_id}
          var_key={@var[:key].value}
          config_target={@var[:config_target].value || "default"}
          label={@label}
          configure={show_modal("#var-#{@var.id}-video-config")}
          browse={JS.push("set_video_target", target: @target) |> toggle_drawer("#video-picker")}
          remove={JS.push("reset_video", target: @target)}
          video_hook_id={@provider_hook && "#{@var.id}-video-uploader"}
        >
          <Input.input type={:hidden} field={@var[:video_id]} value={@video_id || ""} publish />
        </MediaField.field>
        <%!-- Upload and a drop on the var go straight to the provider through
              this hook, which asks this component for each upload's
              destination. --%>
        <div :if={@provider_hook} id={"#{@var.id}-video-uploader"} phx-hook={@provider_hook} data-target={@target} />
        <.video_modal
          field={@var}
          video={@video}
          target={@target}
          component_id={@component_id}
          var_key={@var_key}
          upload_kind={@upload_kind}
          video_hook_id={@provider_hook && "#{@var.id}-video-uploader"}
        />
      </Primitives.field_base>
      <div :if={@edit} class="brando-input">
        <Input.text
          field={@var[:config_target]}
          label={gettext("Config target")}
          instructions={gettext("i.e: `video:Elixir.MyApp.Schema:function:fn_name`")}
          monospace
        />
      </div>
    </div>
    """
  end

  def render_value_inputs(%{type: :gallery} = assigns) do
    assigns = assign(assigns, :gallery_objects, gallery_objects(assigns.gallery))

    ~H"""
    <div class="brando-input">
      <Primitives.field_base field={@var[:gallery_id]} label={@label} instructions={@instructions} skip_presence>
        <div
          id={"#{@var.id}-gallery-media"}
          class="media-gallery"
          phx-hook="Brando.UploadTrigger"
          data-kind={"#{@upload_kind}_gallery"}
          data-component-id={@component_id}
          data-var-key={@var[:key].value}
          data-upload-label={@label}
          data-asset-type="image"
          data-config-target={@var[:gallery_image_config_target].value || "default"}
          data-video-config-target={@var[:gallery_video_config_target].value || "default"}
          data-allowed-types={Enum.join(@var[:gallery_allowed_types].value || [:image, :video], ",")}
          data-folder-browser="true"
          data-click-mode="trigger"
          data-accept="image/*,video/*"
        >
          <input type="file" class="file-input" multiple accept="image/*,video/*" />
          <Input.input type={:hidden} field={@var[:gallery_id]} value={@gallery_id || ""} publish />
          <div class="media-field-copy">
            <span class="media-field-name">{gettext("Gallery")}</span>
            <span class="media-field-meta">
              {ngettext("%{count} item", "%{count} items", length(@gallery_objects))}<span class="media-source-control"> · {gettext(
                "Drop media here to add"
              )}</span>
            </span>
            <MediaField.source_note empty={@gallery_objects == []} />
          </div>
          <MediaField.action_menu
            id={"#{@var.id}-gallery-actions"}
            class="media-source-control"
            label={if @gallery_objects == [], do: gettext("Add"), else: gettext("Change")}
          >
            <button type="button" class="menu-item upload-trigger"><.icon name="upload" />{gettext("Upload media")}</button>
            <button type="button" class="menu-item" phx-click={show_modal("#var-#{@var.id}-gallery-config")}>
              <.icon name="sliders-horizontal" />{gettext("Configure")}
            </button>
          </MediaField.action_menu>
          <div
            id={"#{@var.id}-gallery-progress"}
            class="media-field-progress"
            phx-update="ignore"
            role="status"
            aria-live="polite"
          >
          </div>
          <div class="media-field-drop" aria-hidden="true"><span>{gettext("Add to gallery")}</span></div>
        </div>
        <.gallery_modal
          field={@var}
          gallery={@gallery}
          target={@target}
          component_id={@component_id}
          var_key={@var_key}
          upload_kind={@upload_kind}
        />
      </Primitives.field_base>
      <div :if={@edit} class="brando-input">
        <.live_component
          module={Input.MultiSelect}
          id={"#{@var.id}-gallery-allowed-types"}
          field={@var[:gallery_allowed_types]}
          label={gettext("Allowed media")}
          opts={[options: [%{label: gettext("Images"), value: :image}, %{label: gettext("Videos"), value: :video}]]}
        />
        <Input.text field={@var[:gallery_image_config_target]} label={gettext("Image config target")} monospace />
        <Input.text field={@var[:gallery_video_config_target]} label={gettext("Video config target")} monospace />
      </div>
    </div>
    """
  end

  def render_value_inputs(%{type: :link} = assigns) do
    ~H"""
    <div class="brando-input">
      <Primitives.field_base
        field={@var[:identifier_id]}
        label={@label}
        instructions={@instructions}
        locked={@locked}
        skip_presence
      >
        <:value>{link_text(@var, @identifier)}</:value>
        <div class="input-link">
          <Input.hidden field={@var[:identifier_id]} value={@identifier_id || ""} />
          <.link_preview
            var={@var}
            field={@var[:identifier_id]}
            click={show_modal("#var-#{@var.id}-link-config")}
            identifier={@identifier}
          />
          <.link_modal
            field={@var}
            identifier={@identifier}
            target={@target}
            language={assigns[:language]}
            on_change={@on_change || fn params -> send_update(@target, params) end}
          />
        </div>
      </Primitives.field_base>
    </div>
    """
  end

  # The link as text, for a locked link: its text and URL, or the entry it
  # points to
  defp link_text(var, identifier) do
    changeset = var.source

    parts =
      case get_field(changeset, :link_type) || :url do
        :url -> [get_field(changeset, :link_text), get_field(changeset, :value)]
        :identifier -> [get_field(changeset, :link_text), Brando.Content.Identifier.title_text(identifier)]
      end

    case Enum.reject(parts, &(&1 in [nil, ""])) do
      [] -> Input.value_text(nil)
      parts -> Enum.join(parts, ", ")
    end
  end

  def link_preview(assigns) do
    var = assigns.var
    changeset = var.source
    value = get_field(changeset, :value)
    link_type = get_field(changeset, :link_type) || :url
    link_text = get_field(changeset, :link_text)
    external? = link_type == :url && is_binary(value) && String.starts_with?(value, "http")

    assigns =
      assigns
      |> assign(:link_type, link_type)
      |> assign(:link_text, link_text)
      |> assign(:value, split_url_with_wbr(value))
      |> assign(:external?, external?)
      |> assign(:empty?, empty_link?(link_type, value, get_field(changeset, :identifier_id)))

    ~H"""
    <button type="button" class={["link-preview", @empty? && "link-preview--empty"]} phx-click={@click}>
      <div class="icon">
        <.icon :if={@empty?} name="plus" />
        <.icon :if={@link_type == :url && !@external? && !@empty?} name="link" />
        <.icon :if={@link_type == :url && @external?} name="globe" />
        <.icon :if={@link_type == :identifier && !@empty?} name="link" />
      </div>
      <div class="info">
        <%= if @link_type == :url do %>
          <%= if @link_text do %>
            <div class="link-text">{@link_text}</div>
          <% end %>
          <%= if @value not in [nil, ""] do %>
            <dl>
              <dt>{gettext("URL")}=</dt>
              <dd>{@value}</dd>
            </dl>
          <% else %>
            <dl>
              <dt>{gettext("Add link")}</dt>
            </dl>
          <% end %>
        <% else %>
          <%!-- A var opening on Content (its default tab) has no entry yet --%>
          <%= if @empty? do %>
            <div :if={@link_text} class="link-text">{@link_text}</div>
            <dl>
              <dt>{gettext("Add link")}</dt>
            </dl>
          <% else %>
            <.link_identifier identifier={@identifier} link_text={@link_text} />
          <% end %>
        <% end %>
      </div>
    </button>
    """
  end

  defp empty_link?(:identifier, _value, identifier_id), do: is_nil(identifier_id)
  defp empty_link?(_url, value, _identifier_id), do: value in [nil, ""]

  defp split_url_with_wbr(nil) do
    ""
  end

  # Returns a safe tuple: each URL segment is escaped, only the <wbr /> tags
  # we add here render as markup.
  defp split_url_with_wbr(url) do
    url
    |> String.split("/")
    |> Enum.map_join("/", fn segment ->
      escaped = segment |> HTML.html_escape() |> HTML.safe_to_string()
      "#{escaped}<wbr />"
    end)
    |> HTML.raw()
  end

  attr(:link_text, :string, default: nil)
  attr(:identifier, :any, default: nil)

  def link_identifier(assigns) do
    identifier = assigns.identifier
    translated_type = identifier && Brando.Blueprint.get_singular(identifier.schema)
    assigns = assign(assigns, :translated_type, translated_type)

    ~H"""
    <%!-- "Innsikt · Side", not "[Side/NO] Innsikt": the entry's own title or
          the link's text, then what it is; its language in the chip's title. --%>
    <div class="link-text">
      <span
        :if={@identifier}
        class="link-status"
        title={BrandoAdmin.Components.Content.List.Row.status_label(@identifier.status)}
      >
        <.status_circle status={@identifier.status} />
      </span>
      {@link_text || Brando.Content.Identifier.title_text(@identifier)}
      <span
        :if={@identifier && @translated_type}
        class="link-kind"
        title={@identifier.language && String.upcase(to_string(@identifier.language))}
      >
        {@translated_type}
      </span>
    </div>
    <dl>
      <dt>{gettext("URL")}=</dt>
      <dd :if={@identifier}><Content.Identifier.destination identifier={@identifier} /></dd>
      <dd :if={!@identifier}>{gettext("<No URL>")}</dd>
    </dl>
    """
  end

  def link_modal(assigns) do
    field = assigns.field
    changeset = field.source
    link_type = get_field(changeset, :link_type) || :url
    allow_text? = get_field(changeset, :link_allow_custom_text)
    wanted_schemas = get_field(changeset, :link_identifier_schemas, [])
    var_key = get_field(changeset, :key)
    var_type = get_field(changeset, :type)

    assigns =
      assigns
      |> assign(:link_type, link_type)
      |> assign(:allow_text?, allow_text?)
      |> assign(:wanted_schemas, wanted_schemas)
      |> assign(:var_key, var_key)
      |> assign(:var_type, var_type)

    ~H"""
    <Content.modal
      title={gettext("Edit link")}
      subtitle={I18nString.localized(@field[:label].value)}
      icon="link"
      layout="picker"
      id={"var-#{@field.id}-link-config"}
    >
      <div class="link-var-config">
        <div class="link-picker-modes">
          <Input.radios
            field={%{@field[:link_type] | value: @link_type}}
            label={gettext("Type")}
            opts={[
              options: [
                %{label: gettext("URL"), value: :url, icon: "globe"},
                %{label: gettext("Content"), value: :identifier, icon: "file-text"}
              ]
            ]}
          />
        </div>
        <div :if={@link_type == :url} class="link-picker-url">
          <Input.text
            field={@field[:value]}
            label={gettext("URL")}
            instructions={gettext("i.e: `https://example.com`")}
            monospace
          />
          <Input.text :if={@allow_text?} field={@field[:link_text]} label={gettext("Link text")} />
          <Input.toggle field={@field[:link_target_blank]} label={gettext("Open link in new window/tab")} />
        </div>
        <.live_component
          :if={@link_type == :identifier}
          module={Content.SelectIdentifier}
          id={"#{@field.id}-identifier-select"}
          field={@field[:identifier_id]}
          var_key={@var_key}
          var_type={@var_type}
          wanted_schemas={@wanted_schemas}
          language={assigns[:language]}
          layout={:workspace}
          require_url
          enter_select
          on_change={@on_change}
          target={@target}
        >
          <:details>
            <Input.text :if={@allow_text?} field={@field[:link_text]} label={gettext("Link text")} />
            <Input.toggle field={@field[:link_target_blank]} label={gettext("Open link in new window/tab")} />
          </:details>
        </.live_component>
      </div>
      <:footer>
        <span :if={@link_type == :identifier && @identifier} class="modal-footer-selection">
          <.icon name="link" />
          <span>{Brando.Content.Identifier.title_text(@identifier)}</span>
          <small :if={@identifier.language}>{String.upcase(to_string(@identifier.language))}</small>
        </span>
        <button type="button" class="btn btn--primary" phx-click={hide_modal("#var-#{@field.id}-link-config")}>{gettext(
          "Done"
        )}</button>
      </:footer>
    </Content.modal>
    """
  end

  def image_modal(assigns) do
    ~H"""
    <Content.modal title={gettext("Image")} id={"var-#{@field.id}-image-config"}>
      <div class="media-var-config">
        <div class="panel">
          <MediaField.field
            id={"#{@field.id}-var-uploader"}
            type={:image}
            asset={@image}
            kind={@upload_kind}
            component_id={@component_id}
            var_key={@var_key}
            config_target={@field[:config_target].value || "default"}
            browse={JS.push("set_target", target: @target) |> toggle_drawer("#image-picker")}
            remove={JS.push("reset_image", target: @target)}
          />
        </div>
      </div>
      <:footer>
        <button type="button" class="btn btn--primary" phx-click={hide_modal("#var-#{@field.id}-image-config")}>{gettext(
          "Done"
        )}</button>
      </:footer>
    </Content.modal>
    """
  end

  def file_modal(assigns) do
    ~H"""
    <Content.modal title={gettext("File")} id={"var-#{@field.id}-file-config"}>
      <div class="media-var-config">
        <div class="panel">
          <MediaField.field
            id={"#{@field.id}-var-uploader"}
            type={:file}
            asset={@file}
            kind={@upload_kind}
            component_id={@component_id}
            var_key={@var_key}
            config_target={@field[:config_target].value || "default"}
            browse={JS.push("set_file_target", target: @target) |> toggle_drawer("#file-picker")}
            remove={JS.push("reset_file", target: @target)}
          />
        </div>
      </div>
      <:footer>
        <button type="button" class="btn btn--primary" phx-click={hide_modal("#var-#{@field.id}-file-config")}>{gettext(
          "Done"
        )}</button>
      </:footer>
    </Content.modal>
    """
  end

  def video_modal(assigns) do
    ~H"""
    <Content.modal title={gettext("Video")} icon="film" id={"var-#{@field.id}-video-config"}>
      <MediaField.field
        id={"#{@field.id}-var-uploader"}
        type={:video}
        asset={@video}
        kind={@upload_kind}
        component_id={@component_id}
        var_key={@var_key}
        config_target={@field[:config_target].value || "default"}
        browse={JS.push("set_video_target", target: @target) |> toggle_drawer("#video-picker")}
        remove={JS.push("reset_video", target: @target)}
        video_hook_id={@video_hook_id}
      />
      <:footer>
        <button type="button" class="btn btn--primary" phx-click={hide_modal("#var-#{@field.id}-video-config")}>{gettext(
          "Done"
        )}</button>
      </:footer>
    </Content.modal>
    """
  end

  def gallery_modal(assigns) do
    objects = gallery_objects(assigns.gallery)
    allowed_types = assigns.field[:gallery_allowed_types].value || [:image, :video]

    assigns =
      assigns
      |> assign(:objects, objects)
      |> assign(:allowed_types, allowed_types)

    ~H"""
    <Content.modal
      title={gettext("Gallery")}
      icon="layout-grid"
      subtitle={I18nString.localized(@field[:label].value)}
      id={"var-#{@field.id}-gallery-config"}
      wide
    >
      <div
        id={"#{@field.id}-gallery-uploader"}
        class="gallery-input media-gallery media-gallery--variable"
        phx-hook="Brando.UploadTrigger"
        data-kind={"#{@upload_kind}_gallery"}
        data-component-id={@component_id}
        data-var-key={@var_key}
        data-upload-label={I18nString.localized(@field[:label].value)}
        data-asset-type="image"
        data-config-target={@field[:gallery_image_config_target].value || "default"}
        data-video-config-target={@field[:gallery_video_config_target].value || "default"}
        data-allowed-types={Enum.join(@allowed_types, ",")}
        data-folder-browser="true"
        data-click-mode="trigger"
        data-accept="image/*,video/*"
      >
        <input type="file" class="file-input" multiple />
        <div
          id={"#{@field.id}-gallery-modal-progress"}
          class="media-field-progress"
          phx-update="ignore"
          role="status"
          aria-live="polite"
        >
        </div>
        <div class="media-field-drop" aria-hidden="true">{gettext("Drop to add to this gallery")}</div>
        <div class="gallery-workspace-toolbar">
          <div class="gallery-workspace-context">
            <h3>{ngettext("%{count} item", "%{count} items", length(@objects))}</h3><p>
              {gettext("Drop images or videos here to add them.")}
            </p>
          </div>
          <div class="actions segmented-buttons">
            <button type="button" class="media-button primary upload-trigger">
              <.icon name="upload" />{gettext("Upload")}
            </button>
            <MediaField.icon_button
              :if={:image in @allowed_types}
              icon="images"
              label={gettext("Select images")}
              phx-click={JS.push("set_gallery_image_target", target: @target) |> toggle_drawer("#image-picker")}
            />
            <MediaField.icon_button
              :if={:video in @allowed_types}
              icon="film"
              label={gettext("Select videos")}
              phx-click={JS.push("set_gallery_video_target", target: @target) |> toggle_drawer("#video-picker")}
            />
          </div>
        </div>
        <div :if={@objects == []} class="gallery-workspace-empty">
          <.icon name="image" />
          <h3>{gettext("Build your gallery")}</h3>
          <p>{gettext("Upload media or choose from your library.")}</p>
        </div>
        <div :if={@objects != []} class="gallery-workspace-items" role="list" aria-label={gettext("Gallery items")}>
          <div
            :for={{object, index} <- Enum.with_index(@objects)}
            class="gallery-object gallery-workspace-item"
            role="listitem"
          >
            <span class="gallery-item-position">{String.pad_leading(to_string(index + 1), 2, "0")}</span>
            <div class="gallery-item-preview">
              <img :if={object.image} src={Utils.img_url(object.image, :small, prefix: Utils.media_url())} alt="" />
              <%= if object.video do %>
                <%= cond do %>
                  <% cover = Brando.Videos.Helpers.cover_image(object.video) -> %>
                    <Content.image image={cover} size={:smallest} />
                  <% match?(%Brando.Files.File{}, object.video.file) -> %>
                    <.icon name="film" />
                    <video
                      class="gallery-video-preview"
                      muted
                      preload="metadata"
                      src={Utils.media_url(object.video.file) <> "#t=0.1"}
                      aria-label={gettext("Video preview")}
                    />
                  <% true -> %>
                    <.icon name="film" />
                <% end %>
              <% end %>
            </div>
            <div class="gallery-item-info">
              <span class="gallery-item-name">{if object.image,
                do: Path.basename(object.image.path),
                else: object.video.title || gettext("Untitled video")}</span>
              <span class="gallery-item-meta">
                <%= if object.image do %>
                  {gettext("Image")}<span>·</span>{object.image.width} × {object.image.height}
                <% else %>
                  {gettext("Video")}
                <% end %>
              </span>
            </div>
            <button
              type="button"
              class="gallery-item-remove"
              aria-label={
                gettext("Remove %{name}",
                  name: if(object.image, do: Path.basename(object.image.path), else: object.video.title || gettext("video"))
                )
              }
              phx-click={JS.push("remove_gallery_object", target: @target, value: %{id: object.id})}
            >
              <.icon name="x" /><span>{gettext("Remove")}</span>
            </button>
          </div>
        </div>
      </div>
      <:footer>
        <button
          :if={@gallery}
          type="button"
          class="gallery-reset-button"
          phx-click={JS.push("reset_gallery", target: @target)}
        >{gettext("Reset gallery")}</button>
        <button type="button" class="btn btn--primary" phx-click={hide_modal("#var-#{@field.id}-gallery-config")}>{gettext(
          "Done"
        )}</button>
      </:footer>
    </Content.modal>
    """
  end

  defp gallery_objects(nil), do: []
  defp gallery_objects(%{gallery_objects: %Ecto.Association.NotLoaded{}}), do: []
  defp gallery_objects(%{gallery_objects: objects}) when is_list(objects), do: objects
  defp gallery_objects(_), do: []

  def handle_event("focus", _, socket) do
    {:noreply, socket}
  end

  def handle_event("add_select_var_option", _, %{assigns: %{list: list, var: var}} = socket) do
    %{data: %schema{}} = changeset = list.form.source
    key = changeset |> SubformHelpers.row_keys(list.field) |> Enum.at(var.index)
    option = SubformHelpers.new_row(%Brando.Content.Var.Option{label: "label", value: "option"})
    SubformHelpers.edit_rows(schema, {list.field, key, :options}, [{:insert, option, :last}])
    {:noreply, socket}
  end

  def handle_event("set_target", _, %{assigns: %{myself: myself}} = socket) do
    config_target = socket.assigns.var[:config_target].value || "default"

    send_update(
      BrandoAdmin.Components.ImagePicker,
      id: "image-picker",
      config_target: config_target,
      event_target: myself,
      multi: false,
      # "Selection means current editing state" (uploads skill) — reopening the
      # picker must mark what the var currently holds, saved or not. The sibling
      # `set_file_target` below already did this; images did not.
      selected_images: List.wrap(socket.assigns.image_id)
    )

    {:noreply, socket}
  end

  def handle_event("set_file_target", _, %{assigns: %{myself: myself}} = socket) do
    config_target = socket.assigns.var[:config_target].value || "default"

    send_update(
      BrandoAdmin.Components.FilePicker,
      id: "file-picker",
      config_target: config_target,
      event_target: myself,
      multi: false,
      selected_files: if(socket.assigns.file_id, do: [socket.assigns.file_id], else: [])
    )

    {:noreply, socket}
  end

  def handle_event("set_video_target", _, %{assigns: %{myself: myself}} = socket) do
    config_target = socket.assigns.var[:config_target].value || "default"

    send_update(BrandoAdmin.Components.VideoPicker,
      id: "video-picker",
      config_target: config_target,
      event_target: myself,
      pick_context: socket.assigns.key,
      multi: false,
      current_user: current_user(socket.assigns.current_user_id),
      selected_videos: if(socket.assigns.video_id, do: [socket.assigns.video_id], else: [])
    )

    {:noreply, socket}
  end

  def handle_event("set_gallery_image_target", _, %{assigns: %{myself: myself}} = socket) do
    gallery = socket.assigns.gallery

    send_update(BrandoAdmin.Components.ImagePicker,
      id: "image-picker",
      config_target: socket.assigns.var[:gallery_image_config_target].value || "default",
      event_target: myself,
      multi: true,
      selected_images: gallery_media_ids(gallery, :image_id)
    )

    {:noreply, socket}
  end

  def handle_event("set_gallery_video_target", _, %{assigns: %{myself: myself}} = socket) do
    gallery = socket.assigns.gallery

    send_update(BrandoAdmin.Components.VideoPicker,
      id: "video-picker",
      config_target: socket.assigns.var[:gallery_video_config_target].value || "default",
      event_target: myself,
      multi: true,
      current_user: current_user(socket.assigns.current_user_id),
      selected_videos: gallery_media_ids(gallery, :video_id)
    )

    {:noreply, socket}
  end

  def handle_event("reset_image", _, socket) do
    socket
    |> assign(:image, nil)
    |> assign(:image_id, nil)
    |> on_change(%{image: nil, image_id: nil})
    |> then(&{:noreply, &1})
  end

  def handle_event("reset_file", _, socket) do
    socket
    |> assign(:file, nil)
    |> assign(:file_id, nil)
    |> on_change(%{file: nil, file_id: nil})
    |> then(&{:noreply, &1})
  end

  def handle_event("reset_video", _, socket) do
    socket
    |> assign(:video, nil)
    |> assign(:video_id, nil)
    |> on_change(%{video: nil, video_id: nil})
    |> then(&{:noreply, &1})
  end

  # -- Provider uploads, from a video var's own upload hook --

  # The picker knows the editor, and creates the video with the var's config.
  # The var's key goes with the request: an entry's vars are rendered by row,
  # and a row moved meanwhile shows another var.
  def handle_event("get_video_upload_url", params, socket) do
    ProviderVideoUpload.initiate_in_picker(socket.assigns.provider_config_target, params)
    {:noreply, ProviderVideoUpload.remember(socket, params, socket.assigns.video_id, socket.assigns.key)}
  end

  # The file is with the provider; the var shows the video from now on,
  # unless another one, or another var, was chosen meanwhile. An upload it
  # cannot complete is answered with why, which the var shows.
  def handle_event("video_upload_complete", params, socket) do
    {still_shown?, socket} =
      ProviderVideoUpload.still_shown?(socket, params["request_ref"], socket.assigns.video_id, socket.assigns.key)

    case ProviderVideoUpload.complete(ProviderVideoUpload.actor(socket), params) do
      {:ok, video} when still_shown? -> show_uploaded_video(socket, video.id)
      {:ok, _video} -> {:noreply, socket}
      failed -> {:reply, %{error: ProviderVideoUpload.complete_error_message(failed)}, socket}
    end
  end

  # Progress and failures show in the var and the upload drawer, both
  # client-side.
  def handle_event("video_upload_progress", _params, socket), do: {:noreply, socket}
  def handle_event("upload_error", _params, socket), do: {:noreply, socket}

  def handle_event("reset_gallery", _, %{assigns: %{source_locked: true}} = socket),
    do: {:noreply, refuse_gallery_change(socket, "reset_gallery")}

  def handle_event("reset_gallery", _, socket) do
    socket
    |> assign(:gallery, nil)
    |> assign(:gallery_id, nil)
    |> on_change(%{gallery: nil, gallery_id: nil})
    |> then(&{:noreply, &1})
  end

  def handle_event("select_image", %{"id" => image_id}, %{assigns: %{type: :image}} = socket) do
    image = Brando.Images.get_image!(image_id)

    socket
    |> assign(:image_id, image.id)
    |> assign(:image, image)
    |> on_change(%{image: image, image_id: image.id})
    |> then(&{:noreply, &1})
  end

  def handle_event("select_file", %{"id" => file_id}, socket) do
    file = Brando.Files.get_file!(file_id)

    socket
    |> assign(:file_id, file.id)
    |> assign(:file, file)
    |> on_change(%{file: file, file_id: file.id})
    |> then(&{:noreply, &1})
  end

  def handle_event("select_video", %{"id" => video_id}, %{assigns: %{type: :video}} = socket) do
    {:ok, video} = get_video(video_id)
    show_video(socket, video)
  end

  def handle_event("select_image", %{"id" => image_id} = params, %{assigns: %{type: :gallery}} = socket) do
    {:noreply, pick_gallery_media(socket, :image, image_id, params)}
  end

  def handle_event("select_video", %{"id" => video_id} = params, %{assigns: %{type: :gallery}} = socket) do
    {:noreply, pick_gallery_media(socket, :video, video_id, params)}
  end

  def handle_event("remove_gallery_object", %{"id" => object_id}, socket) do
    {:noreply, remove_gallery_object(socket, object_id)}
  end

  def handle_event("toggle_visible", _, socket) do
    {:noreply, update(socket, :visible, &(!&1))}
  end

  # Trashed since the upload completed, it cannot be shown
  defp show_uploaded_video(socket, video_id) do
    case get_video(video_id) do
      {:ok, video} -> show_video(socket, video)
      _missing -> {:reply, %{error: ProviderVideoUpload.complete_error_message(:error)}, socket}
    end
  end

  defp get_video(video_id), do: Brando.Videos.get_video(%{matches: %{id: video_id}, preload: [:thumbnail, :file]})

  defp show_video(socket, video) do
    socket
    |> assign(:video_id, video.id)
    |> assign(:video, video)
    |> on_change(%{video: video, video_id: video.id})
    |> then(&{:noreply, &1})
  end

  defp pick_gallery_media(socket, media_type, media_id, params) do
    media_id = normalize_id(media_id)
    id_field = if media_type == :image, do: :image_id, else: :video_id
    objects = gallery_objects(socket.assigns.gallery)

    {uses, others} = Enum.split_with(objects, &(Map.get(&1, id_field) == media_id))

    # A click can ask for what is done already
    case {SubformHelpers.pick?(params, uses != []), uses} do
      {true, []} ->
        persist_gallery(socket, objects ++ [%{id_field => media_id, creator_id: socket.assigns.current_user_id}])

      {false, [_ | _]} ->
        persist_gallery(socket, others)

      _ ->
        socket
    end
  end

  defp remove_gallery_object(socket, object_id) do
    object_id = normalize_id(object_id)
    objects = Enum.reject(gallery_objects(socket.assigns.gallery), &(&1.id == object_id))
    persist_gallery(socket, objects)
  end

  defp persist_gallery(socket, objects, opts \\ [])

  # In a synchronized translation the variable holds the source's gallery
  # (`Brando.Translations.Sync` gives it the source's `gallery_id`), and a
  # write from here would reach the source and every translation without
  # passing the save's check (`Brando.Translations.check_target_save/4`).
  defp persist_gallery(%{assigns: %{source_locked: true}} = socket, _objects, _opts),
    do: refuse_gallery_change(socket, "gallery write")

  defp persist_gallery(socket, objects, opts) do
    case own_gallery_first(socket, objects) do
      {socket, objects} ->
        write_gallery(socket, objects, opts)

      :refuse ->
        send(self(), {:toast, gettext("You do not have permission for this action.")})
        socket
    end
  end

  defp write_gallery(socket, objects, opts) do
    gallery = socket.assigns.gallery
    result = if own_gallery?(socket, gallery), do: save_objects(socket, gallery, objects), else: {:error, :forbidden}

    case result do
      {:ok, saved_gallery} ->
        saved_gallery =
          Repo.preload(
            saved_gallery,
            [gallery_objects: [:image, video: [:thumbnail, :file]]],
            force: true
          )

        if Keyword.get(opts, :notify_pickers?, true), do: notify_gallery_pickers(saved_gallery)

        socket
        |> assign(:own_gallery_ids, MapSet.put(Map.get(socket.assigns, :own_gallery_ids, MapSet.new()), saved_gallery.id))
        |> assign(:gallery, saved_gallery)
        |> assign(:gallery_id, saved_gallery.id)
        |> on_change(%{gallery: saved_gallery, gallery_id: saved_gallery.id})

      {:error, :forbidden} ->
        send(self(), {:toast, gettext("You do not have permission for this action.")})
        socket

      {:error, changeset} ->
        put_flash(socket, :error, gettext("Could not update gallery: %{error}", error: inspect(changeset.errors)))
    end
  end

  defp save_objects(socket, nil, objects) do
    config_target = Brando.Assets.ConfigTarget.serialize({"gallery", Brando.Content.Var, :gallery})
    Brando.Galleries.save_gallery(nil, gallery_params(socket, config_target, objects), gallery_actor(socket))
  end

  # Another editor can have changed the gallery since it was shown here. What
  # this editor put in or took out goes on what it holds now, and the next
  # writer waits.
  defp save_objects(socket, %{id: id} = shown, objects) do
    Repo.transaction(fn ->
      case Repo.one(from(g in Brando.Galleries.Gallery, where: g.id == ^id, lock: "FOR UPDATE")) do
        nil ->
          save_or_rollback(save_objects(socket, nil, Enum.map(objects, &Map.drop(&1, [:id, :gallery_id]))))

        gallery ->
          gallery = Repo.preload(gallery, @own_gallery_preload)
          params = gallery_params(socket, gallery.config_target, changed_objects(gallery, shown, objects))
          save_or_rollback(Brando.Galleries.save_gallery(gallery, params, gallery_actor(socket)))
      end
    end)
  end

  defp save_or_rollback({:ok, gallery}), do: gallery
  defp save_or_rollback({:error, reason}), do: Repo.rollback(reason)

  defp changed_objects(gallery, shown, objects) do
    removed = Enum.map(gallery_objects(shown), & &1.id) -- Enum.map(objects, &Map.get(&1, :id))
    kept = gallery |> gallery_objects() |> Enum.reject(&(&1.id in removed))
    media = &{Map.get(&1, :image_id), Map.get(&1, :video_id)}
    held = Enum.map(kept, media)
    kept ++ Enum.reject(objects, &(Map.get(&1, :id) || media.(&1) in held))
  end

  defp gallery_params(socket, config_target, objects) do
    current_user_id = normalize_id(socket.assigns.current_user_id)

    objects =
      for {object, sequence} <- Enum.with_index(objects) do
        object
        |> Brando.Galleries.slim_gallery_object()
        |> Map.put(:sequence, sequence)
        |> Map.update(:creator_id, current_user_id, &normalize_id(&1 || current_user_id))
      end

    %{config_target: config_target, gallery_objects: objects}
  end

  defp refuse_gallery_change(socket, what) do
    Logger.warning("RenderVar (#{socket.assigns.key}) refused #{what} in a synchronized translation")
    send(self(), {:toast, gettext("Media follows the source; choose it there.")})
    socket
  end

  # `gallery_id` round-trips through the form, so a crafted payload could
  # name a gallery another entry shows. Written from here are the gallery the
  # var had when this component mounted or that it saved since (a moved
  # block keeps its component, an inserted module's var mounts with its
  # gallery), the one the var stores in the database, and one nothing uses
  # yet (a copied block's). The gallery grant applies to each.
  defp own_gallery?(_socket, nil), do: true

  defp own_gallery?(socket, %{id: gallery_id}) do
    gallery_id in Map.get(socket.assigns, :own_gallery_ids, []) or stored_gallery_id(socket) == gallery_id or
      not Brando.Galleries.gallery_in_use?(gallery_id)
  end

  defp stored_gallery_id(socket) do
    case socket.assigns.var[:id].value do
      id when id in [nil, ""] -> nil
      id -> Repo.one(from(v in Brando.Content.Var, where: v.id == ^id, select: v.gallery_id))
    end
  end

  # The view's user. `current_user_id` is the var's creator when the parent
  # passes none, so it is only the fallback.
  defp gallery_actor(socket) do
    BrandoAdmin.Authorization.current_actor() || current_user(socket.assigns.current_user_id)
  end

  defp notify_gallery_pickers(gallery) do
    send_update(BrandoAdmin.Components.ImagePicker,
      id: "image-picker",
      selected_images: gallery_media_ids(gallery, :image_id)
    )

    send_update(BrandoAdmin.Components.VideoPicker,
      id: "video-picker",
      selected_videos: gallery_media_ids(gallery, :video_id)
    )
  end

  defp gallery_media_ids(gallery, id_field) do
    gallery
    |> gallery_objects()
    |> Enum.map(&Map.get(&1, id_field))
    |> Enum.reject(&is_nil/1)
  end

  defp normalize_id(id) when is_integer(id), do: id
  defp normalize_id(id) when is_binary(id), do: String.to_integer(id)

  defp current_user(nil), do: nil
  defp current_user(user_id), do: Repo.get(Brando.Users.User, user_id)

  # Entry-level vars have no owning block component (`on_change` unset) — their
  # FKs live in the parent entry form's changeset. Sync the picked/reset value
  # by driving the hidden FK input through the `b:validate` client contract
  # (set value + dispatch input): a silent local assign would strand resets
  # (the hidden input falls back to the stale changeset value on the next
  # patch) and defer picks until an unrelated validate happens to fire.
  def on_change(%{assigns: %{on_change: nil}} = socket, data) do
    case var_fk_change(data) do
      {field, value} ->
        commit_table_media(socket.assigns, field, value)

        push_event(socket, "b:validate", %{
          target: socket.assigns.var[field].name,
          value: value || ""
        })

      nil ->
        socket
    end
  end

  def on_change(%{assigns: %{on_change: on_change}} = socket, data) do
    var_key = socket.assigns.key
    var_type = socket.assigns.type

    params = %{
      event: "update_block_var",
      var_key: var_key,
      var_type: var_type,
      data: data
    }

    on_change.(params)
    socket
  end

  # A table cell also belongs to a block. Its input may not have received
  # the patch by the time the editor asks the block field for its changes.
  defp commit_table_media(%{table_row: %{target: target, key: key}, type: type, key: var}, field, value)
       when is_binary(key) and type in @media_types do
    send_update(target, event: "update_table_media", row_key: key, var_key: var, field: field, value: value)
  end

  defp commit_table_media(_assigns, _field, _value), do: :ok

  defp var_fk_change(%{image_id: image_id}), do: {:image_id, image_id}
  defp var_fk_change(%{file_id: file_id}), do: {:file_id, file_id}
  defp var_fk_change(%{video_id: video_id}), do: {:video_id, video_id}
  defp var_fk_change(%{gallery_id: gallery_id}), do: {:gallery_id, gallery_id}
  defp var_fk_change(%{identifier: identifier}), do: {:identifier_id, identifier && identifier.id}
  defp var_fk_change(_), do: nil
end
