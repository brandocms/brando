defmodule Brando.Villain.Blocks.VideoBlock do
  @moduledoc false
  # The caption (`title`) is rich text
  use Brando.Villain.Block, type: "video", captions: [:title]

  defmodule Data do
    @moduledoc false
    use Brando.Blueprint,
      application: "Brando",
      domain: "Villain",
      schema: "VideoBlockData",
      singular: "video_block_data",
      plural: "video_block_datas",
      gettext_module: Brando.Gettext

    @primary_key false
    data_layer :embedded

    identifier false
    persist_identifier false

    attributes do
      # Override fields - these can override values from the referenced video
      attribute :title, :string
      attribute :poster, :string

      # Block-specific styling and behavior
      # Playback override fields — nil = use video's value
      attribute :autoplay, :boolean
      attribute :preload, :boolean
      attribute :controls, :boolean
      attribute :loop, :boolean
      attribute :muted, :boolean
      # `Brando.Videos.Playback.qualities/0`; nil = use the video's
      attribute :quality, :enum,
        values: [:auto, :hls, :mp4_270, :mp4_360, :mp4_480, :mp4_540, :mp4_720, :mp4_1080, :mp4_1440, :mp4_2160]

      # Block-specific styling and behavior (not overrides, keep defaults)
      attribute :opacity, :integer, default: 0
      attribute :play_button, :boolean, default: false
      attribute :progress, :boolean, default: false
      attribute :cover, :string, default: "false"
      attribute :aspect_ratio, :string
      attribute :video_class, :string
      attribute :container_class, :string
      attribute :config_target, :text
      # The image an editor chose as the cover, shown over the video until it
      # plays: rendered from the image record, so it keeps its sizes and focal
      # point
      attribute :cover_image_id, :integer
    end
  end

  # The placement's caption and the cover the editor chose: a module sync
  # keeps them, and the module's settings (poster, playback, classes …) follow it
  def protected_attrs, do: [:title, :cover_image_id]

  def apply_ref(Brando.Villain.Blocks.MediaBlock, ref_src, ref_target_changeset) do
    Brando.Villain.Block.merge_ref_template(:template_video, ref_src, ref_target_changeset, protected_attrs())
  end

  def apply_ref(_src_type, ref_src, ref_target_changeset) do
    Brando.Villain.Block.merge_ref(ref_src, ref_target_changeset, protected_attrs())
  end
end
