defmodule BrandoAdmin.MetaDrawerRecoveryTest do
  # The Meta drawer's image after a recovery copy comes back, from the
  # recovery prompt or from LiveView's form recovery after a reconnect: the
  # drawer shows the copy's image and its hidden input holds the id, so the
  # save writes it (#4162). The browser's capture and restore of the meta
  # image is in e2e/playwright/tests/pages/draft-media.spec.js.
  use Brando.LiveCase, async: true

  alias Brando.Pages.Page
  alias BrandoAdmin.Components.Form

  @form "#page_form_form"

  setup %{current_user: user} do
    [saved, other] = for _ <- 1..2, do: Factory.insert(:image, creator: user, status: :processed)
    %{saved: saved, other: other}
  end

  defp page(c, meta_image) do
    page = Factory.insert(:page, creator: c.current_user, meta_image_id: meta_image && meta_image.id)
    Map.merge(c, %{page: page, path: "/admin/pages/update/#{page.id}"})
  end

  defp open(%{conn: conn, path: path}) do
    {view, _html} = live_form(conn, path)
    view
  end

  # What the upload manager, or the field's remove button, sends the form
  defp send_form(view, message) do
    Phoenix.LiveView.send_update(view.pid, Form, [id: "page_form"] ++ message)
    _ = :sys.get_state(view.pid)
    render(view)
  end

  defp set_meta_image(view, nil), do: send_form(view, event: "clear_entry_field_asset", field: :meta_image, path: [])

  defp set_meta_image(view, image),
    do:
      send_form(view,
        event: "entry_field_upload_complete",
        asset_type: :image,
        field: :meta_image,
        path: [],
        asset: image
      )

  defp params(view), do: view |> render() |> form_params(@form)

  # The form's hook capturing the form as the browser serializes it
  defp capture(view) do
    main = Plug.Conn.Query.encode(params(view))
    generation = System.unique_integer([:positive])

    view
    |> with_target(cid_of(view, "#page_form-el"))
    |> render_hook("draft_capture", %{"main" => main, "blocks" => %{}, "generation" => generation, "request_id" => 1})

    assert_push_event(view, "b:draft-saved", %{generation: ^generation}, 10_000)
  end

  # Leaves the page with its recovery copy, reopens it and restores the copy
  # its notice offers
  defp come_back(:recovery_prompt, c, view) do
    capture(view)
    kill_live(view)
    view = open(c)
    view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
    view |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
    refute has_element?(view, "[data-testid=draft-panel]")
    view
  end

  # Reconnects, and the browser recovers the form as it held it
  defp come_back(:reconnect, c, view) do
    recovered = params(view)
    kill_live(view)
    view = open(c)
    view |> with_target(cid_of(view, @form)) |> render_hook("recover_form", recovered)
    view
  end

  # The image the Meta drawer's field shows, and its hidden input
  defp drawer_image(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.attribute("#page_meta_image-media", "data-asset-id")
    |> List.first()
    |> to_id()
  end

  defp input_image(view), do: view |> params() |> get_in(["page", "meta_image_id"]) |> to_id()

  defp to_id(nil), do: nil
  defp to_id(""), do: nil
  defp to_id(id), do: String.to_integer(id)

  defp save(view) do
    assert {:ok, _path} = Brando.Test.save_form(view, Page)
  end

  defp restored(c, saved, copy) do
    c = page(c, saved)
    view = open(c)
    set_meta_image(view, copy)
    {c, come_back(c.way, c, view)}
  end

  for {way, name} <- [recovery_prompt: "the recovery prompt", reconnect: "a reconnect"] do
    describe "back from #{name}" do
      setup do: %{way: unquote(way)}

      test "an image where the saved page has none", c do
        {c, view} = restored(c, nil, c.other)

        assert drawer_image(view) == c.other.id
        assert input_image(view) == c.other.id
        save(view)
        assert Repo.get!(Page, c.page.id).meta_image_id == c.other.id
      end

      test "a different image than the saved page's", c do
        {c, view} = restored(c, c.saved, c.other)

        assert drawer_image(view) == c.other.id
        assert input_image(view) == c.other.id
        save(view)
        assert Repo.get!(Page, c.page.id).meta_image_id == c.other.id
      end

      test "the image removed where the saved page has one", c do
        {c, view} = restored(c, c.saved, nil)

        assert drawer_image(view) == nil
        assert input_image(view) == nil
        save(view)
        assert Repo.get!(Page, c.page.id).meta_image_id == nil
      end
    end
  end
end
