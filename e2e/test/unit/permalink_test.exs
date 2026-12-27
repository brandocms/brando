defmodule E2eProjectWeb.PermalinkTest do
  # A form without block fields (a category's) offers a redirect when a save
  # changes the entry's URL, and "Save and continue editing" stays on the
  # form after the prompt is answered. This was a browser test in
  # e2e/playwright/tests/pages/permalink.spec.js; the page form's prompt is in
  # the root suite's permalink_live_test.exs. Not async: the form's LiveView
  # shares the test's sandbox, and redirects live in the node's SEO cache.
  use E2eProjectWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias E2eProject.Projects.Category

  @form "#category_form_form"
  @prompt "#category_form-permalink-redirect"

  setup %{conn: conn} do
    cached = Brando.Cache.get(:seo)
    on_exit(fn -> Brando.Cache.put(:seo, cached, :infinite) end)

    user = insert_user(role: :superuser)

    category =
      insert_entry(Category, %{title: "Design", slug: "design", status: :published}, user: user)

    {conn, _user} = log_in_as(conn, role: :superuser)
    %{conn: conn, category: category}
  end

  defp value(view, selector) do
    [value] =
      Regex.run(~r/value="([^"]*)"/, view |> element(selector) |> render(),
        capture: :all_but_first
      )

    value
  end

  test "a changed slug offers a redirect, and continuing to edit stays on the form", %{
    conn: conn,
    category: category
  } do
    path = "/admin/projects/categories/update/#{category.id}"
    {view, _html} = open_form(conn, category, path: path, form_id: "category_form")

    fields = %{"category" => %{"slug" => "creative-design"}}
    view |> form(@form, fields) |> render_change()

    # The button dispatches the save choice to the form hook. With no
    # blocks or transformers the hook's first push writes the entry.
    [click] =
      view
      |> element("#save-dropdown button", "Save and continue editing")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("button")
      |> LazyHTML.attribute("phx-click")

    assert [["dispatch", command]] = Jason.decode!(click)
    assert %{"event" => "brando:save-entry", "detail" => %{"stay" => true} = options} = command

    [target] =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("#category_form-save-source")
      |> LazyHTML.attribute("phx-target")

    view
    |> with_target(String.to_integer(target))
    |> render_hook("save_form", Map.put(options, "form", Plug.Conn.Query.encode(fields)))

    assert has_element?(view, @prompt)
    assert value(view, "#category_form-permalink-from") =~ ~r{/design$}
    assert value(view, "#category_form-permalink-to") =~ ~r{/creative-design$}
    assert Brando.Repo.get!(Category, category.id).slug == "creative-design"

    view |> element("#{@prompt} button", "Create redirect") |> render_click()
    refute has_element?(view, @prompt)
    refute has_element?(view, "#{@form} [data-testid=submit][disabled]")
    assert Process.alive?(view.pid)

    # The next save, of another field, prompts nothing and leaves the form
    assert {:ok, _to} =
             save_form(view, Category, %{title: "Creative Design"}, form_id: "category_form")

    assert Brando.Repo.get!(Category, category.id).title == "Creative Design"
  end
end
