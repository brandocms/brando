defmodule BrandoAdmin.Components.Form.Input.Blocks.GalleryBlock.Object do
  @moduledoc false
  use BrandoAdmin, :component
  use Gettext, backend: Brando.Gettext

  alias Brando.Galleries.GalleryObject
  alias Brando.Images
  alias Brando.Villain.Blocks.GalleryObjectOverride
  alias BrandoAdmin.Components.Content
  alias BrandoAdmin.Components.Form.Input.Blocks.GalleryBlock.OverrideForm
  alias BrandoAdmin.Components.Form.Input.Gallery.Tile
  alias Phoenix.LiveView.JS

  # Gallery objects follow the sort order. Overrides keep their stored order,
  # so join the two by placement and keep each form's own names. Every DOM id in a
  # picture has the picture's name: what one types in is never another one's.
  def rows(assigns) do
    forms = override_forms(assigns.block_data)

    objects =
      assigns.gallery_objects
      |> Enum.zip(assigns.placements)
      |> Enum.with_index(&{&2, &1})
      |> Map.new()

    forms_of_objects = Brando.Utils.forms_from_field(assigns.gallery_form[:gallery_objects])

    rows =
      for {form, object_key} <- Enum.zip(forms_of_objects, object_keys(forms_of_objects)) do
        {obj, key} = Map.get(objects, form.index, {nil, nil})
        preview = preview_data(assigns, {form, object_key}, obj, key)
        {preview, hidden_fields(form), forms[key]}
      end

    assigns = assign(assigns, :rows, rows)

    ~H"""
    <div
      :for={{row, fields, override_form} <- @rows}
      :key={row.object_key}
      id={"gallery-object-#{row.uid}-#{row.object_key}"}
      class="gallery-object preview sort-handle-gallery-object draggable"
      data-id={row.index}
      data-list-row-key={row.name}
    >
      <input :for={{name, value} <- fields} type="hidden" name={name} value={value} />
      <input
        type="hidden"
        name={"#{row.gallery_name}[sort_gallery_object_ids][]"}
        value={row.index}
        data-sort-input
      />
      <.preview {row} />
      <Content.modal title={gettext("Edit captions")} id={row.object_modal_id} data-sortable-filter>
        <div class="panels">
          <div class="panel">
            <figure>
              <%= cond do %>
                <% row.object_type == :image -> %>
                  <Content.image image={row.media} size={:smallest} />
                <% cover = Brando.Videos.Helpers.cover_image(row.media) -> %>
                  <Content.image image={cover} size={:smallest} />
                <% true -> %>
                  <div class="video-placeholder">
                    <.icon name="video" />
                  </div>
              <% end %>
            </figure>
          </div>
          <div class="panel">
            <div>
              <.live_component
                :if={override_form}
                module={OverrideForm}
                id={"override-inline-#{row.uid}-#{row.object_key}"}
                form={override_form}
                object_type={row.object_type}
                media={row.media}
              />
              <p :if={!row.object_type}>{gettext("Caption overrides not available - no override data")}</p>
            </div>
          </div>
        </div>
      </Content.modal>
    </div>
    """
  end

  # The inputs of an override go by its name and not by its place: one that is written first
  # is stored before those of the pictures above it, while somebody types in it.
  defp override_forms(block_data) do
    field = block_data[:gallery_object_overrides]

    for form <- Brando.Utils.forms_from_field(field),
        {type, id} <- [GalleryObjectOverride.media_key(form.source)],
        into: %{} do
      name = BrandoAdmin.Utils.id_part(GalleryObjectOverride.uid(form.source))
      form = %{form | name: "#{field.name}[#{name}]", id: "#{field.id}_#{name}", hidden: []}
      {{type, id, GalleryObjectOverride.placement(form.source)}, form}
    end
  end

  # A validation can change every changeset's action. Let LiveView compare
  # the actual input attributes separately from what the tile displays.
  defp hidden_fields(form) do
    for key <- [:id, :uid, :gallery_id, :image_id, :video_id, :creator_id], do: {form[key].name, form[key].value}
  end

  # What each picture goes by in the page: its name. Two that are stored can have the same
  # one, and go by their IDs then. One without a name is on its way to get it.
  defp object_keys(forms) do
    names = Enum.map(forms, &object_name/1)
    alike = names -- Enum.uniq(names)

    for {form, name} <- Enum.zip(forms, names) do
      cond do
        name not in [nil | alike] -> BrandoAdmin.Utils.id_part(name)
        form[:id].value in [nil, ""] -> "new-#{form.index}"
        true -> "id-#{form[:id].value}"
      end
    end
  end

  defp object_name(form), do: GalleryObject.name(%{uid: form[:uid].value, id: form[:id].value})

  defp preview_data(assigns, {form, object_key}, obj, key) do
    {type, id, placement} = key || {nil, nil, nil}

    %{
      uid: assigns.uid,
      myself: assigns.myself,
      display: assigns.display,
      gallery_name: assigns.gallery_form.name,
      overrides_name: assigns.block_data[:gallery_object_overrides].name,
      index: form.index,
      image_id: form[:image_id].value,
      object_key: object_key,
      name: object_name(form),
      object_modal_id: "gallery-object-modal-#{assigns.uid}-#{object_key}",
      object_type: type,
      placement_key: key,
      media: type && Map.get(obj, type),
      override: key && GalleryObjectOverride.lookup(assigns.overrides, type, id, placement),
      editing: text_editor_kind(assigns.text_editor, key)
    }
  end

  # Only a changed preview computes the thumbnail and display texts. The grid
  # uses the image's title or the video's caption, as on the site.
  defp preview(%{display: :grid} = assigns) do
    caption_field = if assigns.object_type == :video, do: :caption, else: :title
    caption = override_value(assigns.override, caption_field)
    alt = override_value(assigns.override, :alt)

    tile =
      case assigns.object_type do
        :image -> image_tile(assigns.media, caption, alt)
        :video -> video_tile(assigns.media, caption)
        _ -> empty_tile(assigns.image_id)
      end

    text_uid = GalleryObjectOverride.uid(assigns.override)
    field = if assigns.editing == :caption, do: caption_field, else: :alt

    assigns =
      assign(assigns,
        tile: tile,
        editor_value: if(assigns.editing == :caption, do: caption, else: alt),
        editor_name: "#{assigns.overrides_name}[#{BrandoAdmin.Utils.id_part(text_uid)}][#{field}]",
        text_uid: text_uid
      )

    ~H"""
    <Tile.tile
      id={"gallery-tile-#{@uid}-#{@object_key}"}
      number={@index + 1}
      media_type={@tile.media_type}
      thumb_url={@tile.thumb_url}
      processing={@tile.processing}
      caption={@tile.caption}
      alt={@tile.alt}
      editing={@editing}
      open_caption={open_text_editor(@text_uid, :caption, @myself)}
      open_alt={open_text_editor(@text_uid, :alt, @myself)}
    >
      <:actions>
        <.object_actions
          image_id={@image_id}
          index={@index}
          gallery_name={@gallery_name}
          myself={@myself}
          configure={show_modal("##{@object_modal_id}")}
        />
      </:actions>
      <:editor :if={@editing}>
        <Tile.text_editor
          id={"gallery-tile-#{@uid}-#{@object_key}-#{@editing}-editor"}
          kind={@editing}
          filename={@tile.filename}
          value={@editor_value}
          placeholder={@tile.alt_library}
          target={@myself}
          save_event="save_object_text"
          close_event="close_text_editor"
          params={%{uid: @text_uid, kind: @editing, key: @text_uid, name: @editor_name, rows: [%{uid: @uid}]}}
        />
      </:editor>
    </Tile.tile>
    """
  end

  defp preview(assigns) do
    assigns = assign_list_row(assigns)

    ~H"""
    <div class="gallery-block-list-row">
      <div class="gallery-block-list-thumb">
        <%= cond do %>
          <% @object_type == :image -> %>
            <Content.image image={@media} size={:thumb} />
          <% cover = Brando.Videos.Helpers.cover_image(@media) -> %>
            <Content.image image={cover} size={:thumb} />
          <% true -> %>
            <div class="img-placeholder">
              <.icon name={if @list_row.media_type == :video, do: "video", else: "image"} />
            </div>
        <% end %>
      </div>
      <div
        class="gallery-block-list-copy"
        phx-click={show_modal("##{@object_modal_id}")}
        data-sortable-filter
      >
        <div class="gallery-block-list-title">{@list_row.title}</div>
        <div :if={@list_row.details != []} class="gallery-block-list-details">
          <span :for={detail <- @list_row.details}>{detail}</span>
        </div>
        <%= cond do %>
          <% @alt -> %>
            <div class="gallery-block-list-alt" title={@alt}>
              <span class="gallery-block-list-alt-label">{gettext("Alt")}</span>
              {@alt}
            </div>
          <% @list_row.media_type == :image -> %>
            <div class="gallery-block-list-alt is-missing">{gettext("No alt text")}</div>
          <% true -> %>
        <% end %>
      </div>
      <.object_actions image_id={@image_id} index={@index} gallery_name={@gallery_name} myself={@myself} />
    </div>
    """
  end

  defp open_text_editor(nil, _kind, _myself), do: nil

  defp open_text_editor(uid, kind, myself),
    do: JS.push("open_text_editor", target: myself, value: %{uid: uid, kind: kind})

  defp text_editor_kind(%{type: type, id: id, placement: placement, kind: kind}, {type, id, placement}), do: kind
  defp text_editor_kind(_text_editor, _placement_key), do: nil

  defp image_tile(image, caption_override, alt_override) do
    alt_library = Images.text(image, :alt, nil)

    %{
      media_type: :image,
      thumb_url: image.status == :processed && Brando.Utils.img_url(image, :thumb, prefix: Brando.Utils.media_url()),
      processing: image.status != :processed,
      filename: image.path && Path.basename(image.path),
      caption: Tile.caption_state(caption_override, Images.text(image, :title, nil)),
      alt: Tile.alt_state(alt_override, alt_library),
      alt_library: alt_library
    }
  end

  defp video_tile(video, caption_override) do
    %{
      media_type: :video,
      thumb_url: Brando.Videos.Helpers.thumbnail_url(video),
      processing: false,
      filename: video.title || video.remote_id,
      caption: Tile.caption_state(caption_override, video.caption),
      alt: nil,
      alt_library: nil
    }
  end

  defp empty_tile(image_id) do
    media_type = if image_id, do: :image, else: :video

    %{
      media_type: media_type,
      thumb_url: nil,
      processing: false,
      filename: nil,
      caption: %{set?: false, html: nil},
      alt: if(media_type == :image, do: %{set?: false, text: nil}),
      alt_library: nil
    }
  end

  defp override_value(nil, _field), do: nil

  defp override_value(override, field) do
    value = Map.get(override, field)

    if Map.get(override, :"use_default_#{field}", true) != true and is_binary(value) and String.trim(value) != "",
      do: value
  end

  # The list identifies uncaptioned media by filename or player title.
  defp assign_list_row(%{object_type: nil} = assigns) do
    type = if assigns.image_id, do: :image, else: :video
    assign(assigns, list_row: %{media_type: type, title: "-", details: []}, alt: nil)
  end

  defp assign_list_row(%{media: media, override: override, object_type: type} = assigns) do
    title = if type == :image, do: Images.text(media, :title, nil), else: media.title
    alt = if type == :image, do: Images.text(media, :alt, nil)

    caption =
      plain_text(override_value(override, :caption)) || plain_text(Map.get(media, :caption)) ||
        plain_text(list_value(override, :title, title))

    row = if type == :image, do: image_list_row(media, caption), else: video_list_row(media, caption)
    assign(assigns, list_row: row, alt: list_value(override, :alt, alt))
  end

  defp list_value(override, field, default) do
    if override && !Map.get(override, :"use_default_#{field}", true),
      do: Map.get(override, field) || default,
      else: default
  end

  defp image_list_row(image, caption) do
    filename = image.path && Path.basename(image.path)

    %{
      media_type: :image,
      title: caption || filename || "-",
      details: present([caption && filename, dimensions(image), image_formats(image.formats)])
    }
  end

  defp video_list_row(video, caption) do
    %{
      media_type: :video,
      title: caption || video.remote_id || gettext("Video"),
      details: present([video_source(video.type), dimensions(video)])
    }
  end

  defp dimensions(media), do: media.width && media.height && "#{media.width}\u00d7#{media.height}"

  defp plain_text(nil), do: nil

  defp plain_text(text) do
    case text |> HtmlSanitizeEx.strip_tags() |> String.trim() do
      "" -> nil
      text -> text
    end
  end

  defp present(values), do: Enum.filter(values, &(is_binary(&1) and &1 != ""))

  defp image_formats(formats) when is_list(formats) do
    formats
    |> Enum.reject(&(&1 == :original))
    |> Enum.map_join(", ", &to_string/1)
  end

  defp image_formats(_), do: nil

  defp video_source(type) when type in [:vimeo, :vimeo_account], do: "Vimeo"
  defp video_source(:youtube), do: "YouTube"
  defp video_source(:mux), do: "Mux"
  defp video_source(:bunny), do: "Bunny"
  defp video_source(:cloudflare), do: "Cloudflare"
  defp video_source(_), do: gettext("Video")

  ## Function components

  attr :image_id, :any, required: true
  attr :index, :integer, required: true
  attr :gallery_name, :string, required: true
  attr :myself, :any, required: true
  attr :configure, :any, default: nil, doc: "Opens the object's settings; the grid has no row to click"

  # Edit, then delete. A corner group in the grid, the row's right edge in the list.
  defp object_actions(assigns) do
    ~H"""
    <div class="gallery-object-actions" data-sortable-filter>
      <button
        :if={@image_id}
        class="edit-image-btn media-source-control"
        type="button"
        aria-label={gettext("Edit image")}
        phx-click={
          JS.push("open_image_editor",
            target: @myself,
            value: %{image_id: @image_id, index: @index}
          )
          |> open_image_editor_drawer()
        }
        data-sortable-filter
      >
        <.icon name="square-pen" />
      </button>
      <button
        :if={@configure}
        class="configure-object"
        type="button"
        aria-label={gettext("Configure")}
        data-tooltip={gettext("Configure")}
        phx-click={@configure}
        data-sortable-filter
      >
        <.icon name="settings" />
      </button>
      <button
        class="delete-x media-source-control"
        type="button"
        aria-label={gettext("Delete")}
        name={"#{@gallery_name}[drop_gallery_object_ids][]"}
        value={@index}
        phx-click={JS.dispatch("change")}
        data-sortable-filter
      >
        <.icon name="x" />
      </button>
    </div>
    """
  end
end
