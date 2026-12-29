defmodule BrandoAdmin.Components.Form.Input.Gallery.ObjectConfig do
  @moduledoc false
  use BrandoAdmin, :live_component
  use Gettext, backend: Brando.Gettext

  alias BrandoAdmin.Components.Content
  alias BrandoAdmin.Components.Form.Input
  alias BrandoAdmin.Components.Form.Input.Blocks.TipTapLinkDialog
  alias BrandoAdmin.Components.Form.Input.Gallery
  alias BrandoAdmin.Components.Form.Input.VideoQuality

  @caption_opts [extensions: ~w(p bold italic link)]
  @video_inputs ~w(title caption quality)
  @playback_fields ~w(autoplay loop muted controls preload)

  def update(%{object: object} = assigns, socket) do
    data = Map.take(object.config, config_fields(object.type))

    {:ok,
     socket
     |> assign(assigns)
     |> assign(:modal_id, "#{assigns.gallery_id}-object-config-modal")
     |> assign(:preview, preview(object.type, object.media))
     |> assign(:caption_opts, @caption_opts)
     |> put_form(data)}
  end

  defp config_fields(:image), do: ~w(title alt credits)
  defp config_fields(:video), do: @video_inputs ++ @playback_fields

  defp put_form(socket, data) do
    assign(socket, :form, to_form(data, as: "config", id: socket.assigns.id))
  end

  def render(assigns) do
    ~H"""
    <div>
      <%!-- Inside the entry form, so its submit is handled by the hook --%>
      <form
        id={"#{@id}-form"}
        class="gallery-object-config"
        phx-hook="Brando.DetachedForm"
        phx-change={@object.type == :video && "change_config"}
        phx-target={@object.type == :video && @myself}
        data-submit-event="save_config"
        data-on-submit={hide_modal("##{@modal_id}")}
      >
        <div class="gallery-object-config-media">
          <figure class="gallery-object-config-thumb">
            <Content.image :if={@preview.thumbnail} image={@preview.thumbnail} size={:smallest} />
            <div :if={!@preview.thumbnail} class="video-placeholder">
              <.icon name="video" />
            </div>
          </figure>
          <div class="gallery-object-config-copy">
            <span :if={@preview.name} class="gallery-object-config-name">{@preview.name}</span>
            <span :if={@preview.meta} class="gallery-object-config-meta">{@preview.meta}</span>
          </div>
        </div>

        <p class="modal-muted gallery-object-config-note">{@preview.note}</p>

        <div class="gallery-object-config-fields">
          <.fields type={@object.type} media={@object.media} form={@form} target={@myself} caption_opts={@caption_opts} />
        </div>

        <footer class="modal-footer gallery-object-config-footer">
          <button
            type="button"
            class="btn"
            phx-click={hide_modal("##{@modal_id}") |> JS.push("cancel_config", target: @myself)}
          >
            {gettext("Cancel")}
          </button>
          <button type="submit" class="btn btn--primary">{gettext("Save")}</button>
        </footer>
      </form>
    </div>
    """
  end

  defp preview(:image, image) do
    %{
      thumbnail: image,
      name: image.path && Path.basename(image.path),
      meta: dimensions(image),
      note: gettext("Customize this use of the image. Empty text overrides use the library values.")
    }
  end

  defp preview(:video, video) do
    %{
      thumbnail: if(Brando.Utils.loaded_assoc?(video, :thumbnail), do: video.thumbnail),
      name: video.title || gettext("Untitled video"),
      meta: video.source_url,
      note: gettext("Customize this use of the video. Empty text overrides use the library values.")
    }
  end

  defp dimensions(%{width: width, height: height}) when is_integer(width) and is_integer(height),
    do: "#{width}\u00d7#{height}"

  defp dimensions(_), do: nil

  defp fields(%{type: :image} = assigns) do
    ~H"""
    <Input.rich_text
      field={@form[:title]}
      label={gettext("Caption")}
      default_value={Brando.Captions.library_html(Brando.Images.text(@media, :title, nil))}
      reset
      target={@target}
      opts={@caption_opts}
    />

    <Input.override_text
      field={@form[:alt]}
      label={gettext("Alternative text")}
      default_value={Brando.Images.text(@media, :alt, nil) || ""}
      target={@target}
    />

    <Input.override_text
      field={@form[:credits]}
      label={gettext("Credits")}
      default_value={Brando.Images.text(@media, :credits, nil) || ""}
      target={@target}
    />
    """
  end

  defp fields(%{type: :video} = assigns) do
    ~H"""
    <Input.override_text
      field={@form[:title]}
      label={gettext("Title")}
      default_value={@media.title || ""}
      target={@target}
    />

    <Input.rich_text
      field={@form[:caption]}
      label={gettext("Caption")}
      default_value={Brando.Captions.caption_html(@media.caption)}
      reset
      target={@target}
      opts={@caption_opts}
    />

    <Input.override_toggle_group
      label={gettext("Video playback")}
      fields={[
        {@form[:autoplay], gettext("Autoplay"), @media.autoplay || false},
        {@form[:loop], gettext("Loop"), @media.loop || false},
        {@form[:muted], gettext("Muted"), Map.get(@media, :muted, false)},
        {@form[:controls], gettext("Controls"), @media.controls || false},
        {@form[:preload], gettext("Lazy load"), @media.preload != false}
      ]}
      target={@target}
    />

    <VideoQuality.select
      field={@form[:quality]}
      video={@media}
      inherit={VideoQuality.inherit_label(@media)}
    />
    """
  end

  def handle_event(event, _, socket)
      when socket.assigns.object.type == :image and event in ~w(change_config toggle_override reset_override_group),
      do: {:noreply, socket}

  # A toggle rebuilds the form. Keep the typed text and selected quality, but
  # leave the playback booleans to their buttons, not the hidden input strings.
  def handle_event("change_config", %{"config" => params}, socket) do
    change_form(socket, Map.take(params, @video_inputs))
  end

  def handle_event("change_config", _, socket), do: {:noreply, socket}

  def handle_event("toggle_override", %{"field" => field, "default" => default}, socket) do
    current = socket.assigns.form.source[field]
    checked = if is_nil(current), do: default == "true", else: current == true

    change_form(socket, %{field => !checked})
  end

  def handle_event("reset_override", %{"field" => field}, socket) do
    change_form(socket, %{field => nil})
  end

  def handle_event("reset_override_group", %{"fields" => fields}, socket) do
    change_form(socket, Map.new(String.split(fields, ","), &{&1, nil}))
  end

  def handle_event("save_config", params, socket) do
    object = socket.assigns.object

    send_update(Gallery,
      id: socket.assigns.gallery_id,
      event: "update_object_config",
      key: object.key,
      config: changed(object, config(object.type, params["config"] || %{}))
    )

    {:noreply, socket}
  end

  def handle_event("cancel_config", _, socket) do
    send_update(Gallery, id: socket.assigns.gallery_id, event: "close_config_modal")
    {:noreply, socket}
  end

  # The caption's rich text pushes these to its target.
  def handle_event("focus", _, socket), do: {:noreply, socket}

  def handle_event("tiptap_link_dialog", params, socket) do
    TipTapLinkDialog.open(params, content_language(socket))
    {:noreply, socket}
  end

  def handle_event("tiptap_link_result", params, socket) do
    TipTapLinkDialog.receive_result(params)
    {:noreply, socket}
  end

  defp content_language(%{assigns: %{current_user: %{config: %{content_language: language}}}}), do: language
  defp content_language(_socket), do: Brando.Languages.default_language()

  defp change_form(socket, changes) do
    {:noreply, put_form(socket, Map.merge(socket.assigns.form.source, changes))}
  end

  # Each setting that is another than when the form opened, nil for one that is
  # the library's again. The others can be a colleague's by now.
  defp changed(%{type: type, config: opened}, config) do
    opened =
      config(
        type,
        Map.new(opened, fn {name, value} -> {name, if(is_boolean(value), do: to_string(value), else: value)} end)
      )

    for name <- config_fields(type), opened[name] != config[name], into: %{}, do: {name, config[name]}
  end

  defp config(:image, params) do
    %{}
    |> maybe_put_config("title", Brando.Captions.normalize(params["title"]))
    |> maybe_put_config("alt", params["alt"])
    |> maybe_put_config("credits", params["credits"])
  end

  defp config(:video, params) do
    playback = for key <- @playback_fields, not is_nil(params[key]), into: %{}, do: {key, params[key] == "true"}
    quality = Brando.Videos.Playback.normalize(params["quality"])

    playback
    |> maybe_put_config("title", params["title"])
    |> maybe_put_config("caption", Brando.Captions.normalize(params["caption"]))
    |> maybe_put_config("quality", quality && Atom.to_string(quality))
  end

  defp maybe_put_config(config, _key, nil), do: config
  defp maybe_put_config(config, _key, ""), do: config
  defp maybe_put_config(config, key, value), do: Map.put(config, key, value)
end
