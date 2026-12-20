defmodule Brando.Impact.RevisionTest do
  use Brando.LiveCase, async: true

  alias Brando.Impact.{Dynamic, Resources}
  alias Brando.Pages.Page
  alias Brando.Revisions

  test "comparing a scheduled revision with a working copy leaves the publication and the job alone",
       %{current_user: user} do
    {:ok, page} = Brando.Pages.create_page(Factory.params_for(:page, title: "Scheduled story", vars: []), user)
    {:ok, _} = Brando.Pages.update_page(page.id, %{title: "Published story"}, user)

    {:ok, job} =
      Oban.Testing.with_testing_mode(:manual, fn ->
        Brando.Publisher.schedule_revision(Page, page.id, 0, DateTime.add(DateTime.utc_now(), 1, :day), user)
      end)

    {:ok, saved} = Dynamic.load(Page, page.id, user)

    request = %{
      scope: Resources.scope(),
      entry: %{saved | title: "Work in progress"},
      blueprint: Page.__form__(:default),
      revisioned?: true
    }

    options = Revisions.comparison_options(Page, page.id)
    assert Enum.any?(options, &(&1.revision == 0 && &1.scheduled))
    assert {:ok, pair} = Dynamic.versions(request, "working", "0", user)
    visual = Dynamic.compare(pair, :listing, user, nil)
    assert visual.before.html =~ "Work in progress"
    assert visual.proposed.html =~ "Scheduled story"
    assert {:ok, %{before: %{title: "Published story"}}} = Dynamic.versions(request, "saved", "0", user)
    assert Revisions.comparison_options(Page, page.id) == options
    assert Repo.get!(Oban.Job, job.id).state == "scheduled"
    assert Repo.get!(Page, page.id).title == "Published story"
  end
end
