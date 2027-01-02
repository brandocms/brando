defmodule BrandoAdmin.PageVarsTest do
  # A page's own variables (the Advanced tab). These were browser tests in
  # e2e/playwright/tests/pages/page-vars-upload.spec.js and
  # page-vars-labels.spec.js.
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1]
  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Identifier
  alias Brando.Content.Var
  alias Brando.Sites.GlobalSet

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
      %{view: view, html: html, var: var}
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
      assert recover(view, html, [typed_in_form(html, "page[vars][0][value]", "<p>Before</p>")]) == "<p>Before</p>"

      # It is this editor's own from here, also after the next disconnect
      {view, text} = reconnect(view, c)
      assert text == "<p>Before</p>"
      save(view)
      assert [%Var{value: "<p>Before</p>"}, _] = saved_vars(c.page)
    end

    test "an option translated offline stays beside what was saved", %{view: view, html: html} = c do
      path = ["page", "vars", "1", "options", "0", "label", "no"]
      typed = typed_in_form(html, "page[vars][1][options][0][label][no]", "Rutenett")
      assert recover(view, html, [typed]) == "<p>Saved</p>"
      assert view |> render() |> form_params("#page_form_form") |> get_in(path) == "Rutenett"
      save(view)
      assert [%Var{value: "<p>Saved</p>"}, %Var{options: [%{label: label}]}] = saved_vars(c.page)
      assert label == %{"en" => "Grid", "no" => "Rutenett"}
    end

    test "typing in a variable is in that one, wherever it is by then", %{view: view, html: html} = c do
      typed = [typed_in_form(html, "page[vars][1][label][en]", "Layout, offline")]
      Repo.delete!(c.var)
      kill_live(view)
      {view, _html} = live_form(c.conn, c.path)
      page_returns(view, html, "page_form", typed)
      save(view)
      assert [%Var{key: "layout", label: %{"en" => "Layout, offline"}}] = saved_vars(c.page)
    end

    # A site's own component can draw rows that nothing in the page tells apart
    test "typing in a row the page has no name for goes into none, and is offered", %{view: view, html: html} do
      typed = %{typed_in_form(html, "page[vars][1][value]", "Typed offline") | "rows" => nil}
      assert recover(view, html, [typed]) == "<p>Saved</p>"
      assert view |> render() |> form_params("#page_form_form") |> get_in(["page", "vars", "1", "value"]) == "grid"
      view |> element("[data-testid=draft-notice] button", "Have a look") |> render_click()
      assert view |> element("[data-testid=draft-panel]") |> render() =~ "Typed offline"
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

  describe "\"Add option\" on a select variable" do
    defp select_var(owner) do
      attrs = %{type: :select, key: "layout", label: %{"en" => "Layout"}, value: "grid", sequence: 0}
      options = [%Var.Option{label: %{"en" => "Grid"}, value: "grid"}]
      Repo.insert!(struct!(Var, attrs |> Map.merge(owner) |> Map.put(:options, options)))
    end

    # The second click comes before the first is on the page
    defp add_two_options(view) do
      [click] =
        view
        |> element("button[phx-click*=add_select_var_option]")
        |> render()
        |> Floki.parse_fragment!()
        |> Floki.attribute("phx-click")

      [["push", push]] = Jason.decode!(click)
      queue_events(view, fn send -> for _ <- 1..2, do: send.(push["target"], "click", push["event"], push["value"]) end)
    end

    defp option_values(var), do: Var |> Repo.get!(var.id) |> Map.get(:options) |> Enum.map(& &1.value)

    test "adds one a click to a page's, which the save keeps", c do
      var = select_var(%{page_id: c.page.id})
      {view, _html} = live_form(c.conn, c.path)
      add_two_options(view)
      save(view)
      assert option_values(var) == ~w(grid option option)
    end

    test "adds one a click to a global set's, which the save keeps", c do
      set = Repo.insert!(%GlobalSet{label: "Settings", key: "settings", language: :en, creator_id: c.current_user.id})
      var = select_var(%{global_set_id: set.id})
      {view, _html} = live_form(c.conn, "/admin/config/global_sets/update/#{set.id}", "global_set_form")
      add_two_options(view)
      view |> form("#global_set_form_form") |> render_submit()
      assert_redirect(view, 5_000)
      assert option_values(var) == ~w(grid option option)
    end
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

    # The variable puts its entry in its input, and the browser sends the form. The picker
    # tells the variable after it has answered the click.
    defp put_in_browser(%{proxy: {ref, _, _}} = view) do
      settle(view)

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
