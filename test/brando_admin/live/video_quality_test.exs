defmodule BrandoAdmin.VideoQualityTest do
  @moduledoc """
  A video ref's settings offer the video's qualities under Playback: Automatic,
  Streaming and the MP4s the video has (Bunny's, or Mux's ready static
  renditions), below the video's own setting. A video
  without renditions to choose from has no select, and keeps the ref's value
  in a hidden input.
  """
  use Brando.LiveCase, async: true

  alias Brando.Content.Block
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures

  setup do
    put_test_env(Brando.Videos.Uploaders.Bunny, cdn_hostname: "vz-1.b-cdn.net")
    :ok
  end

  defp bunny(user, attrs) do
    Factory.insert(
      :video,
      Keyword.merge(
        [
          creator: user,
          type: :bunny,
          status: :ready,
          meta: %{"bunny" => %{"video_guid" => "g-1", "has_mp4_fallback" => true, "available_resolutions" => "360p,720p"}}
        ],
        attrs
      )
    )
  end

  defp open_ref_config(%{conn: conn}, page, ref_uid) do
    {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
    await_selector(view, "[data-block-uid]")

    view
    |> element(~s([phx-click="open_block_config"][phx-value-uid="#{ref_uid}"]))
    |> render_click()

    view
  end

  defp options(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.find(~s(select[name$="[refs][0][data][data][quality]"] option))
    |> Enum.map(&{Floki.attribute(&1, "value") |> List.first(), Floki.text(&1) |> String.trim()})
  end

  test "an empty ref caption shows the video's own caption", %{current_user: user} = ctx do
    video = Factory.insert(:external_file_video, creator: user, title: "pierre-case-2", caption: "Q&A <live>")
    {page, ref_uid} = page_with_video_ref(user, video, %{})
    view = open_ref_config(ctx, page, ref_uid)

    assert has_element?(view, ".video-block .tiptap-inherited-value", "Q&A <live>")
  end

  test "a video with only a title has no caption hint", %{current_user: user} = ctx do
    {page, ref_uid} = page_with_video_ref(user, bunny(user, title: "pierre-case-2"), %{})
    view = open_ref_config(ctx, page, ref_uid)

    assert has_element?(view, ".video-block .media-config-fields .tiptap-wrapper")
    refute has_element?(view, ".video-block .tiptap-inherited-value")
  end

  test "a Bunny video's ref offers its qualities, under the video's own", %{current_user: user} = ctx do
    video = bunny(user, quality: :mp4_720)
    {page, ref_uid} = page_with_video_ref(user, video, %{"quality" => "hls"})
    view = open_ref_config(ctx, page, ref_uid)

    assert options(view) == [
             {"", "Video’s setting (MP4, 720p)"},
             {"auto", "Automatic"},
             {"hls", "Streaming (HLS)"},
             {"mp4_360", "MP4, 360p"},
             {"mp4_720", "MP4, 720p"}
           ]

    assert has_element?(view, ~s(select[name$="[refs][0][data][data][quality]"] option[value="hls"][selected]))
  end

  test "the quality picked in a ref's settings is saved with the entry", %{current_user: user} = ctx do
    {page, ref_uid} = page_with_video_ref(user, bunny(user, []), %{})
    view = open_ref_config(ctx, page, ref_uid)
    [form_id] = view |> render() |> Floki.parse_document!() |> Floki.attribute("form[id^=entry_block_form-]", "id")
    path = ["entry_block", "block", "refs", "0", "data", "data", "quality"]
    assert view |> render() |> form_params("##{form_id}") |> get_in(path) == ""

    params = view |> render() |> form_params("##{form_id}") |> put_in(path, "mp4_720") |> Map.put("_target", path)
    view |> element("##{form_id}") |> render_change(params)
    view |> element(~s(.btn--primary[phx-click*="close_block_config"])) |> render_click()

    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
    assert_redirect(view)

    view = open_ref_config(ctx, page, ref_uid)
    assert has_element?(view, ~s(select[name$="[refs][0][data][data][quality]"] option[value="mp4_720"][selected]))
    assert %{data: %{data: %{quality: quality}}} = Repo.get_by!(Brando.Content.Ref, uid: ref_uid)
    assert to_string(quality) == "mp4_720"
  end

  test "a Mux video's ref offers the static renditions Mux has ready", %{current_user: user} = ctx do
    renditions =
      for {resolution, status} <- [{"highest", "ready"}, {"720p", "ready"}, {"1080p", "preparing"}, {"2160p", "ready"}],
          do: %{"id" => "r-#{resolution}", "resolution" => resolution, "status" => status, "name" => "#{resolution}.mp4"}

    video =
      Factory.insert(:video,
        creator: user,
        type: :mux,
        status: :ready,
        meta: %{"mux" => %{"asset_id" => "a-1", "playback_id" => "pb-1", "static_renditions" => renditions}}
      )

    {page, ref_uid} = page_with_video_ref(user, video, %{})
    view = open_ref_config(ctx, page, ref_uid)

    assert options(view) == [
             {"", "Video’s setting"},
             {"auto", "Automatic"},
             {"hls", "Streaming (HLS)"},
             {"mp4_720", "MP4, 720p"},
             {"mp4_2160", "MP4, 2160p"}
           ]
  end

  test "a video without renditions keeps the ref's quality in a hidden input", %{current_user: user} = ctx do
    video = Factory.insert(:upload_video, creator: user)
    {page, ref_uid} = page_with_video_ref(user, video, %{"quality" => "hls"})
    view = open_ref_config(ctx, page, ref_uid)

    assert options(view) == []
    assert has_element?(view, ~s(input[type="hidden"][name$="[refs][0][data][data][quality]"][value="hls"]))
  end

  defp page_with_video_ref(user, video, ref_data) do
    module =
      ProposalFixtures.module!(user, "Film", ~s(<div>{% ref refs.clip %}</div>),
        refs: [ProposalFixtures.ref("clip", %{type: "video", data: %{}})]
      )

    page = Factory.insert(:page, creator: user, title: "Films", uri: "films-#{System.unique_integer([:positive])}")
    ref_uid = Brando.Utils.generate_uid()

    block =
      %Block{}
      |> Block.recursive_block_changeset(
        %{
          "uid" => Brando.Utils.generate_uid(),
          "type" => "module",
          "module_id" => module.id,
          "sequence" => 0,
          "creator_id" => user.id,
          "source" => to_string(Page.Blocks),
          "refs" => [
            %{
              "uid" => ref_uid,
              "name" => "clip",
              "sequence" => 0,
              "video_id" => video.id,
              "data" => %{"type" => "video", "data" => ref_data}
            }
          ]
        },
        user
      )
      |> Repo.insert!()

    Repo.insert!(struct(Page.Blocks, %{entry_id: page.id, block_id: block.id, sequence: 0}))
    {page, ref_uid}
  end
end
