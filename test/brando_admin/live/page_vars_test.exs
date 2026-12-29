defmodule BrandoAdmin.PageVarsTest do
  # A page's own variables (the Advanced tab). These were browser tests in
  # e2e/playwright/tests/pages/page-vars-upload.spec.js and
  # page-vars-labels.spec.js.
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1]
  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Identifier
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

    test "an untouched page shows what was saved meanwhile", %{view: view, captured: captured} do
      label = get_in(captured, ["page", "vars", "1", "options", "0", "label"])
      assert %{"en" => "Grid", "no" => ""} = label
      captured = put_in(captured, ["page", "vars", "1", "options", "0", "label", "_unused_no"], "")
      assert recover(view, captured) == "<p>Saved</p>"
    end

    test "a field edited offline keeps its text, whatever it is", %{view: view, captured: captured} = c do
      edited = Map.put(captured, "__offline_edits", "page[vars][0][value]")
      assert recover(view, edited) == "<p>Before</p>"

      # It is this editor's own from here, also after the next disconnect
      {view, text} = reconnect(view, c)
      assert text == "<p>Before</p>"
      save(view)
      assert [%Var{value: "<p>Before</p>"}, _] = saved_vars(c.page)
    end

    test "an option translated offline stays beside what was saved", %{view: view, captured: captured} = c do
      path = ["page", "vars", "1", "options", "0", "label", "no"]

      edited =
        captured
        |> put_in(path, "Rutenett")
        |> Map.put("__offline_edits", "page[vars][1][options][0][label][no]")

      assert recover(view, edited) == "<p>Saved</p>"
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

  describe "a link variable's entry" do
    @link ["page", "vars", "0", "identifier_id"]

    setup c do
      attrs = %{schema: Brando.Pages.Page, title: "Pier", language: :en, status: :published, url: "/pier"}
      entry = Factory.insert(:page, creator: c.current_user, title: "Pier", uri: "pier")
      pier = Repo.insert!(struct!(Identifier, Map.put(attrs, :entry_id, entry.id)))
      label = %{"en" => "Link"}
      Repo.insert!(%Var{page_id: c.page.id, type: :link, key: "link", label: label, link_type: :identifier, sequence: 0})

      other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
      b_conn = log_in_user(Phoenix.ConnTest.build_conn(), other)
      [a, b] = for conn <- [c.conn, b_conn], do: conn |> live_form(c.path) |> elem(0)
      %{a: a, b: b, pier: pier, option: "#page_vars_0-identifier-select-identifier-options [data-id='#{pier.id}']"}
    end

    defp linked(view), do: view |> render() |> form_params("#page_form_form") |> get_in(@link)

    # The variable puts its entry in its input, and the browser sends the form
    defp put_in_browser(%{proxy: {ref, _, _}} = view) do
      receive do
        {^ref, {:push_event, "b:validate", %{target: "page[vars][0][identifier_id]", value: value}}} ->
          params = view |> render() |> form_params("#page_form_form") |> put_in(@link, to_string(value))
          view |> element("#page_form_form") |> render_change(Map.put(params, "_target", @link))
      after
        0 -> :ok
      end
    end

    # The click was made on what the browser showed. By the time it arrives the
    # other editor's choice is in the form.
    test "chosen or taken back by one editor just before the other does the same", c do
      for expected <- [to_string(c.pier.id), ""] do
        [click] = c.b |> element(c.option) |> render() |> Floki.parse_fragment!() |> Floki.attribute("phx-click")
        [["push", push]] = Jason.decode!(click)
        c.a |> element(c.option) |> render_click()
        put_in_browser(c.a)
        await(fn -> linked(c.b) == expected end)
        queue_events(c.b, & &1.(push["target"], "click", push["event"], push["value"]))
        put_in_browser(c.b)
        for view <- [c.a, c.b], do: assert(linked(settled(view)) == expected)
      end

      c.a |> element(c.option) |> render_click()
      put_in_browser(c.a)
      save(c.a)
      assert [%Var{identifier_id: id}] = saved_vars(c.page)
      assert id == c.pier.id
    end

    defp settled(view), do: settle(view) && view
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
