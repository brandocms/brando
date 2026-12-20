defmodule BrandoAdmin.EntryReviewTest do
  use Brando.LiveCase, async: true
  @moduletag :capture_log

  alias Brando.Pages.Page
  alias Brando.Revisions

  defp edit(conn, page) do
    {view, _} = live_form(conn, "/admin/pages/update/#{page.id}")
    change_title(view, "Reviewed title")
    view
  end

  defp change_title(view, title) do
    params = view |> render() |> form_params("#page_form_form") |> put_in(["page", "title"], title)
    view |> element("#page_form_form") |> render_change(Map.put(params, "_target", ["page", "title"]))
  end

  defp review(view) do
    view |> element("button[phx-click*='review_entry']") |> render_click()
    Brando.Test.await_selector(view, "#page_form-impact [phx-value-mode=push_submit]")
  end

  defp choose_page(view, url \\ nil) do
    view |> element("#page_form-impact [phx-click=review_consumers]") |> render_click()
    Brando.Test.await_selector(view, "#page_form-impact-consumer")

    if url do
      view |> element("#page_form-impact-consumer") |> render_change(%{"page" => url})
      Brando.Test.await_selector(view, "#page_form-impact iframe[srcdoc*='Reviewed title']")
    end
  end

  defp accept(view) do
    view |> element("#page_form-impact [phx-value-mode=push_submit]") |> render_click()
    assert_push_event(view, "b:submit", payload, 5000)
    payload
  end

  defp submit(view, payload) do
    params = view |> render() |> form_params("#page_form_form") |> Plug.Conn.Query.encode()
    view |> with_target(cid_of(view, "#page_form-el")) |> render_hook("save_form", Map.put(payload, :form, params))
  end

  defp save(view, payload) do
    submit(view, payload)
    assert_push_event(view, "b:submit", %{token: token}, 5000)
    submit(view, %{token: token})
    settle(view)
  end

  for stage <- [:initial, :continuation] do
    @tag stage: stage
    test "a blocked #{stage} review submission leaves an ordinary save free to write newer edits", %{
      conn: conn,
      current_user: user,
      stage: stage
    } do
      image = Factory.insert(:image, creator: user, focal: %Brando.Images.Focal{x: 50, y: 50}, status: :processed)
      page = Factory.insert(:page, creator: user, meta_image_id: image.id)
      view = edit(conn, page)
      review(view)
      payload = accept(view)

      payload =
        if stage == :continuation do
          submit(view, payload)
          assert_push_event(view, "b:submit", %{token: token}, 5000)
          %{token: token}
        else
          payload
        end

      view |> element("#page_meta_image-media button[phx-click*=open_image]") |> render_click()
      submit(view, payload)
      assert_push_event(view, "b:alert", %{type: "error"})
      view |> with_target(cid_of(view, "#page_form-el")) |> render_hook("save_image", %{})
      change_title(view, "Ordinary save")
      save(view, %{stay: true})
      assert Repo.reload!(page).title == "Ordinary save"
    end
  end

  test "changing the parent picker between collection and write stops the reviewed save", %{
    conn: conn,
    current_user: user
  } do
    page = Factory.insert(:page, creator: user)
    parent = Factory.insert(:page, creator: user)
    view = edit(conn, page)
    review(view)
    submit(view, accept(view))
    assert_push_event(view, "b:submit", %{token: token}, 5000)
    params = view |> render() |> form_params("#page_form_form") |> put_in(["page", "parent_id"], to_string(parent.id))
    view |> element("#page_form_form") |> render_change(Map.put(params, "_target", ["page", "parent_id"]))
    submit(view, %{token: token})
    settle(view)
    assert Repo.reload!(page).title == page.title
    save(view, %{stay: true})
    assert Repo.reload!(page).parent_id == parent.id
  end

  test "opening the chooser does not make unrelated activity stale", %{conn: conn, current_user: user} do
    page = Factory.insert(:page, creator: user)
    other = Factory.insert(:page, creator: user)
    {:ok, _} = Brando.Content.create_identifier(Page, other)
    view = edit(conn, page)
    review(view)
    choose_page(view)
    Repo.insert!(%Brando.Activity.Event{schema: to_string(Page), entry_id: other.id, action: :updated})
    save(view, accept(view))
    assert Repo.reload!(page).title == "Reviewed title"
  end

  for change <- [:consumer, :listed, :menu, :media, :unrelated] do
    @tag change: change
    test "a selected consumer distinguishes #{change} changes independently of activity", %{
      conn: conn,
      current_user: user,
      change: change
    } do
      preserve_cache([:navigation])
      image = Factory.insert(:image, creator: user, status: :processed)
      page = Factory.insert(:page, creator: user, uri: "impact-source", meta_image_id: image.id)
      menu = Repo.insert!(%Brando.Navigation.Menu{title: "Original", key: "main", language: :en, creator_id: user.id})
      Brando.Cache.Navigation.set()
      listing = Factory.insert(:page, creator: user, uri: "impact-listing")
      listed = Factory.insert(:page, creator: user, uri: "impact-related")
      unrelated = Factory.insert(:page, creator: user, uri: "elsewhere")
      {:ok, identifier} = Brando.Content.create_identifier(Page, listing)
      view = edit(conn, page)
      review(view)
      choose_page(view, identifier.url)

      case change do
        :consumer ->
          Repo.update!(Ecto.Changeset.change(listing, title: "Changed listing"))

        :listed ->
          Repo.update!(Ecto.Changeset.change(listed, title: "Changed row"))

        :media ->
          Repo.update!(Ecto.Changeset.change(image, path: "new-photo.jpg"))

        :menu ->
          Repo.update!(Ecto.Changeset.change(menu, title: "Changed menu"))
          Brando.Cache.Navigation.set()

        :unrelated ->
          Repo.update!(Ecto.Changeset.change(unrelated, title: "Elsewhere"))
          Repo.insert!(%Brando.Activity.Event{schema: to_string(Page), entry_id: unrelated.id, action: :updated})
      end

      save(view, accept(view))
      assert Repo.reload!(page).title == if(change == :unrelated, do: "Reviewed title", else: page.title)
    end
  end

  test "a stale reviewed revision checks under lock and leaves scheduled work alone", %{conn: conn, current_user: user} do
    {:ok, page} = Brando.Pages.create_page(Factory.params_for(:page, title: "Scheduled", vars: []), user)
    {:ok, page} = Brando.Pages.update_page(page.id, %{title: "Saved"}, user)

    {:ok, job} =
      Oban.Testing.with_testing_mode(:manual, fn ->
        Brando.Publisher.schedule_revision(Page, page.id, 0, DateTime.add(DateTime.utc_now(), 1, :day), user)
      end)

    options = Revisions.comparison_options(Page, page.id)
    view = edit(conn, page)
    review(view)
    Repo.update!(Ecto.Changeset.change(page, title: "Concurrent write"))
    ref = make_ref()
    :ok = :telemetry.attach(ref, [:brando_integration, :repo, :query], &locked/4, {self(), view.pid, ref})
    on_exit(fn -> :telemetry.detach(ref) end)
    view |> element("#page_form-impact [phx-value-mode=store_revision]") |> render_click()
    assert_push_event(view, "b:alert", _, 5000)
    assert Revisions.comparison_options(Page, page.id) == options
    assert Repo.get!(Oban.Job, job.id).state == "scheduled"
    assert Repo.reload!(page).title == "Concurrent write"
    assert_received ^ref
  end

  defp locked(_, _, %{source: "pages", query: query}, {test, pid, ref}) when self() == pid do
    if query =~ "FOR UPDATE", do: send(test, ref)
  end

  defp locked(_, _, _, _), do: :ok
end
