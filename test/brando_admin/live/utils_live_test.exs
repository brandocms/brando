defmodule BrandoAdmin.UtilsLiveTest do
  # Utilities: the version and system information it shows, and what the
  # maintenance actions say they did.
  use Brando.LiveCase, async: true

  alias Phoenix.Socket.Broadcast

  setup %{current_user: user} do
    put_test_env(:authorization_mode, :legacy)
    put_test_env(:tenancy_mode, :none)
    Brando.endpoint().subscribe("user:#{user.id}")
  end

  defp assert_toast(message), do: assert_receive(%Broadcast{event: "toast", payload: %{payload: ^message}}, 2_000)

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
