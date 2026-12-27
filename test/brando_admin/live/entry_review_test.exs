defmodule BrandoAdmin.EntryReviewTest do
  use Brando.LiveCase, async: true
  @moduletag :capture_log

  alias Brando.Pages.Page
  alias Brando.Revisions
  alias BrandoAdmin.Components.Form
  alias BrandoAdmin.LiveView.Form.Tabs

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

  test "Content shows deactivation of a block", %{conn: conn, current_user: user} do
    %{page: page, intro: block} = Brando.FrontendEditFixtures.page_with_blocks(user)
    {view, _} = live_form(conn, "/admin/pages/update/#{page.id}")
    selector = "#entry_block_form-#{block.uid}"
    path = ["entry_block", "block", "active"]
    params = view |> render() |> form_params(selector) |> put_in(path, "false") |> Map.put("_target", path)
    view |> element(selector) |> render_change(params)
    review(view)
    assert has_element?(view, "#page_form-impact-content", "Active")
    assert has_element?(view, "#page_form-impact-content", "No")
  end

  test "Content shows a change of parent page", %{conn: conn, current_user: user} do
    page = Factory.insert(:page, creator: user)
    parent = Factory.insert(:page, creator: user)
    {view, _} = live_form(conn, "/admin/pages/update/#{page.id}")
    params = view |> render() |> form_params("#page_form_form") |> put_in(["page", "parent_id"], to_string(parent.id))
    view |> element("#page_form_form") |> render_change(Map.put(params, "_target", ["page", "parent_id"]))
    review(view)
    assert has_element?(view, "#page_form-impact-content", "Parent")
    assert has_element?(view, "#page_form-impact-content", to_string(parent.id))
  end

  test "review a revision whose block predates slot_remap", %{conn: conn, current_user: user} do
    %{page: page} = Brando.FrontendEditFixtures.page_with_blocks(user)
    {:ok, snapshot} = Brando.Impact.Dynamic.load(Page, page.id, user)
    [first | rest] = snapshot.entry_blocks
    old = %{snapshot | title: "Old title", entry_blocks: [%{first | block: Map.delete(first.block, :slot_remap)} | rest]}
    {:ok, rev} = Revisions.create_revision(old, user, false)
    {view, _} = live_form(conn, "/admin/pages/update/#{page.id}")
    view |> with_target(cid_of(view, "#page_form-el")) |> render_hook("review_entry", %{"revision" => rev.revision})
    Brando.Test.await_selector(view, "#page_form-impact-content")
    assert has_element?(view, "#page_form-impact-content", "Old title")
  end

  for action <- [:store, :save] do
    @tag action: action
    test "a new review can store the same edits after a selected page changed before #{action}", %{
      conn: conn,
      current_user: user,
      action: action
    } do
      page = Factory.insert(:page, creator: user, uri: "impact-source")
      listing = Factory.insert(:page, creator: user, uri: "impact-listing")
      {:ok, identifier} = Brando.Content.create_identifier(Page, listing)
      options = Revisions.comparison_options(Page, page.id)
      view = edit(conn, page)
      review(view)
      choose_page(view, identifier.url)
      Repo.update!(Ecto.Changeset.change(listing, title: "Changed listing"))

      case action do
        :save -> save(view, accept(view))
        :store -> view |> element("#page_form-impact [phx-value-mode=store_revision]") |> render_click()
      end

      assert_push_event(view, "b:alert", _, 5000)
      assert Revisions.comparison_options(Page, page.id) == options
      review(view)
      choose_page(view, identifier.url)
      view |> element("#page_form-impact [phx-value-mode=store_revision]") |> render_click()
      settle(view)
      assert [%{revision: revision} | ^options] = Revisions.comparison_options(Page, page.id)
      assert {:ok, {_, {_, %{title: "Reviewed title"}}}} = Revisions.get_revision(Page, page.id, revision)
      assert Repo.reload!(page).title == page.title
    end
  end

  # Drive the Form messages directly so a tab handoff can land exactly
  # between collection and the last reply from a block field.
  defp reviewed_socket(view) do
    review(view)
    assigns = Brando.TransformerForms.form_assigns(view, "page_form")
    %Phoenix.LiveView.Socket{assigns: Map.put(assigns, :__changed__, %{})}
  end

  defp accept_review(socket, mode) do
    request = socket.assigns.impact_review
    baseline = {Brando.Impact.Dynamic.fingerprint(socket.assigns.entry), %{consumer: nil, references: nil}}

    {:ok, socket} =
      Form.update(
        %{id: "page_form", action: :accept_review, mode: mode, request_id: request.id, baseline: baseline},
        socket
      )

    socket
  end

  test "opening a comparison while a revision is collecting lets both requests finish", %{conn: conn, current_user: user} do
    page = Factory.insert(:page, creator: user)
    socket = conn |> edit(page) |> reviewed_socket()
    {:noreply, socket} = Form.handle_event("close_entry_review", %{}, socket)

    {:noreply, socket} = Form.handle_event("store_revision", %{}, socket)
    assert_received {:phoenix, :send_update, {_, %{event: "fetch_root_blocks", tag: revision}}}
    {:noreply, socket} = Form.handle_event("review_entry", %{}, socket)
    assert_received {:phoenix, :send_update, {_, %{event: "fetch_root_blocks", tag: review}}}

    reply = %{event: "provide_root_blocks", block_field: :blocks, root_changesets: [], tag: revision}
    {:ok, socket} = Form.update(reply, socket)
    assert {:ok, {_, {_, snapshot}}} = Revisions.get_last_revision(Page, page.id)
    assert snapshot.title == "Reviewed title"
    {:ok, socket} = Form.update(%{reply | tag: review}, socket)
    assert socket.assigns.impact_review.entry.title == "Reviewed title"
    assert {:ok, ^socket} = Form.update(reply, socket)
  end

  test "a reviewed submit cannot interrupt a save already collecting blocks", %{conn: conn, current_user: user} do
    page = Factory.insert(:page, creator: user)
    socket = conn |> edit(page) |> reviewed_socket()
    {:noreply, socket} = Form.handle_event("save_form", %{"form" => ""}, socket)
    assert socket.assigns.processing
    socket = accept_review(socket, "push_submit")
    {:noreply, socket} = Form.handle_event("save_form", %{"form" => "", "token" => socket.assigns[:save_token]}, socket)
    assert socket.assigns.processing
    assert is_nil(socket.assigns.review_guard)
  end

  test "a stale frontend rejects a reviewed continuation and drops its collected blocks", %{
    conn: conn,
    current_user: user
  } do
    page = Factory.insert(:page, creator: user)
    socket = conn |> edit(page) |> reviewed_socket() |> accept_review("push_submit")
    {:noreply, socket} = Form.handle_event("save_form", %{"form" => "", "token" => socket.assigns.save_token}, socket)
    {review, _} = socket.assigns.review_guard

    {:ok, socket} =
      Form.update(
        %{event: "provide_root_blocks", tag: {:save, review.id}, block_field: :blocks, root_changesets: []},
        socket
      )

    assert socket.assigns.all_blocks_received?
    socket = Phoenix.Component.assign(socket, frontend_edit: %{}, frontend_status: %{stale: %{name: "Other editor"}})
    {:noreply, socket} = Form.handle_event("save_form", %{"form" => "", "token" => socket.assigns.save_token}, socket)
    refute socket.assigns.all_blocks_received?
    assert is_nil(socket.assigns.block_changesets.blocks)
  end

  test "a reviewed save loses its continuation when another tab takes over", %{conn: conn, current_user: user} do
    page = Factory.insert(:page, creator: user)
    view = edit(conn, page)
    review(view)
    submit(view, accept(view))
    assert_push_event(view, "b:submit", %{token: token}, 5000)

    Phoenix.LiveView.send_update(view.pid, Form,
      id: "page_form",
      event: "tab_access",
      access: %{mode: :released, closed?: false}
    )

    Phoenix.LiveView.send_update(view.pid, Form, id: "page_form", event: "tab_access", access: %{mode: :editing})
    submit(view, %{token: token})
    settle(view)
    assert Repo.reload!(page).title == page.title
  end

  test "a fresh review still rejects invalid fields", %{conn: conn, current_user: user} do
    page = Factory.insert(:page, creator: user)
    view = edit(conn, page)
    change_title(view, "")
    review(view)
    view |> element("#page_form-impact [phx-value-mode=store_revision]") |> render_click()
    assert_push_event(view, "b:alert", _, 5000)
    assert Brando.TransformerForms.form_assigns(view, "page_form").form.source.errors[:title]
    assert Revisions.comparison_options(Page, page.id) == []
  end

  for action <- [:open, :store, :queued_store, :save] do
    @tag action: action
    test "a delayed #{action} reply cannot act after editing moves to another tab", %{
      conn: conn,
      current_user: user,
      action: action
    } do
      page = Factory.insert(:page, creator: user)
      socket = conn |> edit(page) |> reviewed_socket()

      {socket, tag} =
        case action do
          :open ->
            {:noreply, socket} = Form.handle_event("close_entry_review", %{}, socket)
            {:noreply, socket} = Form.handle_event("review_entry", %{}, socket)
            {socket, {:impact, socket.assigns.impact_collection.ref}}

          action when action in [:store, :queued_store] ->
            socket = accept_review(socket, "store_revision")
            {socket, {:impact, socket.assigns.impact_collection.ref}}

          :save ->
            id = socket.assigns.impact_review.id
            socket = accept_review(socket, "push_submit")

            {:noreply, socket} =
              Form.handle_event("save_form", %{"form" => "", "token" => socket.assigns.save_token}, socket)

            {socket, {:save, id}}
        end

      access = %{mode: :released, closed?: false, other: nil}
      # The parent marks the tab released before its tab_access message
      # reaches the component. A block reply may already be queued.
      socket =
        if action == :queued_store do
          Tabs.publish(socket, access)
        else
          {:ok, socket} = Form.update(%{event: "tab_access", access: access}, socket)
          socket
        end

      {:ok, socket} =
        Form.update(%{event: "provide_root_blocks", tag: tag, block_field: :blocks, root_changesets: []}, socket)

      assert Revisions.comparison_options(Page, page.id) == []
      assert is_nil(socket.assigns.impact_review)
      assert is_nil(socket.assigns.impact_collection)
      assert is_nil(socket.assigns[:save_token])
      assert is_nil(socket.assigns.review_guard)
      refute socket.assigns.processing
    end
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
