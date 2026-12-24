defmodule Brando.Videos.Video do
  @moduledoc """
  Video
  """
  use Brando.Blueprint,
    application: "Brando",
    domain: "Videos",
    schema: "Video",
    singular: "video",
    plural: "videos",
    gettext_module: Brando.Gettext

  use Gettext, backend: Brando.Gettext
  import Brando.Blueprint.Listings.Components.Core

  alias Brando.Videos.Playback

  content_icon "film"

  trait :creator, required: false, derived: [:status, :remote_id, :meta, :width, :height, :aspect_ratio, :duration]
  trait :timestamped
  trait :soft_delete
  trait Brando.Videos.Video.ValidSourceURL

  @thumbnail_cfg %{
    formats: [:original, :webp],
    allowed_mimetypes: ["image/jpeg", "image/png", "image/gif"],
    default_size: "xlarge",
    upload_path: Path.join(["images", "videos", "thumbnails"]),
    random_filename: true,
    size_limit: 10_240_000,
    sizes: %{
      "micro" => %{"size" => "25", "quality" => 20, "crop" => false},
      "thumb" => %{"size" => "300x300>", "quality" => 70, "crop" => true},
      "small" => %{"size" => "700", "quality" => 70},
      "medium" => %{"size" => "1100", "quality" => 70},
      "large" => %{"size" => "1700", "quality" => 70},
      "xlarge" => %{"size" => "2100", "quality" => 70}
    },
    srcset: %{
      default: [
        {"small", "700w"},
        {"medium", "1100w"},
        {"large", "1700w"},
        {"xlarge", "2100w"}
      ]
    }
  }

  identifier false
  persist_identifier false

  translations do
    context :naming do
      translate :singular, t("video")
      translate :plural, t("videos")
    end
  end

  attributes do
    attribute :type, :enum, values: [:upload, :external_file, :vimeo, :youtube, :mux, :bunny, :cloudflare, :vimeo_account]
    attribute :title, :text
    attribute :caption, :text
    attribute :aspect_ratio, :string
    attribute :width, :integer
    attribute :height, :integer
    attribute :duration, :string
    attribute :autoplay, :boolean
    attribute :preload, :boolean
    attribute :loop, :boolean
    attribute :controls, :boolean
    attribute :muted, :boolean
    # HLS or an MP4 at a resolution; nil inherits. `Brando.Videos.Playback.qualities/0`,
    # written out: that module matches on this struct.
    attribute :quality, :enum,
      values: [:auto, :hls, :mp4_270, :mp4_360, :mp4_480, :mp4_540, :mp4_720, :mp4_1080, :mp4_1440, :mp4_2160]

    attribute :source_url, :text
    attribute :remote_id, :text
    attribute :config_target, :text
    attribute :folder_id, :integer

    attribute :status, :enum,
      values: [:uploading, :processing, :ready, :errored],
      default: :ready

    attribute :meta, :map, default: %{}

    # Where the video is used, filled in by the listing (see `Brando.Videos.put_usage/1`).
    attribute :usage, :map, virtual: true

    # Block-level presentation settings, declared on
    # `Brando.Villain.Blocks.VideoBlock.Data` and merged onto the video at render
    # time by `Brando.Content.OverrideResolver`. They describe how *this
    # placement* of the video should render, never the video itself, so they are
    # virtual — nothing here is persisted on the video record, and nothing here
    # is set for a video outside a video block. The playback fields
    # (`autoplay`, `preload`, `loop`, `muted`, `controls`) are real columns
    # above: those the editor sets on the record and the block overrides.
    attribute :poster, :text, virtual: true
    attribute :opacity, :integer, virtual: true, default: 0
    attribute :play_button, :boolean, virtual: true, default: false
    attribute :progress, :boolean, virtual: true, default: false
    attribute :cover, :string, virtual: true, default: "false"
    attribute :cover_image, :any, virtual: true
  end

  assets do
    asset :file, :file, cfg: :config_target
    asset :thumbnail, :image, cfg: @thumbnail_cfg
  end

  listings do
    listing do
      query %{order: [{:desc, :id}], preload: [:file, :thumbnail]}
      filter label: t("Title or source"), key: "path"
      filter label: t("Not in use"), key: "unused", type: :boolean
      decorate &__MODULE__.put_usage/1
      component &__MODULE__.listing_row/1
    end
  end

  # A playback setting's choices, as in the video drawer: Default leaves it
  # empty, for the page's or Brando's default. Strings, since a boolean
  # attribute value renders as a bare `value`.
  @flag_options [
    %{label: t("Default"), value: ""},
    %{label: t("On"), value: "true"},
    %{label: t("Off"), value: "false"}
  ]

  forms do
    form do
      tab t("Content") do
        fieldset do
          size :half
          input :title, :text, label: t("Title")
          input :caption, :text, label: t("Caption")

          input :type, :select,
            label: t("Type"),
            options: [
              %{label: "Upload", value: :upload},
              %{label: "External file", value: :external_file},
              %{label: "Vimeo", value: :vimeo},
              %{label: "YouTube", value: :youtube},
              %{label: "Mux", value: :mux},
              %{label: "Bunny", value: :bunny},
              %{label: "Cloudflare Stream", value: :cloudflare},
              %{label: "Vimeo (account)", value: :vimeo_account}
            ]

          input :source_url, :text, label: t("Source URL"), monospace: true
          input :remote_id, :text, label: t("Remote ID"), monospace: true
          input :width, :number, label: t("Width"), monospace: true
          input :height, :number, label: t("Height"), monospace: true
          input :aspect_ratio, :text, label: t("Aspect ratio"), monospace: true
          input :config_target, :text, label: t("Configuration target"), monospace: true
        end

        fieldset do
          size :half
          input :autoplay, :radios, label: t("Autoplay"), options: @flag_options
          input :preload, :radios, label: t("Lazy load"), options: @flag_options
          input :loop, :radios, label: t("Loop"), options: @flag_options
          input :controls, :radios, label: t("Controls"), options: @flag_options
          input :muted, :radios, label: t("Muted"), options: @flag_options

          input :quality, :select,
            label: t("Quality"),
            options: &__MODULE__.quality_options/2,
            resetable: true,
            show_if: {:type, [:bunny, :mux]}

          input :file, :file, label: t("Video file")
          input :thumbnail, :image, label: t("Thumbnail")
        end
      end
    end
  end

  @doc """
  The Quality select's options in the video's form: the qualities the video
  has (`Brando.Videos.Playback.choices/1`), and a stored one it no longer has,
  which would otherwise be dropped on save.
  """
  def quality_options(%{source: %Ecto.Changeset{} = changeset}, _opts) do
    video = Ecto.Changeset.apply_changes(changeset)
    choices = Playback.choices(video)
    current = Playback.normalize(video.quality)
    choices = if current && current not in choices, do: choices ++ [current], else: choices

    Enum.map(choices, &%{label: Playback.label(&1), value: &1})
  end

  # A local capture: the listing DSL keeps the function at compile time, and a
  # remote capture would make this Blueprint compile against the usage lookup
  # and all it reaches (issue #2737).
  @doc false
  def put_usage(videos), do: Brando.Content.Usage.put(videos, :video)

  def listing_row(assigns) do
    assigns =
      assigns
      |> assign(:title, Brando.Videos.display_title(assigns.entry))
      |> assign(:thumbnail, Brando.Videos.Helpers.cover_image(assigns.entry))
      |> assign(:provider_thumbnail, Brando.Videos.Helpers.provider_thumbnail_url(assigns.entry))

    ~H"""
    <.field columns={1} class="library-thumbnail library-video-thumbnail">
      <button
        type="button"
        class="library-video-play"
        phx-click="play_video"
        phx-value-id={@entry.id}
        aria-label={gettext("Play %{title}", title: @title || untitled_name(@entry))}
      >
        <img
          :if={@thumbnail}
          width="64"
          height="52"
          alt=""
          src={Brando.Utils.img_url(@thumbnail, :smallest, prefix: Brando.Utils.media_url())}
        />
        <%!-- Without a thumbnail image of its own, the frame its provider shows --%>
        <img
          :if={!@thumbnail && @provider_thumbnail}
          width="64"
          height="52"
          alt=""
          loading="lazy"
          src={@provider_thumbnail}
        />
        <Brando.HTML.Icon.icon :if={!@thumbnail && !@provider_thumbnail} name="film" />
        <span class="library-video-play-icon" aria-hidden="true"><Brando.HTML.Icon.icon name="play" /></span>
      </button>
    </.field>
    <.update_link entry={@entry} columns={8} class="library-image-info library-video-info" skip_style>
      <:before>
        <%!-- The title is renamed in place; the empty click keeps the row from being selected. --%>
        <form
          id={"video-rename-#{@entry.id}"}
          class="library-video-rename"
          phx-submit="rename_video"
          phx-change="rename_video"
          phx-click={%Phoenix.LiveView.JS{}}
        >
          <input type="hidden" name="video_id" value={@entry.id} />
          <input
            type="text"
            name="title"
            value={@title}
            placeholder={untitled_name(@entry)}
            aria-label={gettext("Title")}
            autocomplete="off"
            phx-debounce="blur"
          />
        </form>
      </:before>
      <span class="library-image-title">
        <%= case @entry.type do %>
          <% :upload -> %>
            {if @entry.file, do: URI.decode(@entry.file.filename)}
          <% _ -> %>
            {video_source(@entry)}
        <% end %>
      </span>
      <:outside>
        <div class="library-image-meta">
          <span class="library-format">{video_type_label(@entry.type)}</span>
          <span :if={@entry.width && @entry.height}>{@entry.width} × {@entry.height}</span>
          <span :if={@entry.duration && @entry.duration != ""}>{short_duration(@entry.duration)}</span>
          <span :if={@entry.type == :upload && @entry.file}>{Brando.Utils.human_size(@entry.file.filesize)}</span>
        </div>
        <BrandoAdmin.Components.Usage.inline usages={@entry.usage} />
      </:outside>
    </.update_link>
    """
  end

  # "00:01:05" reads as "1:05"; hours stay when there are any.
  defp short_duration(duration) do
    case String.split(duration, ":") do
      ["00", "0" <> minutes, seconds] -> "#{minutes}:#{seconds}"
      ["00", minutes, seconds] -> "#{minutes}:#{seconds}"
      _ -> duration
    end
  end

  # An untitled video is named after where it is used, like a gallery
  defp untitled_name(%{usage: [%{label: place} | _]}), do: gettext("Video in %{place}", place: place)
  defp untitled_name(_video), do: gettext("Untitled")

  # A stream's address ends in a generic playlist; the host and "playlist.m3u8"
  # say nothing to an editor.
  defp video_source(%{source_url: url}) when is_binary(url) and url != "" do
    uri = URI.parse(url)

    if uri.path && String.ends_with?(uri.path, ".m3u8"),
      do: gettext("Streaming video"),
      else: file_source(uri)
  end

  defp video_source(video), do: video.remote_id

  defp file_source(uri) do
    [uri.host, uri.path && Path.basename(uri.path)]
    |> Enum.reject(&(&1 in [nil, "", "/"]))
    |> Enum.join("/")
    |> URI.decode()
  end

  defp video_type_label(:upload), do: gettext("Uploaded file")
  defp video_type_label(:external_file), do: gettext("External file")
  defp video_type_label(:youtube), do: "YouTube"
  defp video_type_label(:vimeo), do: "Vimeo"
  defp video_type_label(:vimeo_account), do: "Vimeo"
  defp video_type_label(type), do: type |> to_string() |> String.capitalize()
end
