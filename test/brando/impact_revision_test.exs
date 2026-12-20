defmodule Brando.Impact.RevisionTest do
  use Brando.LiveCase, async: true

  alias Brando.Impact.{Dynamic, Resources}
  alias Brando.Pages.Page
  alias Brando.Revisions

  test "visual comparison follows a revision's selected or cleared image", %{current_user: user} do
    current = Factory.insert(:image, creator: user, path: "current.jpg")
    old = Factory.insert(:image, creator: user, path: "old.jpg")
    var = Factory.build(:var_text, creator: user, value: "Current")
    page = Factory.insert(:page, creator: user, meta_image_id: current.id, vars: [var])
    [var] = page.vars
    previous = %{page | meta_image_id: old.id, vars: [%{var | value: "Earlier"}]}
    {:ok, with_image} = Revisions.create_revision(previous, user, false)
    {:ok, without_image} = Revisions.create_revision(%{page | meta_image_id: nil}, user, false)
    request = %{scope: Resources.scope(), entry: page, blueprint: Page.__form__(:default), revisioned?: true}

    {:ok, pair} = Dynamic.versions(request, "saved", to_string(with_image.revision), user)
    assert [%{value: "Earlier"}] = pair.proposed.vars
    visual = Dynamic.compare(pair, :listing, user, nil)
    assert visual.before.html =~ "current.jpg"
    assert visual.proposed.html =~ "old.jpg"
    refute visual.proposed.html =~ "current.jpg"

    {:ok, pair} = Dynamic.versions(request, "saved", to_string(without_image.revision), user)
    refute Dynamic.compare(pair, :listing, user, nil).proposed.html =~ "current.jpg"
  end

  test "a revision's image variable uses the selected image or clears it", %{current_user: user} do
    current = Factory.insert(:image, creator: user, path: "current.jpg")
    old = Factory.insert(:image, creator: user, path: "old.jpg")
    image = Factory.build(:var_text, creator: user, key: "hero", type: :image, image_id: current.id)
    page = Factory.insert(:page, creator: user, vars: [image])
    [var] = page.vars
    request = %{scope: Resources.scope(), entry: page, blueprint: Page.__form__(:default), revisioned?: true}

    for image_id <- [old.id, nil] do
      previous = %{page | vars: [%{var | label: %{"en" => "Earlier"}, image_id: image_id}]}
      {:ok, revision} = Revisions.create_revision(previous, user, false)
      {:ok, pair} = Dynamic.versions(request, "saved", to_string(revision.revision), user)
      assert [%{label: %{"en" => "Earlier"}, image_id: ^image_id}] = pair.proposed.vars
      assert Brando.Pages.get_var(pair.before, "hero").id == current.id
      image = Brando.Pages.get_var(pair.proposed, "hero")
      assert (image && image.id) == image_id
    end
  end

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
