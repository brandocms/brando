defmodule BrandoAdmin.PageVarsTest do
  # A page's own variables (the Advanced tab). These were browser tests in
  # e2e/playwright/tests/pages/page-vars-upload.spec.js and
  # page-vars-labels.spec.js.
  use Brando.LiveCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Var

  setup %{current_user: user} do
    page = Factory.insert(:page, creator: user, title: "Variables", uri: "variables")
    %{page: page, path: "/admin/pages/update/#{page.id}"}
  end

  defp saved_vars(page), do: Repo.all(from v in Var, where: v.page_id == ^page.id, order_by: [v.sequence, v.id])

  # The first submit asks the browser for the blocks (`b:submit`), the second saves
  defp save(view) do
    view |> form("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> form("#page_form_form") |> render_submit()
    assert_redirect(view, 5_000)
  end

  describe "reconnecting after another editor saved a rich-text variable" do
    setup %{conn: conn, page: page, path: path} do
      var =
        Repo.insert!(%Var{
          page_id: page.id,
          type: :rich_text,
          key: "intro",
          label: %{"en" => "Introduction"},
          value: "<p>Before</p>",
          sequence: 0
        })

      Repo.insert!(%Var{
        page_id: page.id,
        type: :select,
        key: "layout",
        label: %{"en" => "Layout"},
        value: "grid",
        options: [%Var.Option{label: %{"en" => "Grid"}, value: "grid"}],
        sequence: 1
      })

      {view, html} = live_form(conn, path)
      captured = recovery_params(html, "#page_form_form")
      kill_live(view)

      var |> Ecto.Changeset.change(value: "<p>Saved</p>") |> Repo.update!()
      {view, _html} = live_form(conn, path)
      %{view: view, captured: captured}
    end

    defp recover(view, params) do
      view |> with_target(cid_of(view, "#page_form-el")) |> render_hook("recover_form", params)
      view |> render() |> form_params("#page_form_form") |> get_in(["page", "vars", "0", "value"])
    end

    defp reconnect(view, context) do
      params = view |> render() |> recovery_params("#page_form_form")
      kill_live(view)
      {view, _html} = live_form(context.conn, context.path)
      {view, recover(view, params)}
    end

    test "blank option translations don't make an untouched page conflict", %{view: view, captured: captured} do
      label = get_in(captured, ["page", "vars", "1", "options", "0", "label"])
      assert %{"en" => "Grid", "no" => ""} = label
      captured = put_in(captured, ["page", "vars", "1", "options", "0", "label", "_unused_no"], "")
      assert recover(view, captured) == "<p>Saved</p>"
      refute has_element?(view, ~s([data-testid="saved-elsewhere"][data-field="vars"]))
    end

    test "a field edited offline stays local even if it matches the old text", %{view: view, captured: captured} = c do
      edited = Map.put(captured, "__offline_edits", "page[vars][0][value]")
      assert recover(view, edited) == "<p>Before</p>"
      assert has_element?(view, ~s([data-testid="saved-elsewhere"][data-field="vars"]))

      # A second disconnect starts a fresh list of offline edits.
      {view, text} = reconnect(view, c)
      assert text == "<p>Before</p>"
      assert has_element?(view, ~s([data-testid="saved-elsewhere"][data-field="vars"]))

      view |> element(~s([data-testid="saved-elsewhere"] button), "Keep my version") |> render_click()
      {view, text} = reconnect(view, c)
      assert text == "<p>Before</p>"
      refute has_element?(view, ~s([data-testid="saved-elsewhere"][data-field="vars"]))
    end

    test "a translated option is a local edit", %{view: view, captured: captured} do
      edited = put_in(captured, ["page", "vars", "1", "options", "0", "label", "no"], "Rutenett")
      assert recover(view, edited) == "<p>Before</p>"
      assert has_element?(view, ~s([data-testid="saved-elsewhere"][data-field="vars"]))
      params = form_params(render(view), "#page_form_form")
      assert get_in(params, ["page", "vars", "1", "options", "0", "label", "no"]) == "Rutenett"
    end

    test "a local edit stays in the form for the editor to settle", %{view: view, captured: captured} do
      edited = put_in(captured, ["page", "vars", "0", "value"], "<p>Mine</p>")
      assert recover(view, edited) == "<p>Mine</p>"
      assert has_element?(view, ~s([data-testid="saved-elsewhere"][data-field="vars"]))
    end
  end

  # A page variable has no block to take its value: the variable sets its
  # input in the browser (`b:validate`), which sends the form. Before, a
  # reset only changed what the variable showed, and the save kept the image.
  test "an image variable's reset is saved", %{conn: conn, current_user: user} = c do
    image = Factory.insert(:image, creator: user, status: :processed)

    Repo.insert!(%Var{
      page_id: c.page.id,
      type: :image,
      key: "hero_image",
      label: %{"en" => "Hero image"},
      image_id: image.id,
      sequence: 0
    })

    {view, _html} = live_form(conn, c.path)
    view |> element("[phx-click*=reset_image]") |> render_click()

    assert_push_event(view, "b:validate", %{target: "page[vars][0][image_id]" = target, value: ""})
    path = String.split(target, ["[", "]"], trim: true)
    params = view |> render() |> form_params("#page_form_form") |> put_in(path, "") |> Map.put("_target", path)
    view |> element("#page_form_form") |> render_change(params)

    save(view)
    assert [%Var{key: "hero_image", image_id: nil}] = saved_vars(c.page)
  end

  test "deleting a variable keeps the label of the one after it", %{conn: conn} = c do
    {view, _html} = live_form(conn, c.path)
    view |> element("#page_vars-add-entry") |> render_click()
    view |> element("#page_vars-add-entry") |> render_click()
    assert view |> render() |> Floki.parse_document!() |> Floki.find(".subform--vars .vars-row") |> length() == 2

    # The first row's delete button
    params =
      view
      |> render()
      |> form_params("#page_form_form")
      |> put_in(["page", "drop_var_ids"], ["0"])
      |> Map.put("_target", ["page", "drop_var_ids"])

    view |> element("#page_form_form") |> render_change(params)

    rows = view |> render() |> Floki.parse_document!() |> Floki.find(".subform--vars .vars-row")
    assert [row] = rows
    assert row |> Floki.find(".variable-key > span") |> Floki.text() =~ "Label"

    save(view)
    assert [%Var{label: %{"en" => "Label"}}] = saved_vars(c.page)
  end
end
