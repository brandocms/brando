defmodule BrandoAdmin.TranslationPayloadTest do
  # What the translation form takes from its pending version's payload: not
  # the status and dates the translation had when the version was computed,
  # and nothing from one that cannot be read, which is computed again.
  # Grouped: see TranslationFormTest.
  use Brando.LiveCase, async: true, group: :shared_locks

  import Ecto.Query, only: [from: 2]

  alias Brando.Pages
  alias Brando.Pages.Page
  alias Brando.Translations
  alias Brando.Translations.PendingVersion

  setup %{current_user: user} do
    put_test_env(Page, translatable: [mode: :synchronized, source_controlled_fields: [:css_classes]])
    uri = "om-oss-#{System.unique_integer([:positive])}"
    params = Factory.params_for(:page, title: "Om oss", uri: uri, language: :no, status: :published, vars: [])
    {:ok, source} = Pages.create_page(params, user)
    {:ok, target} = Translations.create_target(Page, source.id, :en, user)
    # The source's change, which the translation's pending version holds
    {:ok, _} = Pages.update_page(source.id, %{css_classes: "wide"}, user)
    %{source: source, target: target, version: Translations.get_pending_version(Page, target.id)}
  end

  # A save from the listing, while the recompute it queues has not run
  defp in_listing(c, params) do
    {:ok, _} =
      Oban.Testing.with_testing_mode(:manual, fn -> Pages.update_page(c.target.id, params, c.current_user) end)
  end

  defp corrupt(version) do
    {1, _} = Repo.update_all(from(v in PendingVersion, where: v.id == ^version.id), set: [payload: <<131, 104, 3>>])
  end

  defp open(conn, c) do
    {view, _html} = live_form(conn, "/admin/pages/update/#{c.target.id}")
    await_selector(view, "input[name='translation_review[version_id]']")
    view
  end

  defp held_version(view), do: view |> params() |> get_in(["translation_review", "version_id"])
  defp params(view), do: view |> render() |> form_params("#page_form_form")

  defp save(view, params \\ %{}) do
    view |> form("#page_form_form", %{"page" => params}) |> render_submit()
    assert_push_event(view, "b:submit", %{})
    view |> form("#page_form_form", %{"page" => params}) |> render_submit()
    assert_redirect(view)
  end

  defp saved(c), do: Repo.get!(Page, c.target.id)
  defp at(seconds), do: DateTime.utc_now() |> DateTime.add(seconds) |> DateTime.truncate(:second)

  describe "a version computed before the translation was saved in the listing" do
    test "does not take its publishing back", c do
      in_listing(c, %{status: :published})
      view = open(c.conn, c)
      assert held_version(view) == to_string(c.version.id)
      assert has_element?(view, "#page_form-status-published[checked]")

      save(view)
      assert %{css_classes: "wide", status: :published} = saved(c)
    end

    test "does not take its schedule back", c do
      {publish_at, unpublish_at} = {at(3600), at(7200)}
      in_listing(c, %{status: :pending, publish_at: publish_at, unpublish_at: unpublish_at})

      view = open(c.conn, c)
      assert held_version(view) == to_string(c.version.id)
      save(view)

      assert %{css_classes: "wide", status: :pending} = page = saved(c)
      assert {page.publish_at, page.unpublish_at} == {publish_at, unpublish_at}
    end

    test "does not take back an image of the language's own", c do
      config = [mode: :synchronized, source_controlled_fields: [:css_classes], language_controlled_fields: [:meta_image]]
      put_test_env(Page, translatable: config)
      %{group_id: group_id, id: member_id} = Translations.get_member(Page, c.target.id)
      {:ok, _} = Translations.resync_target(group_id, member_id)
      version = Translations.get_pending_version(Page, c.target.id)
      image = Factory.insert(:image)
      in_listing(c, %{meta_image_id: image.id})

      view = open(c.conn, c)
      assert held_version(view) == to_string(version.id)
      save(view, %{"title" => "About us"})

      assert %{title: "About us", css_classes: "wide", meta_image_id: image_id} = saved(c)
      assert image_id == image.id
    end

    test "leaves the status to the editor", c do
      in_listing(c, %{status: :published})
      view = open(c.conn, c)
      save(view, %{"status" => "disabled"})
      assert %{css_classes: "wide", status: :disabled} = saved(c)
    end
  end

  test "a translation published while its form is open stays published", c do
    view = open(c.conn, c)
    in_listing(c, %{status: :published})
    save(view, %{"title" => "About us"})
    assert %{title: "About us", css_classes: "wide", status: :published} = saved(c)
    # And so does what the save writes beside the translation
    assert {:ok, %{status: :published}} = Brando.Content.get_identifier(Page, saved(c))

    assert {:ok, {_, {_, %{title: "About us", status: :published}}}} =
             Brando.Revisions.get_active_revision(Page, c.target.id)
  end

  test "a field saved elsewhere while the form is open stays in the revision too", c do
    view = open(c.conn, c)
    in_listing(c, %{template: "wide.html"})
    save(view, %{"title" => "About us"})
    assert %{title: "About us", template: "wide.html"} = saved(c)

    assert {:ok, {_, {_, %{title: "About us", template: "wide.html"}}}} =
             Brando.Revisions.get_active_revision(Page, c.target.id)

    {reopened, _html} = live_form(c.conn, "/admin/pages/update/#{c.target.id}")
    assert %{"title" => "About us", "template" => "wide.html"} = params(reopened)["page"]
  end

  describe "a version a newer release stored" do
    setup c do
      <<"brando:entry", 1, rest::binary>> = Brando.EntryDocument.encode(c.target)
      newer = <<"brando:entry", 2, rest::binary>>
      {1, _} = Repo.update_all(from(v in PendingVersion, where: v.id == ^c.version.id), set: [payload: newer])
      :ok
    end

    test "leaves the form without it, which says why and saves what the editor writes", c do
      {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.target.id}")
      await_selector(view, "[data-translation-unreadable]")
      refute has_element?(view, "input[name='translation_review[version_id]']")
      refute has_element?(view, ".translation-done")
      assert Repo.get!(PendingVersion, c.version.id).status == :pending

      save(view, %{"title" => "About us"})
      assert %{title: "About us", css_classes: nil} = saved(c)
      # What the source changed waits, computed for the text as it is now
      assert %PendingVersion{} = version = Translations.get_pending_version(Page, c.target.id)
      assert %{css_classes: "wide", title: "About us"} = Translations.pending_content(version, saved(c))
    end
  end

  describe "a version whose payload cannot be read" do
    test "opens as the one computed again, and saves", c do
      corrupt(c.version)
      view = open(c.conn, c)
      refute held_version(view) == to_string(c.version.id)
      assert params(view)["page"]["title"] == "Om oss"

      save(view, %{"title" => "About us"})
      assert %{title: "About us", css_classes: "wide"} = saved(c)
    end

    # The edit session holds the version the first editor opened
    test "is computed again for an editor who joins one that holds it, and both save", c do
      view = open(c.conn, c)
      assert held_version(view) == to_string(c.version.id)
      corrupt(c.version)

      other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
      other_view = open(log_in_user(Phoenix.ConnTest.build_conn(), other), c)
      refute held_version(other_view) == to_string(c.version.id)
      save(other_view, %{"title" => "About us"})
      assert %{title: "About us", css_classes: "wide"} = saved(c)

      save(view, %{"title" => "About our company"})
      assert %{title: "About our company", css_classes: "wide"} = saved(c)
    end

    test "is computed again when an open form that holds it takes another save in", c do
      view = open(c.conn, c)
      corrupt(c.version)
      in_listing(c, %{template: "wide.html"})
      Brando.EditSession.sync_saved(saved(c))
      settle(view)
      assert params(view)["page"]["template"] == "wide.html"
      refute held_version(view) == to_string(c.version.id)

      save(view, %{"title" => "About us"})
      assert %{title: "About us", css_classes: "wide"} = saved(c)
    end
  end
end
