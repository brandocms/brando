defmodule E2eProject.AssistantFolderTest do
  # The assistant opened on an entry's blocks (Build with AI), against the
  # scripted E2eProject.AssistantModel: "all the images in the NAME folder"
  # finds the folder, attaches its images one per call, and proposes them for
  # that entry. Nothing is applied before the review.
  use E2eProjectWeb.ConnCase, async: false

  import ExUnit.CaptureIO
  import Phoenix.LiveViewTest

  alias Brando.Pages.Page
  alias BrandoAdmin.Images.FolderBrowser

  defp image(folder_id, name, user) do
    E2eProject.Repo.insert!(%Brando.Images.Image{
      path: "images/ai-lobby/#{name}",
      width: 1200,
      height: 800,
      formats: [:jpg],
      sizes:
        Map.new(
          ~w(micro thumb small medium large xlarge xlarge_crop),
          &{&1, "images/ai-lobby/#{&1}/#{name}"}
        ),
      config_target: "default",
      status: :processed,
      folder_id: folder_id,
      creator_id: user.id
    })
  end

  defp texts(html, selector),
    do:
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> Enum.map(&String.trim(LazyHTML.text(&1)))

  test "a folder's images are attached one per call and proposed for the entry the assistant opened on",
       %{conn: conn} do
    user = Brando.Users.get_user!(%{matches: %{email: "admin@brandocms.com"}})
    # Seeded pages are inserted without identifiers; the assistant reads them
    capture_io(&Brando.Blueprint.Identifier.sync/0)
    folder_id = FolderBrowser.folder_id_for("images/ai-lobby")
    image(folder_id, "lobby-1.jpg", user)
    image(folder_id, "lobby-2.jpg", user)

    page = E2eProject.Repo.get!(Page, 1)
    blocks = Brando.Repo.aggregate(Ecto.assoc(page, :entry_blocks), :count)

    conn = log_in_user(conn, user)

    {:ok, view, _html} =
      live(conn, "/admin/assistant?content_type=Brando.Pages.Page&id=#{page.id}&field=blocks")

    destination = view |> element("#assistant-destination") |> render()
    assert destination =~ "Working on"
    assert destination =~ "Blocks"
    [title] = texts(destination, ".assistant-destination-title")

    view
    |> form("#assistant-composer", %{message: "Use all the images in the ai-lobby folder here"})
    |> render_submit()

    await_selector(view, ".assistant-proposal .assistant-card", 15_000)

    steps = view |> element(".assistant-steps") |> render() |> texts("li")
    assert Enum.any?(steps, &(&1 =~ "Looked for the folder “ai-lobby”"))
    assert Enum.count(steps, &(&1 =~ ~r/Attached 1 item from (.+\/)?ai-lobby/)) == 2
    assert Enum.any?(steps, &(&1 =~ "Read “#{title}”"))

    assert has_element?(view, ".assistant-attachment.is-used", "image1")
    assert has_element?(view, ".assistant-attachment.is-used", "image2")
    assert has_element?(view, ".assistant-proposal .assistant-card", title)

    assert view
           |> element(".assistant-proposal .assistant-card")
           |> render()
           |> texts(".assistant-changes > li")
           |> length() == 2

    assert has_element?(view, "button.assistant-apply")

    assert Brando.Repo.aggregate(Ecto.assoc(page, :entry_blocks), :count) == blocks
  end
end
