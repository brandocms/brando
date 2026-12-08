defmodule Brando.Videos.PlaybackTest do
  # Not async: sets Brando.Videos, Brando.Videos.Uploaders.Bunny for the node
  use ExUnit.Case, async: false

  import Brando.Test.Support, only: [put_test_env: 2]

  alias Brando.Videos.Playback
  alias Brando.Videos.Video

  @guid "6f2c1a3e-1111-2222-3333-444455556666"

  setup do
    put_test_env(Brando.Videos.Uploaders.Bunny, cdn_hostname: "vz-1.b-cdn.net")
    put_test_env(Brando.Videos, [])
    :ok
  end

  defp bunny(bunny_meta \\ %{"has_mp4_fallback" => true, "available_resolutions" => "240p,360p,480p,720p"}, attrs \\ %{}) do
    struct(%Video{type: :bunny, status: :ready, meta: %{"bunny" => Map.put(bunny_meta, "video_guid", @guid)}}, attrs)
  end

  defp url(file), do: "https://vz-1.b-cdn.net/#{@guid}/#{file}"

  test "the Video schema and the block data take every quality" do
    assert Ecto.Enum.values(Video, :quality) == Playback.qualities()
    assert Ecto.Enum.values(Brando.Villain.Blocks.VideoBlock.Data, :quality) == Playback.qualities()
    assert Ecto.Enum.values(Brando.Villain.Blocks.GalleryObjectOverride, :quality) == Playback.qualities()
  end

  # What the drawer's select and a block's send: "" for the inherited value
  test "a video and a block cast the select's value, and an empty one to nil" do
    user = %Brando.Users.User{id: 1}

    assert Video.changeset(%Video{quality: :hls}, %{"quality" => "mp4_720"}, user).changes.quality == :mp4_720
    assert Video.changeset(%Video{quality: :hls}, %{"quality" => ""}, user).changes.quality == nil

    data = Ecto.Changeset.cast(%Brando.Villain.Blocks.VideoBlock.Data{}, %{"quality" => "hls"}, [:quality])
    assert data.changes.quality == :hls
  end

  test "normalize/1 reads atoms and the strings forms and configs hold" do
    assert Playback.normalize(:mp4_720) == :mp4_720
    assert Playback.normalize("mp4_720") == :mp4_720
    assert Playback.normalize("hls") == :hls
    assert Playback.normalize("") == nil
    assert Playback.normalize("mp4_9999") == nil
    assert Playback.normalize(nil) == nil
  end

  test "a Bunny video with MP4 Fallback offers the MP4s it has" do
    assert Playback.mp4_resolutions(bunny()) == [360, 480, 720]
    assert Playback.choices(bunny()) == [:auto, :hls, :mp4_360, :mp4_480, :mp4_720]
  end

  # Only `true` offers MP4s: a video stored before Brando kept the flag may be
  # in a library without MP4 Fallback, whose play_*p.mp4 are 404s
  test "a Bunny video without MP4 Fallback, or not known to have it, offers the stream only" do
    for meta <- [
          %{"has_mp4_fallback" => false, "available_resolutions" => "360p,720p"},
          %{"available_resolutions" => "720p"}
        ] do
      assert Playback.mp4_resolutions(bunny(meta)) == []
      assert Playback.choices(bunny(meta)) == [:auto, :hls]
      assert Playback.source(bunny(meta, %{quality: :mp4_720}), []) == {:hls, url("playlist.m3u8")}
      assert Playback.source(bunny(meta), []) == {:hls, url("playlist.m3u8")}
    end
  end

  test "videos without renditions to choose from offer nothing" do
    for type <- [:upload, :external_file, :youtube, :vimeo] do
      assert Playback.choices(%Video{type: type}) == []
    end

    assert Playback.choices(nil) == []
  end

  test "a fixed MP4 plays that resolution" do
    assert Playback.source(
             bunny(%{"has_mp4_fallback" => true, "available_resolutions" => "360p,720p"}, %{quality: :mp4_720}),
             []
           ) ==
             {:mp4, url("play_720p.mp4")}
  end

  test "a resolution the video lacks falls back to the next one down, or the lowest" do
    video = bunny(%{"has_mp4_fallback" => true, "available_resolutions" => "480p,720p"})

    assert Playback.source(%{video | quality: :mp4_1080}, []) == {:mp4, url("play_720p.mp4")}
    assert Playback.source(%{video | quality: :mp4_360}, []) == {:mp4, url("play_480p.mp4")}
  end

  test "streaming plays the playlist" do
    assert Playback.source(bunny(%{"has_mp4_fallback" => true, "available_resolutions" => "720p"}, %{quality: :hls}), []) ==
             {:hls, url("playlist.m3u8")}
  end

  test "automatic plays a loop as the default MP4, and streams a video someone may watch through" do
    video = bunny()

    assert Playback.source(video, []) == {:mp4, url("play_720p.mp4")}
    assert Playback.source(video, controls: true) == {:hls, url("playlist.m3u8")}
    assert Playback.source(video, play_button: "Play") == {:hls, url("playlist.m3u8")}
  end

  test "the site default sets the resolution automatic plays" do
    put_test_env(Brando.Videos, default_mp4_resolution: 480)
    assert Playback.source(bunny(), []) == {:mp4, url("play_480p.mp4")}
  end

  test "the record's quality beats the template's, and nil inherits it" do
    video = bunny()

    assert Playback.source(%{video | quality: :hls}, quality: :mp4_360) == {:hls, url("playlist.m3u8")}
    assert Playback.source(video, quality: :mp4_360) == {:mp4, url("play_360p.mp4")}
    assert Playback.source(video, quality: "hls") == {:hls, url("playlist.m3u8")}
  end

  describe "Mux" do
    defp mux(renditions, attrs \\ %{}) do
      struct(
        %Video{
          type: :mux,
          status: :ready,
          meta: %{"mux" => %{"playback_id" => "pb-1", "playback_policy" => "public", "static_renditions" => renditions}}
        },
        attrs
      )
    end

    defp rendition(resolution, status \\ "ready"),
      do: %{"id" => "r-#{resolution}", "resolution" => resolution, "status" => status, "name" => "#{resolution}.mp4"}

    test "offers the static renditions Mux has ready, up to 2160p, and not `highest`" do
      video =
        mux([
          rendition("highest"),
          rendition("720p"),
          rendition("1080p", "preparing"),
          rendition("2160p"),
          rendition("1440p", "skipped"),
          rendition("270p", "errored")
        ])

      assert Playback.mp4_resolutions(video) == [720, 2160]
      assert Playback.choices(video) == [:auto, :hls, :mp4_720, :mp4_2160]
    end

    test "an asset without ready renditions, or with signed playback, offers the stream only" do
      assert Playback.choices(mux([rendition("highest"), rendition("720p", "preparing")])) == [:auto, :hls]
      assert Playback.choices(%Video{type: :mux, meta: %{"mux" => %{"playback_id" => "pb-1"}}}) == [:auto, :hls]

      signed = mux([rendition("720p")])
      signed = put_in(signed.meta["mux"]["playback_policy"], "signed")
      assert Playback.mp4_resolutions(signed) == []
    end

    test "plays the rendition's MP4 from stream.mux.com, and the stream otherwise" do
      video = mux([rendition("720p"), rendition("1080p")])

      assert Playback.source(video, []) == {:mp4, "https://stream.mux.com/pb-1/720p.mp4"}
      assert Playback.source(video, controls: true) == {:hls, "https://stream.mux.com/pb-1.m3u8"}
      assert Playback.source(%{video | quality: :mp4_2160}, []) == {:mp4, "https://stream.mux.com/pb-1/1080p.mp4"}
      assert Playback.source(%{video | quality: :mp4_540}, []) == {:mp4, "https://stream.mux.com/pb-1/720p.mp4"}
      assert Playback.source(%{video | quality: :hls}, []) == {:hls, "https://stream.mux.com/pb-1.m3u8"}
      assert Playback.source(mux([rendition("highest")]), []) == {:hls, "https://stream.mux.com/pb-1.m3u8"}
    end

    test "the MP4 URL template makes the URL each listed resolution plays from, for Bunny and Mux" do
      videos = [
        bunny(%{"has_mp4_fallback" => true, "available_resolutions" => "240p,360p,480p,720p,1080p"}),
        mux(Enum.map(Playback.mux_resolutions(), &rendition("#{&1}p")) ++ [rendition("highest")])
      ]

      for video <- videos do
        template = Playback.mp4_src_template(video)
        assert Playback.mp4_resolutions(video) != []

        for resolution <- Playback.mp4_resolutions(video) do
          assert Playback.source(%{video | quality: :"mp4_#{resolution}"}, []) ==
                   {:mp4, String.replace(template, "{resolution}", Integer.to_string(resolution))}
        end
      end
    end

    test "a video without MP4s has no MP4 URL template" do
      assert Playback.mp4_src_template(mux([rendition("highest"), rendition("720p", "preparing")])) == nil
      assert Playback.mp4_src_template(bunny(%{"has_mp4_fallback" => false})) == nil
      assert Playback.mp4_src_template(%Video{type: :upload}) == nil
      assert Playback.mp4_src_template(nil) == nil
    end

    test "each provider's resolutions are qualities" do
      for resolution <- Playback.bunny_resolutions() ++ Playback.mux_resolutions() do
        assert Playback.normalize("mp4_#{resolution}") == :"mp4_#{resolution}"
      end
    end
  end
end
