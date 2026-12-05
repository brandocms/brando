defmodule BrandoAdmin.ScheduledPublishingLiveTest do
  # A page with a publishing date ahead: the dashboard's Scheduled publishing
  # panel links to it, and the publishing queue lists its job, refreshes,
  # and deletes it.
  use Brando.LiveCase, async: true

  setup do
    put_test_env(:authorization_mode, :legacy)
    put_test_env(:tenancy_mode, :none)
  end

  test "the dashboard links a scheduled page, and the queue lists, refreshes and deletes its job", c do
    publish_at = DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.truncate(:second)

    {:ok, page} =
      Oban.Testing.with_testing_mode(:manual, fn ->
        Brando.Pages.create_page(
          %{
            title: "Scheduled publishing test",
            uri: "scheduled-publishing-test",
            language: "en",
            template: "default.html",
            status: :published,
            publish_at: publish_at
          },
          c.current_user
        )
      end)

    html = render_component(BrandoAdmin.Components.Dashboard, id: "dashboard", current_user: c.current_user)
    panel = html |> Floki.parse_document!() |> Floki.find("[aria-labelledby=dashboard-scheduled-heading]")
    assert Floki.attribute(panel, "a", "href") |> Enum.member?("/admin/pages/update/#{page.id}")

    {:ok, view, _html} = live(c.conn, "/admin/config/scheduled_publishing")
    assert has_element?(view, ".publishing-entry strong", "Scheduled publishing test")
    assert has_element?(view, ".publishing-entry small", "Entry ##{page.id}")
    assert has_element?(view, "tbody .badge--success", "Scheduled")

    view |> element("button", "Refresh job queue") |> render_click()
    assert has_element?(view, ".publishing-entry strong", "Scheduled publishing test")

    # The browser asks first (confirm.js): the entry's date goes with the job
    Oban.Testing.with_testing_mode(:manual, fn ->
      view |> element(".row-actions button[data-confirm][phx-click*=delete_job]") |> render_click()
    end)

    refute has_element?(view, ".publishing-entry")
    assert render(view) =~ "No scheduled publications"
  end
end
