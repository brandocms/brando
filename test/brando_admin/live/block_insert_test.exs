defmodule BrandoAdmin.BlockInsertTest do
  # Inserting a block keeps what the other blocks hold only in the editor's
  # state (an upload into a new block's ref), and lands where its "+" sits,
  # read from the order shown now rather than from saved sequences.
  use Brando.LiveCase, async: true

  alias Brando.EditSessionEditors
  alias Brando.ProposalFixtures, as: Fixtures
  alias Phoenix.Socket.Broadcast

  setup %{current_user: user} do
    header =
      Fixtures.module!(
        user,
        "Styled Header",
        ~s(<header b-tpl="styled-header">{% ref refs.h1 %}</header>),
        refs: [Fixtures.ref("h1", %{type: "header", data: %{text: "Header Text", level: 1}})]
      )

    {:ok, header: header, page: Factory.insert(:page, creator: user, title: "Insert page")}
  end

  test "an image uploaded into a new block stays when another block is inserted", c do
    picture =
      Fixtures.module!(c.current_user, "Single Image", ~s(<figure b-tpl="single-image">{% ref refs.image %}</figure>),
        refs: [Fixtures.ref("image", %{type: "picture", data: %{}})]
      )

    {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}")
    await_selector(view, "[data-testid=all-modules]")
    view |> element("[data-testid=all-modules]") |> render_click()
    pick(view, picture)
    [uid] = roots(view)
    key = open_preview(view)

    image = Factory.insert(:image, creator_id: c.current_user.id, status: :processed)
    ref_uid = view |> params(uid) |> get_in(["entry_block", "block", "refs", "0", "uid"])
    send(view.pid, {:asset_ready, %{"kind" => "block_ref_picture", "component_id" => "#{ref_uid}-picture"}, image})
    assert_preview(key, &(&1 =~ "<picture"))

    # The "+" under the last block
    view |> element(".blocks-content > .block-plus-wrapper .block-plus") |> render_click()
    pick(view, c.header)

    assert [^uid, _header] = roots(view)
    assert view |> params(uid) |> get_in(["entry_block", "block", "refs", "0", "image_id"]) == to_string(image.id)
    assert_preview(key, &(&1 =~ "<picture" and &1 =~ ~s(b-tpl="styled-header")))
  end

  test "a block's \"+\" inserts above it after an earlier insert there", c do
    anchor = Brando.Test.Blocks.insert_block(c.page, c.header, user: c.current_user, refs: %{"h1" => %{text: "Anchor"}})
    {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}")
    await_selector(view, "[data-block-uid]")

    insert_above(view, anchor.uid, c.header, "First")
    insert_above(view, anchor.uid, c.header, "Second")

    assert Enum.map(roots(view), &EditSessionEditors.shown_text(view, &1)) == ["First", "Second", "Anchor"]
  end

  defp insert_above(view, uid, module, text) do
    before = roots(view)
    view |> element("#base-#{uid} .block-plus") |> render_click()
    pick(view, module)
    [new] = roots(view) -- before
    EditSessionEditors.type(view, new, text)
  end

  # The module picker's button for `module`
  defp pick(view, module) do
    view |> element(~s(button[phx-click*="insert_module"][phx-value-module-id$="#{module.id}"])) |> render_click()
    settle(view)
  end

  defp roots(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.attribute("form[id^=entry_block_form-]", "id")
    |> Enum.map(&String.replace_prefix(&1, "entry_block_form-", ""))
  end

  defp params(view, uid), do: view |> render() |> form_params("#entry_block_form-#{uid}")

  defp open_preview(view) do
    view |> element("button[phx-click=toggle_preview_targets]") |> render_click()
    view |> element("button.preview-choice", "Blocks") |> render_click()
    html = await_selector(view, "iframe[src*='__livepreview']")
    [key] = Regex.run(~r/__livepreview\?key=([A-Za-z0-9_-]+)/, html, capture: :all_but_first)
    Brando.endpoint().subscribe("live_preview:#{key}")
    on_exit(fn -> Brando.LivePreview.cleanup_cache(key) end)
    key
  end

  # The first preview render, of the block or the page, that `accept?` takes
  defp assert_preview(key, accept?) do
    deadline = System.monotonic_time(:millisecond) + 3_000
    await_preview(key, accept?, deadline)
  end

  defp await_preview(key, accept?, deadline) do
    receive do
      %Broadcast{event: event, payload: payload} when event in ~w(update update_block rerender reload) ->
        html =
          if event == "reload",
            do: key |> Brando.LivePreview.get_cache() |> elem(1),
            else: payload[:html] || payload[:rendered_html]

        if is_binary(html) and accept?.(html), do: html, else: await_preview(key, accept?, deadline)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> flunk("no preview render was accepted")
    end
  end
end
