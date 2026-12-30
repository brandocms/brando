defmodule BrandoAdmin.Components.Form.Input.Gallery do
  @moduledoc """
  The input of a gallery field, on an entry, in a subform's row or on a
  transformer's card.

  It draws the pictures the form has (`Form.EntryRows`) and keeps none of its
  own. What an editor does to one goes to the form by the picture's key, so a
  reply that comes late finds it where it is by then, or not at all. A
  picture's first save gives it another key, whoever saves, so what is open or
  waits for an answer goes by its name, which stays
  (`SubformHelpers.row_name/1`). One image can be in a gallery twice.
  """
  use BrandoAdmin, :live_component
  use Gettext, backend: Brando.Gettext

  import Brando.Utils, only: [loaded_assoc?: 2]

  alias Brando.Images.Focal
  alias Brando.Uploads
  alias Brando.Utils
  alias BrandoAdmin.Components.Assets.MediaField
  alias BrandoAdmin.Components.Content
  alias BrandoAdmin.Components.Form
  alias BrandoAdmin.Components.Form.Input
  alias BrandoAdmin.Components.Form.Input.Blocks.TipTapLinkDialog
  alias BrandoAdmin.Components.Form.Input.Gallery.Media
  alias BrandoAdmin.Components.Form.Input.Gallery.ObjectConfig
  alias BrandoAdmin.Components.Form.Input.Gallery.Tile
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias BrandoAdmin.Components.Form.Primitives
  alias BrandoAdmin.Components.ImagePicker
  alias BrandoAdmin.Components.VideoPicker
  alias BrandoAdmin.LiveView.Form.ProcessingWatch

  # prop form, :form
  # prop field, :atom
  # prop label, :string
  # prop placeholder, :string
  # prop instructions, :string
  # prop opts, :list, default: []
  # prop current_user, :map

  # data class, :string
  # data monospace, :boolean
  # data disabled, :boolean
  # data debounce, :integer
  # data compact, :boolean

  # prop row, :any — `{fields, key}`, the row the field is in when its form
  #   isn't the entry's (a transformer's card)

  # data owner, :any — the same for any row, nil on the entry itself
  # data only_row, :string — its key, when it is the row of a one-to-one field
  # data placements, :list — the pictures (`Media.placements/1`)
  # data preview_layout, :atom — the view the admin shows, :grid or :list. Starts
  #   at the blueprint's `layout:` and follows the view switch; never saved.
  # data text_editor, :map — the open caption/alt popover, `%{key, kind}` with the picture's name
  # data config_modal, :map — the picture whose settings are open, as they were then

  def update(%{event: "update_object_config", key: key, config: config}, socket) do
    socket = if find(socket, key), do: put_config(socket, key, config), else: BrandoAdmin.Toast.picture_gone(socket)
    {:ok, assign(socket, :config_modal, nil)}
  end

  def update(%{event: "close_config_modal"}, socket), do: {:ok, assign(socket, :config_modal, nil)}

  # An image or a video in the gallery finished processing, whoever put it in
  # (`ProcessingWatch`)
  def update(%{event: event} = params, socket) when event in ["image_processed", "video_processed"] do
    send_update(Form, id: form_id(socket), event: "gallery_media_processed", media: params[:image] || params[:video])
    {:ok, socket}
  end

  # "Save as new copy" in the image editor (`Form.image_editor_copy_created/2`):
  # the copy takes the place of the picture the editor was opened from, which
  # keeps its caption and alt text. If that is gone, or shows another image by
  # now, the copy stays in the library.
  def update(%{event: "image_editor_new_copy", new_image: new_image, old_image_id: old} = params, socket) do
    case find(socket, params[:gallery_object]) do
      %{key: key, object: %{image_id: ^old}} -> {:ok, edit(socket, [{:put, key, %{image_id: new_image.id}}])}
      _ -> {:ok, socket}
    end
  end

  def update(%{event: "video_created_from_url", video_data: %{id: id}}, socket),
    do: {:ok, click(socket, :video, id, %{"pick" => true})}

  # A video uploaded in the picker
  def update(%{event: "select_video", id: id}, socket) do
    case Media.uploaded_video(id, socket.assigns.current_user) do
      {:ok, op} -> {:ok, edit(socket, [op])}
      _ -> {:ok, socket}
    end
  end

  def update(assigns, socket) do
    schema = assigns.field.form.data.__struct__
    config_target = Brando.Assets.ConfigTarget.serialize({"gallery", schema, assigns.field.field})
    {image_config, _resolved_target} = Uploads.resolve_image_config(config_target)
    {video_config, _resolved_target} = Uploads.resolve_video_config(config_target)

    {:ok,
     socket
     |> assign(assigns)
     |> prepare_input_component()
     |> assign_new(:preview_layout, fn -> initial_layout(assigns.opts[:layout]) end)
     |> assign_new(:text_editor, fn -> nil end)
     |> assign_new(:current_user, fn -> nil end)
     |> assign(:config_target, config_target)
     |> assign(:image_upload_limit, MediaField.upload_limit(image_config))
     |> assign(:video_upload_limit, MediaField.upload_limit(video_config))
     |> assign_new(:config_modal, fn -> nil end)
     |> assign(:video_upload_enabled?, Uploads.video_upload_available?(video_config))
     |> assign_owner()
     |> assign_placements()
     |> watch_processing()}
  end

  # The row the gallery is in: the fields that lead to it, and its key
  defp assign_owner(%{assigns: %{row: {_, _} = row}} = socket), do: assign(socket, owner: row, only_row: nil)

  # The rows of a list say their keys in the page. The one of a one-to-one field
  # doesn't, and can be another by the time an upload lands.
  defp assign_owner(%{assigns: %{field: %{form: form}}} = socket) do
    path = Utils.get_path_from_field_name(form.name)
    fields = Enum.filter(path, &is_atom/1)
    key = SubformHelpers.path_row_key(form, path)
    assign(socket, owner: if(fields != [], do: {fields, key}), only_row: if(fields == path, do: key))
  end

  # The open caption or alt text stays with its picture, wherever that is now
  defp assign_placements(%{assigns: %{field: field, text_editor: editor}} = socket) do
    placements = field.form.source |> SubformHelpers.current_entries(field.field) |> Media.placements()

    socket
    |> Media.tell_pickers(placements)
    |> assign(:placements, placements)
    |> assign(:text_editor, if(editor && Enum.any?(placements, &(&1.name == editor.key)), do: editor))
  end

  defp watch_processing(%{assigns: %{placements: placements}} = socket) do
    socket
    |> ProcessingWatch.watch(__MODULE__, :image, Enum.map(placements, &Map.get(&1.object, :image)))
    |> ProcessingWatch.watch(__MODULE__, :video, Enum.map(placements, &Map.get(&1.object, :video)))
  end

  defp initial_layout(:list), do: :list
  defp initial_layout(_layout), do: :grid

  def render(assigns) do
    assigns =
      assigns
      |> assign(:sheet_counts, sheet_counts(assigns.placements))
      |> assign(:by_key, Map.new(assigns.placements, &{&1.key, &1}))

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
        <:value>
          {ngettext("%{count} item", "%{count} items", length(@placements), count: length(@placements))}
        </:value>
        <div class="gallery-input">
          <div
            id={"#{@field.id}-gallery-upload-trigger"}
            class={[
              "gallery-upload-wrapper media-gallery media-gallery--field",
              @placements == [] && "media-gallery--empty"
            ]}
            phx-hook="Brando.UploadTrigger"
            data-kind="entry_field_gallery"
            data-upload-label={@label}
            data-component-id={@id}
            data-asset-type="image"
            data-field={@field.field}
            data-path={Jason.encode!(if @owner, do: elem(@owner, 0), else: [])}
            data-row-key={@only_row}
            data-config-target={@config_target}
            data-folder-browser="true"
            data-click-mode="trigger"
            data-video-config-target={@config_target}
            data-allowed-types={if @video_upload_enabled?, do: "image,video", else: "image"}
            data-accept={if @video_upload_enabled?, do: "image/*,video/*", else: "image/*"}
          >
            <input type="file" class="file-input" multiple />

            <%= if @placements == [] do %>
              <div class="media-field-preview" aria-hidden="true">
                <.icon name="layers" />
              </div>
              <div class="gallery-info">
                <span class="media-field-name">{gettext("Drop media here to build your gallery")}</span>
                <span class="media-field-meta">
                  <%= if @video_upload_enabled? && @image_upload_limit != @video_upload_limit do %>
                    {gettext("Images up to %{image_size} · Videos up to %{video_size} each",
                      image_size: @image_upload_limit,
                      video_size: @video_upload_limit
                    )}
                  <% else %>
                    {gettext("Up to %{size} per file", size: @image_upload_limit)}
                  <% end %>
                </span>
              </div>
            <% end %>
            <%= if @placements == [] do %>
              <.gallery_actions myself={@myself} />
            <% else %>
              <div class="gallery-toolbar-row">
                <.gallery_actions myself={@myself} />
                <Tile.view_switch
                  id={"#{@field.id}-gallery-view"}
                  view={@preview_layout}
                  target={@myself}
                  storage_key={"brando:gallery-view:#{@field.id}"}
                />
              </div>
            <% end %>

            <%= if @placements != [] do %>
              <div
                id={"#{@field.id}-sortable-gallery-objects"}
                phx-hook="Brando.SortableAssocs"
                data-target={@myself}
                data-sortable-id={"#{@field.id}-sortable-gallery"}
                data-sortable-handle=".sort-handle"
                data-sortable-selector=".gallery-object"
                data-sortable-push-event="true"
                data-sortable-order-key="key"
                class={[
                  "gallery-objects gallery-objects--#{@preview_layout}",
                  @preview_layout == :grid && "gallery-sheet"
                ]}
              >
                <.inputs_for :let={gallery_form} field={@field}>
                  <Input.input type={:hidden} field={gallery_form[:config_target]} />

                  <.inputs_for :let={row} field={gallery_form[:gallery_objects]}>
                    <.gallery_row
                      form={row}
                      preview={
                        %{
                          id: @id,
                          myself: @myself,
                          preview_layout: @preview_layout,
                          placement: @by_key[SubformHelpers.row_key(row)],
                          index: row.index,
                          editing: editing(@text_editor, SubformHelpers.row_name(row))
                        }
                      }
                    />
                  </.inputs_for>
                </.inputs_for>
              </div>
              <Tile.legend
                :if={@preview_layout == :grid}
                images={@sheet_counts.images}
                missing_alt={@sheet_counts.missing_alt}
              />
            <% end %>

            <div
              id={"#{@field.id}-gallery-progress"}
              class="media-field-progress"
              phx-update="ignore"
              role="status"
              aria-live="polite"
            >
            </div>
            <div class="media-field-drop" aria-hidden="true">
              <.icon name="upload" /><span>{gettext("Add to gallery")}</span>
            </div>
          </div>

          <Content.modal
            id={"#{@id}-object-config-modal"}
            title={
              if(@config_modal && @config_modal.type == :video,
                do: gettext("Video configuration"),
                else: gettext("Image configuration")
              )
            }
            narrow
            close={hide_modal("##{@id}-object-config-modal") |> JS.push("close_config_modal", target: @myself)}
          >
            <.live_component
              :if={@config_modal}
              module={ObjectConfig}
              id={"#{@id}-#{@config_modal.type}-config-#{@config_modal.key}"}
              object={@config_modal}
              gallery_id={@id}
              current_user={@current_user}
            />
          </Content.modal>
        </div>
      </Primitives.field_base>
    </div>
    """
  end

  attr :myself, :any, required: true

  # Upload keeps its label; the library's images and videos are icons, named
  # by their hidden labels and shown in the shared tooltip, as every media
  # field's sources are (`MediaField.icon_button/1`).
  defp gallery_actions(assigns) do
    ~H"""
    <div class="gallery-actions">
      <div class="actions segmented-buttons">
        <button type="button" class="media-button upload-trigger">
          <.icon name="upload" />{gettext("Upload")}
        </button>
        <MediaField.icon_button
          icon="images"
          label={gettext("Select images")}
          phx-click={JS.push("set_target", target: @myself) |> toggle_drawer("#image-picker")}
        />
        <MediaField.icon_button
          icon="film"
          label={gettext("Select videos")}
          phx-click={JS.push("open_video_picker", target: @myself) |> toggle_drawer("#video-picker")}
        />
      </div>
    </div>
    """
  end

  defp editing(%{key: name, kind: kind}, name), do: kind
  defp editing(_editor, _name), do: nil

  # Keep inputs_for in charge of row order, persistent ids and hidden keys.
  # Its :let variables are untracked, so bind the one preview and the hidden
  # inputs in comprehensions that LiveView can compare across patches. A
  # picture keeps its element wherever it moves, with an open popover in it.
  defp gallery_row(assigns) do
    ~H"""
    <figure
      :for={%{placement: %{}} = preview <- [@preview]}
      id={"#{preview.id}-picture-#{preview.placement.name}"}
      class="gallery-object sort-handle draggable"
      data-key={preview.placement.key}
      data-id={Media.media_id(preview.placement.object)}
      data-index={preview.index}
    >
      <.gallery_object {preview} />
    </figure>
    <input :for={{id, name, value} <- hidden_fields(@form)} type="hidden" name={name} id={id} value={value} />
    """
  end

  # What a recovered page gives back. A validation changes the form's action
  # even when these values stay put.
  defp hidden_fields(form) do
    ids =
      for key <- [:image_id, :video_id] do
        field = form[key]
        {field.id, field.name, field.value}
      end

    key = for key <- List.wrap(SubformHelpers.new_row_key(form)), do: {nil, "#{form.name}[_key]", key}
    config = form[:config]
    ids ++ key ++ for {key, value} <- config.value || %{}, do: {nil, "#{config.name}[#{key}]", to_string(value)}
  end

  def gallery_object(%{preview_layout: :list} = assigns) do
    assigns =
      assigns
      |> assign_list_object_data(assigns.placement.object)
      |> assign(:menu_id, "#{assigns.id}-#{assigns.placement.name}-menu")

    ~H"""
    <div class="gallery-object-list-row">
      <div class="gallery-object-list-thumb">
        <%= if @thumb_url do %>
          <img src={@thumb_url} />
        <% else %>
          <div class="img-placeholder">
            <.icon name={if @media_type == :video, do: "video", else: "image"} />
          </div>
        <% end %>
      </div>
      <div class="gallery-object-list-copy">
        <div class="gallery-object-list-filename">{@display_filename}</div>
        <div :if={@display_title} class="gallery-object-list-title">{@display_title}</div>
        <div class="gallery-object-list-details">
          <span :if={@display_dir}>{@display_dir}</span>
          <span :if={@display_dimensions not in [nil, ""]}>{@display_dimensions}</span>
          <span :if={@display_formats not in [nil, ""]}>{@display_formats}</span>
        </div>
        <%= cond do %>
          <% @display_alt -> %>
            <div class="gallery-object-list-alt" title={@display_alt}>
              <span class="gallery-object-list-alt-label">{gettext("Alt")}</span>
              {truncate_text(@display_alt, 80)}
            </div>
          <% @media_type == :image -> %>
            <div class="gallery-object-list-alt is-missing">{gettext("No alt text")}</div>
          <% true -> %>
        <% end %>
      </div>
      <div class="gallery-object-list-side">
        <span class={"gallery-object-list-status gallery-object-list-status--#{@display_status_key}"}>
          <i aria-hidden="true"></i>{@display_status}
        </span>
        <div class="gallery-object-list-actions" data-sortable-filter>
          <button
            type="button"
            class="gallery-object-action-button"
            aria-label={gettext("Actions")}
            phx-click={toggle_dropdown("##{@menu_id}")}
            phx-click-away={hide_dropdown("##{@menu_id}")}
          >
            <.icon name="circle-ellipsis" />
          </button>
          <ul id={@menu_id} class="gallery-object-action-dropdown hidden">
            <li :if={@media_type == :image}>
              <button
                type="button"
                class="menu-item"
                phx-click={
                  JS.push("open_image_editor", target: @myself, value: %{key: @placement.key})
                  |> hide_dropdown("##{@menu_id}")
                  |> open_image_editor_drawer()
                }
              >
                <.icon name="square-pen" />
                {gettext("Edit image")}
              </button>
            </li>
            <li>
              <button
                type="button"
                class="menu-item"
                phx-click={
                  JS.push("open_config_modal", target: @myself, value: %{key: @placement.key})
                  |> hide_dropdown("##{@menu_id}")
                  |> show_modal("##{@id}-object-config-modal")
                }
              >
                <.icon name="settings" />
                {gettext("Configure")}
              </button>
            </li>
            <li>
              <button
                type="button"
                class="menu-item menu-item--danger"
                phx-click={remove_object(@placement, @myself) |> hide_dropdown("##{@menu_id}")}
              >
                <.icon name="trash" />
                {gettext("Remove from gallery")}
              </button>
            </li>
          </ul>
        </div>
      </div>
    </div>
    """
  end

  # Grid layout — the contact sheet shared with the gallery block (`Gallery.Tile`).
  def gallery_object(assigns) do
    assigns =
      assigns
      |> assign(:tile_id, "#{assigns.id}-tile-#{assigns.placement.name}")
      |> assign(:remove, remove_object(assigns.placement, assigns.myself))
      |> assign(:tile, tile_data(assigns.placement.object))

    ~H"""
    <Tile.tile
      id={@tile_id}
      number={@index + 1}
      media_type={@tile.media_type}
      thumb_url={@tile.thumb_url}
      processing={@tile.processing}
      caption={@tile.caption}
      alt={@tile.alt}
      editing={@editing}
      open_caption={open_text_editor(@placement.key, :caption, @myself)}
      open_alt={open_text_editor(@placement.key, :alt, @myself)}
    >
      <:actions>
        <button
          :if={@tile.media_type == :image}
          type="button"
          class="edit-image-btn"
          aria-label={gettext("Edit image")}
          data-tooltip={gettext("Edit image")}
          phx-click={
            JS.push("open_image_editor", target: @myself, value: %{key: @placement.key})
            |> open_image_editor_drawer()
          }
        >
          <.icon name="square-pen" />
        </button>
        <button
          type="button"
          class="configure-object"
          aria-label={gettext("Configure")}
          data-tooltip={gettext("Configure")}
          phx-click={
            JS.push("open_config_modal", target: @myself, value: %{key: @placement.key})
            |> show_modal("##{@id}-object-config-modal")
          }
        >
          <.icon name="settings" />
        </button>
        <button
          type="button"
          class="delete-object"
          aria-label={gettext("Remove from gallery")}
          data-tooltip={gettext("Remove from gallery")}
          phx-click={@remove}
        >
          <.icon name="x" />
        </button>
      </:actions>
      <:editor :if={@editing}>
        <Tile.text_editor
          id={"#{@tile_id}-#{@editing}-editor"}
          kind={@editing}
          filename={@tile.filename}
          value={if @editing == :caption, do: @tile.caption_override, else: @tile.alt_override}
          placeholder={@tile.alt_library}
          target={@myself}
          save_event="save_object_text"
          close_event="close_text_editor"
          params={%{key: @placement.name, kind: @editing}}
        />
      </:editor>
    </Tile.tile>
    """
  end

  defp open_text_editor(key, kind, myself),
    do: JS.push("open_text_editor", target: myself, value: %{key: key, kind: kind})

  # Per-object overrides live in the object's `config`: an image's caption is
  # `"title"`, a video's is `"caption"` (its `"title"` names the player), and
  # only images have `"alt"`.
  defp tile_data(object) do
    config = object_config(object)

    cond do
      Map.get(object, :image_id) && loaded_assoc?(object, :image) -> image_tile_data(object.image, config)
      Map.get(object, :video_id) && loaded_assoc?(object, :video) -> video_tile_data(object.video, config)
      true -> unloaded_tile_data(object)
    end
  end

  defp image_tile_data(image, config) do
    alt_library = Brando.Images.text(image, :alt, nil)

    %{
      media_type: :image,
      thumb_url: thumb_url_for_image(image),
      processing: image.status != :processed,
      filename: image.path && Path.basename(image.path),
      caption: Tile.caption_state(config["title"], Brando.Images.text(image, :title, nil)),
      caption_override: config["title"],
      alt: Tile.alt_state(config["alt"], alt_library),
      alt_override: config["alt"],
      alt_library: alt_library
    }
  end

  defp video_tile_data(video, config) do
    %{
      media_type: :video,
      thumb_url: Brando.Videos.Helpers.thumbnail_url(video),
      processing: false,
      filename: video.title || video.remote_id,
      caption: Tile.caption_state(config["caption"], video.caption),
      caption_override: config["caption"],
      alt: nil,
      alt_override: nil,
      alt_library: nil
    }
  end

  defp unloaded_tile_data(object) do
    media_type = if Map.get(object, :image_id), do: :image, else: :video

    %{
      media_type: media_type,
      thumb_url: nil,
      processing: false,
      filename: nil,
      caption: %{set?: false, html: nil},
      caption_override: nil,
      alt: if(media_type == :image, do: %{set?: false, text: nil}),
      alt_override: nil,
      alt_library: nil
    }
  end

  defp object_config(object) do
    case Map.get(object, :config) do
      config when is_map(config) -> Map.new(config, fn {key, value} -> {to_string(key), value} end)
      _ -> %{}
    end
  end

  # Images and how many of them have no alt text, neither for this gallery nor
  # in the library. Videos have no alt text and are not counted.
  defp sheet_counts(placements) do
    images = for %{object: %{image_id: id} = object} <- placements, id && loaded_assoc?(object, :image), do: object

    missing =
      Enum.count(images, fn object ->
        not Tile.alt_state(object_config(object)["alt"], Brando.Images.text(object.image, :alt, nil)).set?
      end)

    %{images: length(images), missing_alt: missing}
  end

  # A server event rather than the gallery's drop param, which names a place
  defp remove_object(%{key: key}, myself), do: JS.push("remove_object", target: myself, value: %{key: key})

  defp assign_list_object_data(assigns, obj) when is_map_key(obj, :image_id) and not is_nil(obj.image_id) do
    if loaded_assoc?(obj, :image) do
      image = obj.image

      assigns
      |> assign(:media_type, :image)
      |> assign(:thumb_url, thumb_url_for_image(image))
      |> assign(:display_filename, Path.basename(image.path))
      |> assign(:display_dir, Path.dirname(image.path))
      |> assign(:display_title, list_caption(obj, "title", Brando.Images.text(image, :title, nil)))
      |> assign(:display_alt, Tile.alt_state(object_config(obj)["alt"], Brando.Images.text(image, :alt, nil)).text)
      |> assign(:display_dimensions, "#{image.width}\u00d7#{image.height}")
      |> assign(:display_formats, format_image_formats(image.formats))
      |> assign(:display_status, format_status(image.status))
      |> assign(:display_status_key, image.status)
    else
      assign_list_object_defaults(assigns, :image)
    end
  end

  defp assign_list_object_data(assigns, obj) do
    if Map.get(obj, :video_id) && loaded_assoc?(obj, :video) do
      video = obj.video

      assigns
      |> assign(:media_type, :video)
      |> assign(:thumb_url, Brando.Videos.Helpers.thumbnail_url(video))
      |> assign(:display_filename, video.title || video.remote_id || "-")
      |> assign(:display_dir, video.source_url)
      |> assign(:display_title, list_caption(obj, "caption", video.caption))
      |> assign(:display_alt, nil)
      |> assign(:display_dimensions, gettext("Video"))
      |> assign(:display_formats, "")
      |> assign(:display_status, format_status(video.status))
      |> assign(:display_status_key, video.status)
    else
      assign_list_object_defaults(assigns, :video)
    end
  end

  # The list shows one line of plain text: the placement caption with its
  # markup stripped, else the library text.
  defp list_caption(object, key, library_text) do
    Brando.Captions.plain(object_config(object)[key]) || Brando.Captions.plain(library_text)
  end

  defp assign_list_object_defaults(assigns, type) do
    assigns
    |> assign(:media_type, type)
    |> assign(:thumb_url, nil)
    |> assign(:display_filename, "-")
    |> assign(:display_dir, nil)
    |> assign(:display_title, nil)
    |> assign(:display_alt, nil)
    |> assign(:display_dimensions, "-")
    |> assign(:display_formats, "")
    |> assign(:display_status, "-")
    |> assign(:display_status_key, :unknown)
  end

  defp thumb_url_for_image(%{status: :processed} = image) do
    Utils.img_url(image, :thumb, prefix: Utils.media_url())
  end

  defp thumb_url_for_image(_image), do: nil

  defp format_image_formats(formats) when is_list(formats) do
    formats
    |> Enum.reject(&(&1 == :original))
    |> Enum.map_join(", ", &to_string/1)
    |> case do
      "" -> "-"
      str -> str
    end
  end

  defp format_image_formats(_), do: "-"

  defp format_status(status) when is_atom(status) do
    status |> to_string() |> String.replace("_", " ") |> String.capitalize()
  end

  defp format_status(status) when is_binary(status), do: status
  defp format_status(_), do: "-"

  defp truncate_text(text, max_length) when byte_size(text) > max_length do
    String.slice(text, 0, max_length) <> "..."
  end

  defp truncate_text(text, _max_length), do: text

  defp config_modal(%{name: name, object: object}) do
    settings = %{key: name, config: object_config(object)}

    cond do
      Map.get(object, :image_id) && loaded_assoc?(object, :image) ->
        Map.merge(settings, %{type: :image, media: object.image})

      Map.get(object, :video_id) && loaded_assoc?(object, :video) ->
        Map.merge(settings, %{type: :video, media: object.video})

      true ->
        nil
    end
  end

  defp config_modal(nil), do: nil

  defp build_crop_groups_for(image) do
    case Brando.Images.get_config_for(image) do
      {:ok, config} -> Form.build_crop_groups(config.sizes)
      _ -> []
    end
  end

  def handle_event("open_config_modal", params, socket),
    do: {:noreply, assign(socket, :config_modal, socket |> find(params) |> config_modal())}

  def handle_event("close_config_modal", _, socket) do
    {:noreply, assign(socket, :config_modal, nil)}
  end

  def handle_event("set_gallery_view", %{"view" => view}, socket) do
    case Tile.parse_view(view) do
      nil -> {:noreply, socket}
      view -> {:noreply, assign(socket, preview_layout: view, text_editor: nil)}
    end
  end

  def handle_event("open_text_editor", %{"kind" => kind} = params, socket) when kind in ["caption", "alt"] do
    case find(socket, params) do
      %{name: name, object: object} ->
        if text_config_key(object, kind),
          do: {:noreply, assign(socket, :text_editor, %{key: name, kind: String.to_existing_atom(kind)})},
          else: {:noreply, socket}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("close_text_editor", _, socket) do
    {:noreply, assign(socket, :text_editor, nil)}
  end

  # Writes the same `config` the image/video configuration modal writes, so
  # the two stay in step. The caption is rich text; alt text stays plain.
  def handle_event("save_object_text", %{"kind" => kind, "value" => value} = params, socket)
      when kind in ["caption", "alt"] and is_binary(value) do
    socket =
      case find(socket, params) do
        %{key: key, object: object} ->
          text = if kind == "caption", do: Brando.Captions.normalize(value), else: plain_text(value)
          if name = text_config_key(object, kind), do: put_config(socket, key, %{name => text}), else: socket

        nil ->
          BrandoAdmin.Toast.picture_gone(socket)
      end

    {:noreply, assign(socket, :text_editor, nil)}
  end

  # The caption editor's rich text pushes these to its target.
  def handle_event("focus", _, socket), do: {:noreply, socket}

  def handle_event("tiptap_link_dialog", params, socket) do
    TipTapLinkDialog.open(params, content_language(socket))
    {:noreply, socket}
  end

  def handle_event("tiptap_link_result", params, socket) do
    TipTapLinkDialog.receive_result(params)
    {:noreply, socket}
  end

  def handle_event("open_image_editor", params, socket) do
    case find(socket, params) do
      %{name: name, object: %{image_id: id}} when not is_nil(id) -> open_image_editor(socket, name, id)
      _ -> {:noreply, socket}
    end
  end

  # The pictures named, in their new order. One that isn't named was put in
  # since, and stays where it is.
  def handle_event("reposition", %{"order" => order}, socket) when is_list(order) do
    keys = for name <- order, %{key: key} <- [find(socket, name)], do: key
    {:noreply, edit(socket, [{:reorder, keys}])}
  end

  def handle_event("reposition", _, socket), do: {:noreply, socket}

  def handle_event("remove_object", params, socket) do
    case find(socket, params) do
      %{key: key} -> {:noreply, edit(socket, [{:remove, key}])}
      nil -> {:noreply, socket}
    end
  end

  def handle_event("set_target", _, socket) do
    send_update(ImagePicker,
      id: "image-picker",
      config_target: socket.assigns.config_target,
      event_target: socket.assigns.myself,
      multi: true,
      selected_images: Media.selected_ids(socket.assigns.placements, :image_id)
    )

    {:noreply, socket}
  end

  def handle_event("select_image", %{"id" => id} = params, socket), do: {:noreply, click(socket, :image, id, params)}

  def handle_event("open_video_picker", _, socket) do
    {_video_config, video_config_target} = Uploads.resolve_video_config(socket.assigns.config_target)

    send_update(VideoPicker,
      id: "video-picker",
      config_target: video_config_target,
      event_target: socket.assigns.myself,
      multi: true,
      selected_videos: Media.selected_ids(socket.assigns.placements, :video_id)
    )

    {:noreply, socket}
  end

  def handle_event("select_video", %{"id" => id} = params, socket), do: {:noreply, click(socket, :video, id, params)}
  def handle_event("edit_image", %{"id" => _id}, socket), do: {:noreply, socket}

  defp open_image_editor(socket, name, image_id) do
    {:ok, image} = Brando.Images.get_image(image_id)

    send_update(Form,
      id: form_id(socket),
      action: :set_edit_image_from_block,
      image: image,
      block_target: {__MODULE__, socket.assigns.id},
      old_image_id: image.id,
      gallery_object: name
    )

    crop_groups = build_crop_groups_for(image)
    focal = Focal.of(image)

    # The editor's copy is handed back here (`image_editor_new_copy`), as to
    # a block.
    {:noreply,
     push_event(socket, "b:image_editor:init", %{
       image_src: Brando.Images.URL.editor_url(image),
       image_width: image.width,
       image_height: image.height,
       image_id: image.id,
       focal_x: focal.x,
       focal_y: focal.y,
       focal_mode: Focal.mode(focal),
       crop_groups: crop_groups,
       # The gallery's: an image picked from the library keeps the target it
       # was uploaded for, another field's, which the copy is not for
       config_target: socket.assigns.config_target
     })}
  end

  defp content_language(%{assigns: %{current_user: %{config: %{content_language: language}}}}), do: language
  defp content_language(_socket), do: Brando.Languages.default_language()

  defp text_config_key(object, "caption") do
    cond do
      Map.get(object, :image_id) -> "title"
      Map.get(object, :video_id) -> "caption"
      true -> nil
    end
  end

  defp text_config_key(object, "alt"), do: if(Map.get(object, :image_id), do: "alt")

  defp plain_text(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  # `settings` by name, nil for one that goes back to the library's. Only those
  # that change: a colleague can have changed another since.
  defp put_config(socket, key, settings) do
    with %{key: key, object: object} <- find(socket, key),
         held = object_config(object),
         changed when changed != %{} <- Map.reject(settings, fn {name, value} -> held[name] == value end) do
      edit(socket, [{:put, key, %{config: changed}}])
    else
      _ -> socket
    end
  end

  defp click(socket, type, id, params) do
    case Media.row(type, id, socket.assigns.current_user) do
      {:ok, row} -> edit(socket, [{:click, row, params}])
      _ -> socket
    end
  end

  # What was done to the pictures, for the form that has them
  # (`Form.EntryRows.edit/3`)
  defp edit(%{assigns: %{field: field, owner: owner}} = socket, ops) do
    gallery = with {fields, key} <- owner, do: {fields, key, field.field}
    send_update(Form, id: form_id(socket), action: :edit_rows, field: gallery || field.field, ops: ops)
    socket
  end

  # A picture by its key or its name, or by its place among those drawn
  defp find(socket, %{"key" => key}), do: find(socket, key)
  defp find(socket, %{"index" => index}), do: find(socket, index)
  defp find(%{assigns: %{placements: placements}}, index) when is_integer(index), do: Enum.at(placements, index)

  defp find(%{assigns: %{placements: placements}} = socket, key) when is_binary(key) do
    case Integer.parse(key) do
      {index, ""} -> find(socket, index)
      _ -> Enum.find(placements, &(key in [&1.key, &1.name]))
    end
  end

  defp find(_, _), do: nil

  # The entry's form. A gallery drawn by a component of the site's own can come
  # without it: the root of the form's name ("page[items][0]") is the entry's.
  defp form_id(%{assigns: %{form_id: form_id}}) when is_binary(form_id), do: form_id
  defp form_id(%{assigns: %{parent_form_id: form_id}}) when is_binary(form_id), do: form_id
  defp form_id(%{assigns: %{field: %{form: form}}}), do: "#{form.name |> String.split("[", parts: 2) |> hd()}_form"
end
