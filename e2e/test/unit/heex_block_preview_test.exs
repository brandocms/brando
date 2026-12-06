defmodule E2eProject.HeexBlockPreviewTest do
  # A HEEx module renders its vars, refs and the system assigns (language,
  # identity, entry, routes, translations) in the block editor and in the
  # live preview, as a Liquid module does. The seeded "HEEx Parity" module
  # reads the E2E app's identity, routes and translations. Not async: the
  # form's LiveView shares the test's sandbox.
  use E2eProjectWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Brando.Pages.Page
  alias Phoenix.Socket.Broadcast

  @vars ["entry_block", "block", "vars"]

  setup %{conn: conn} do
    {conn, user} = log_in_as(conn, role: :superuser)

    page =
      insert_entry(Page, %{title: "HEEx Test Page", uri: "heex-test", template: "default.html"},
        user: user
      )

    module = E2eProject.Repo.get_by!(Brando.Content.Module, class: "heex-parity")
    {view, _html} = open_form(conn, page)
    uid = add_block(view, Page, module)
    %{view: view, uid: uid}
  end

  test "renders vars, refs and system assigns in the editor and the live preview", %{
    view: view,
    uid: uid
  } do
    editor = editor_preview(view, uid)
    assert attribute(editor, "data-language") == "en"
    assert attribute(editor, "data-identity") == "Organization name"
    assert text(editor, ".heex-entry-title") == "HEEx Test Page"
    assert text(editor, ".heex-ref-type") == "text"
    assert text(editor, ".heex-translation") == "Translated"
    # Lazy by default: the source is for the site's script to set
    assert editor |> LazyHTML.query("video[data-video]") |> LazyHTML.attribute("data-src") == [
             "https://cdn.example/video.mp4"
           ]

    set(view, uid, @vars ++ ["0", "value"], "Updated HEEx headline")
    assert view |> editor_preview(uid) |> text(".heex-headline") == "Updated HEEx headline"

    key = open_preview(view)
    {:ok, document} = Brando.LivePreview.get_cache(key)

    published =
      document |> LazyHTML.from_document() |> LazyHTML.query(~s(article[b-tpl="heex-parity"]))

    assert attribute(published, "data-language") == "en"
    assert attribute(published, "data-identity") == "Organization name"
    assert text(published, ".heex-headline") == "Updated HEEx headline"
    assert text(published, ".heex-entry-title") == "HEEx Test Page"
    assert text(published, ".paragraph") =~ "HEEx body"
    assert text(published, ".heex-headless-title") == "Headless title"
    assert published |> LazyHTML.query("h3") |> Enum.empty?()
    assert text(published, ".heex-route") == "/about/team"
    assert text(published, ".heex-translation") == "Translated"
    refute published |> LazyHTML.query("video[controls]") |> Enum.empty?()

    set(view, uid, @vars ++ ["0", "value"], "Live HEEx update")
    assert_preview(&(&1 =~ ~s(<h2 class="heex-headline">Live HEEx update</h2>)))

    set(view, uid, @vars ++ ["1", "value_boolean"], "false")
    assert_preview(&(&1 =~ "heex-headline" and not (&1 =~ "heex-entry-title")))
  end

  defp editor_preview(view, uid) do
    view
    |> render()
    |> LazyHTML.from_document()
    |> LazyHTML.query(~s(#block-#{uid} .block-heex-preview article[b-tpl="heex-parity"]))
  end

  defp attribute(node, name), do: node |> LazyHTML.attribute(name) |> List.first()

  defp text(node, selector),
    do: node |> LazyHTML.query(selector) |> LazyHTML.text() |> String.trim()

  # A change to one field of the block's form, as the browser sends it: the
  # form's values with this one changed
  defp set(view, uid, path, value) do
    change = path |> Enum.reverse() |> Enum.reduce(value, &%{&1 => &2})
    view |> form("#entry_block_form-#{uid}", change) |> render_change(%{"_target" => path})
  end

  defp open_preview(view) do
    view |> element("button[phx-click=toggle_preview_targets]") |> render_click()
    view |> element(~s(button.preview-choice[phx-click*='"default"'])) |> render_click()
    html = await_selector(view, "iframe[src*='__livepreview']")
    [key] = Regex.run(~r/__livepreview\?key=([A-Za-z0-9_-]+)/, html, capture: :all_but_first)
    Brando.endpoint().subscribe("live_preview:#{key}")
    on_exit(fn -> Brando.LivePreview.cleanup_cache(key) end)
    key
  end

  defp assert_preview(accept?) do
    receive do
      %Broadcast{event: event, payload: payload} when event in ["update", "update_block"] ->
        html = payload[:html] || payload[:rendered_html]
        if accept?.(html), do: html, else: assert_preview(accept?)
    after
      3_000 -> flunk("no preview render was accepted")
    end
  end
end
