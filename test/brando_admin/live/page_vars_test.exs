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
      kill_live(view)

      var |> Ecto.Changeset.change(value: "<p>Saved</p>") |> Repo.update!()
      {view, _html} = live_form(conn, path)
      %{view: view, html: html, key: "id-#{var.id}"}
    end

    defp recover(view, html, typed \\ []) do
      page_returns(view, html, "page_form", typed)
      view |> render() |> form_params("#page_form_form") |> get_in(["page", "vars", "0", "value"])
    end

    defp reconnect(view, context) do
      Brando.Test.EditSessionFlushes.flush_all()
      html = render(view)
      kill_live(view)
      {view, _html} = live_form(context.conn, context.path)
      {view, recover(view, html)}
    end

    test "an untouched page shows what was saved meanwhile", %{view: view, html: html} do
      assert recover(view, html) == "<p>Saved</p>"
    end

    test "a field edited offline keeps its text, whatever it is", %{view: view, html: html} = c do
      assert recover(view, html, [typed_input("page[vars][0][value]", "<p>Before</p>", rows: [c.key])]) == "<p>Before</p>"

      # It is this editor's own from here, also after the next disconnect
      {view, text} = reconnect(view, c)
      assert text == "<p>Before</p>"
      save(view)
      assert [%Var{value: "<p>Before</p>"}, _] = saved_vars(c.page)
    end

    test "an option translated offline stays beside what was saved", %{view: view, html: html} = c do
      path = ["page", "vars", "1", "options", "0", "label", "no"]
      # The option has no key of its own in the page
      typed = %{typed_input("page[vars][1][options][0][label][no]", "Rutenett") | "rows" => nil}

      assert recover(view, html, [typed]) == "<p>Saved</p>"
      assert view |> render() |> form_params("#page_form_form") |> get_in(path) == "Rutenett"
      save(view)
      assert [%Var{value: "<p>Saved</p>"}, %Var{options: [%{label: label}]}] = saved_vars(c.page)
      assert label == %{"en" => "Grid", "no" => "Rutenett"}
    end

    test "what was typed before the connection was lost comes back", %{view: view} = c do
      params = view |> render() |> form_params("#page_form_form") |> put_in(["page", "vars", "0", "value"], "<p>Mine</p>")
      view |> element("#page_form_form") |> render_change(Map.put(params, "_target", ["page", "vars", "0", "value"]))
      assert {_, "<p>Mine</p>"} = reconnect(view, c)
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
