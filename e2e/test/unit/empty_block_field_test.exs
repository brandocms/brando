defmodule E2eProject.EmptyBlockFieldTest do
  # An empty block field offers the modules this field usually starts with
  # (`Brando.Content.StartingModules`), counted from the E2E seeds' cases, or
  # the field's `starts_with:` and then the module picker's order where
  # there is too little to count. The tiles' layout at two widths is
  # empty-block-field.spec.js's. Not async: the form's LiveView shares the
  # test's sandbox.
  use E2eProjectWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias E2eProject.Projects.Project
  alias E2eProject.SyncTest.Article

  @welcome "[data-testid=blocks-welcome]"
  @tiles "[data-testid=blocks-welcome] [data-testid=starting-module]"

  setup %{conn: conn} do
    {conn, user} = log_in_as(conn, role: :superuser)
    %{conn: conn, user: user}
  end

  test "a tile whose module starts in a container inserts both, and they are saved", %{
    conn: conn,
    user: user
  } do
    project = empty_case(user)
    {view, _html} = open_form(conn, project)

    tile = "#{@tiles}[data-container-ref]"
    [module_ref] = view |> query(tile) |> LazyHTML.attribute("data-module-ref")
    view |> element(tile) |> render_click()
    refute has_element?(view, @welcome)
    assert children(view) == [module_ref]

    assert {:ok, _path} = save_form(view, Project)
    {view, _html} = open_form(conn, project)
    assert children(view) == [module_ref]
    refute has_element?(view, @welcome)
  end

  test "without content to count, pinned modules come first and the rest follow the picker", %{
    conn: conn,
    user: user
  } do
    article =
      insert_entry(Article, %{title: "Empty article", language: :en, status: :draft, year: 2026},
        user: user
      )

    {view, _html} = open_form(conn, article)

    pinned = E2eProject.Repo.get_by!(Brando.Content.Module, class: "rich-text-article")
    offered = view |> query(@tiles) |> LazyHTML.attribute("data-module-ref")
    assert [first | rest] = offered
    assert length(offered) == 4
    # `starts_with: ["rich-text-article"]` on the field
    assert first == "local:#{pinned.id}"
    refute has_element?(view, "#{@welcome} [data-testid=starting-module-count]")
    assert view |> query(~s(#{@tiles}[data-source="order"])) |> Enum.count() == 4

    view |> element("#{@welcome} [data-testid=all-modules]") |> render_click()
    picker = view |> query(".module-picker .module-row") |> LazyHTML.attribute("data-module-ref")
    assert rest == picker |> Enum.reject(&(&1 == first)) |> Enum.take(3)
  end

  test "a new entry asks to be saved before Build with AI, and a copied block can be pasted first",
       %{
         conn: conn,
         user: user
       } do
    {view, _html} = open_form(conn, Project)
    assert has_element?(view, "#{@welcome} [data-testid=build-with-ai][disabled]")
    assert has_element?(view, "#{@welcome} .blocks-welcome-hint")
    refute has_element?(view, "[data-testid=paste-first-block]")

    # The first block of the front page, copied
    {front, _html} = open_form(conn, E2eProject.Repo.get!(Brando.Pages.Page, 1))
    [uid | _] = front |> query("form[id^=entry_block_form-]") |> LazyHTML.attribute("id")
    uid = String.replace_prefix(uid, "entry_block_form-", "")
    front |> element("#block-#{uid}-dropdown button[phx-click=copy_block]") |> render_click()
    render(front)

    {view, _html} = open_form(conn, empty_case(user))
    view |> element("[data-testid=paste-first-block]") |> render_click()
    refute has_element?(view, @welcome)
    assert view |> query("form[id^=entry_block_form-]") |> Enum.count() == 1
  end

  defp empty_case(user),
    do: insert_entry(Project, %{title: "Tom case", language: :no, status: :draft}, user: user)

  # The modules of the container's children, as their forms post them
  defp children(view) do
    view
    |> query(~s([data-block-type="container"] .block-children input[name="child_block[module_id]"]))
    |> LazyHTML.attribute("value")
    |> Enum.map(&"local:#{&1}")
  end

  defp query(view, selector),
    do: view |> render() |> LazyHTML.from_document() |> LazyHTML.query(selector)
end
