defmodule BrandoAdmin.UtilsLiveTest do
  # Utilities: the version and system information it shows, and what the
  # maintenance actions say they did.
  use Brando.LiveCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Blocks
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures
  alias Phoenix.Socket.Broadcast

  setup %{current_user: user} do
    put_test_env(:authorization_mode, :legacy)
    put_test_env(:tenancy_mode, :none)
    Brando.endpoint().subscribe("user:#{user.id}")
  end

  defp assert_toast(message), do: assert_receive(%Broadcast{event: "toast", payload: %{payload: ^message}})

  @tag :capture_log
  test "a superuser can retry a rejected render and restore the previous HTML without exposing it", %{
    conn: conn,
    current_user: user
  } do
    page = Brando.Factory.insert(:page, creator: user, rendered_blocks: "<p>Previous copy</p>")
    template = ProposalFixtures.module!(user, "Photo", "{% if false %}Hidden{% endif %}", [])
    ProposalFixtures.root_block!(%{work: page, user: user}, :module, template, 0)
    assert {:error, {:render_failed, _}} = Blocks.render_entry(Page, page.id)
    {:ok, view, _} = live(conn, "/admin/config/utils")
    assert has_element?(view, "#utils-render-recovery", "A populated field became empty")
    refute render(view) =~ "Previous copy"

    Repo.update_all(from(m in Brando.Content.Module, where: m.id == ^template.id), set: [code: "Corrected"])

    view |> element("#utils-render-recovery button", "Retry render") |> render_click()
    assert_toast("Render queued. Refresh the list to check the result.")

    assert Repo.get!(Page, page.id).rendered_blocks =~ "Corrected"
    view |> element("#utils-render-recovery button", "Refresh list") |> render_click()
    refute has_element?(view, "#utils-render-recovery button", "Retry render")
    refute render(view) =~ "Previous copy"
    view |> element("#utils-render-recovery button", "Restore previous HTML") |> render_click()
    assert_toast("Previous HTML restored.")
    assert Repo.get!(Page, page.id).rendered_blocks == "<p>Previous copy</p>"
    refute has_element?(view, "#utils-render-recovery button", "Restore previous HTML")
  end

  test "the image CDN inventory queues a background walk", %{conn: conn} do
    cdn = %Brando.CDN.Config{enabled: true, versioned: true, bucket: "images", media_url: "https://images.example.test"}
    put_test_env(Brando.Images, Keyword.put(Brando.config(Brando.Images), :cdn, cdn))
    {:ok, view, _} = live(conn, "/admin/config/utils")
    assert has_element?(view, "#utils-image-delivery", "Image CDN")
    view |> element("#utils-image-delivery button", "Sync images") |> render_click()
    assert_toast("Image CDN task queued.")
  end

  test "shows Brando's version and the system information, and maintenance says what it did", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/admin/config/utils")

    assert has_element?(view, ".utils-version", "Brando #{Brando.version()}")

    assert [timezone, locale, concurrency, image_jobs] =
             view
             |> element(".utils-system-info")
             |> render()
             |> Floki.parse_fragment!()
             |> Floki.find("dd")
             |> Enum.map(&String.trim(Floki.text(&1)))

    assert timezone != "" and locale != ""
    assert concurrency =~ ~r/^\d+$/
    assert image_jobs =~ ~r/^\d+$/

    view |> element("button", "Sync identifiers") |> render_click()
    assert_toast("Identifiers synced.")

    view |> element("button", "Recalculate colors") |> render_click()
    assert_toast("Recalculating dominant colors in the background.")
  end
end
