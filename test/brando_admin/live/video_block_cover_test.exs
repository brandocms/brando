defmodule BrandoAdmin.VideoBlockCoverTest do
  @moduledoc """
  A video ref's cover image, chosen under Configure → Display. The block kept
  the chosen image as a `PictureBlock.Data` embed, which has no path, sizes or
  status: picking one crashed the entry form (`BrandoAdmin.Components.Image`
  reads the status), and what was saved held no image. The block now keeps
  the image's id.
  """
  use Brando.LiveCase, async: true

  alias Brando.Content.Block
  alias Brando.Content.Ref
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures
  alias Brando.Villain.Blocks.VideoBlock

  setup %{current_user: user} do
    module =
      ProposalFixtures.module!(user, "Film", ~s(<div>{% ref refs.clip %}</div>),
        refs: [ProposalFixtures.ref("clip", %{type: "video", data: %{}})]
      )

    video = Factory.insert(:external_file_video)
    page = Factory.insert(:page, creator: user, title: "Films", uri: "films")
    ref_uid = Brando.Utils.generate_uid()
    block_uid = Brando.Utils.generate_uid()

    block =
      %Block{}
      |> Block.recursive_block_changeset(
        %{
          "uid" => block_uid,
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
              "data" => %{"type" => "video", "data" => %{}}
            }
          ]
        },
        user
      )
      |> Repo.insert!()

    Repo.insert!(struct(Page.Blocks, %{entry_id: page.id, block_id: block.id, sequence: 0}))
    image = Factory.insert(:image, status: :processed, width: 1600, height: 900)

    %{page: page, ref_uid: ref_uid, block_uid: block_uid, image: image}
  end

  test "a cover picked in the settings shows there and is kept by the block", ctx do
    view = open_display(ctx)

    view
    |> with_target(cid_of(view, "#block-#{ctx.ref_uid}-video-upload"))
    |> render_click("select_image", %{"id" => to_string(ctx.image.id)})

    assert cover_shown(view) =~ cover_file(ctx.image)

    assert has_element?(
             view,
             ~s(#block-#{ctx.ref_uid}-video-upload .media-field-preview img[src*="#{cover_file(ctx.image)}"])
           )

    assert cover_image_id(view) == to_string(ctx.image.id)

    save(view)
    assert saved_cover_image_id(ctx) == ctx.image.id
  end

  test "replacing the video keeps the block's own cover", ctx do
    save_cover(ctx, ctx.image.id)
    view = open_display(ctx)
    shared = Factory.insert(:image, status: :processed, path: "images/new-cover.jpg")
    video = Factory.insert(:video, type: :mux, thumbnail_id: shared.id, meta: %{"mux" => %{"playback_id" => "new"}})

    view
    |> with_target(cid_of(view, "#block-#{ctx.ref_uid}-video-upload"))
    |> render_click("select_video", %{"id" => to_string(video.id)})

    assert cover_shown(view) =~ cover_file(ctx.image)
    save(view)
    assert saved_cover_image_id(ctx) == ctx.image.id
    assert Repo.get_by!(Ref, uid: ctx.ref_uid).video_id == video.id
    assert Repo.reload!(video).thumbnail_id == shared.id
  end

  test "another editor's choice and removal refresh the cover of the same video", ctx do
    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    first = open_display(ctx)
    second = open_display(%{ctx | conn: log_in_user(Phoenix.ConnTest.build_conn(), other)})
    editor = with_target(first, cid_of(first, "#block-#{ctx.ref_uid}-video-upload"))
    hidden = ~s(input[name$="[refs][0][data][data][cover_image_id]"])
    render_click(editor, "select_image", %{"id" => to_string(ctx.image.id)})
    await_selector(second, ~s(#{hidden}[value="#{ctx.image.id}"]))
    card = ~s(#block-#{ctx.ref_uid}-video-upload .media-field-preview img[src*="#{cover_file(ctx.image)}"])
    assert cover_shown(second) =~ cover_file(ctx.image)
    assert has_element?(second, card)

    render_click(editor, "reset_image", %{})
    await_selector(second, ~s|#{hidden}:not([value="#{ctx.image.id}"])|)
    refute has_element?(second, ".media-cover-settings img")
    refute has_element?(second, card)
  end

  test "a saved cover shows when the entry opens, and can be removed", ctx do
    save_cover(ctx, ctx.image.id)
    view = open_display(ctx)

    assert cover_shown(view) =~ cover_file(ctx.image)

    view
    |> with_target(cid_of(view, "#block-#{ctx.ref_uid}-video-upload"))
    |> render_click("reset_image", %{})

    refute has_element?(view, ".media-cover-settings img")
    assert cover_image_id(view) in [nil, ""]
  end

  defp open_display(%{conn: conn, page: page, ref_uid: ref_uid}) do
    {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
    await_selector(view, "[data-block-uid]")

    view
    |> element(~s([phx-click="open_block_config"][phx-value-uid="#{ref_uid}"]))
    |> render_click()

    view
  end

  # A save is two submits: the first collects the blocks, the second writes
  defp save(view) do
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
    assert_redirect(view)
  end

  defp cover_shown(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.attribute(".media-cover-settings img", "src")
    |> List.first()
    |> to_string()
  end

  # The file name every size of the image shares
  defp cover_file(image), do: image.sizes |> Map.values() |> hd() |> Path.basename()

  defp cover_image_id(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.attribute(~s(input[name$="[refs][0][data][data][cover_image_id]"]), "value")
    |> List.first()
  end

  defp save_cover(ctx, image_id) do
    ref = Repo.get_by!(Ref, uid: ctx.ref_uid)
    block_data = %{(ref.data.data || %VideoBlock.Data{}) | cover_image_id: image_id}
    ref |> Ecto.Changeset.change(data: %{ref.data | data: block_data}) |> Repo.update!()
  end

  defp saved_cover_image_id(ctx), do: Repo.get_by!(Ref, uid: ctx.ref_uid).data.data.cover_image_id
end
