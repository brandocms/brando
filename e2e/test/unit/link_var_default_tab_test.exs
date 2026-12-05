defmodule E2eProject.LinkVarDefaultTabTest do
  # A link var's Default tab (Link settings in the var editor) is where its
  # link dialog opens while the link is empty. The seeded Kulturslider
  # module's `cta` var has no link in the module nor in the Kulturkalender
  # page's blocks: saving the module with Content as the default moves those
  # blocks' empty vars onto it, and a block added afterwards starts there.
  # Not async: the forms' LiveViews share the test's sandbox.
  use E2eProjectWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Brando.Pages.Page

  test "an existing block and a new block open an empty link on Content", %{conn: conn} do
    {conn, _user} = log_in_as(conn, role: :superuser)
    module = E2eProject.Repo.get_by!(Brando.Content.Module, class: "kulturslider")

    {:ok, editor, _html} = live(conn, "/admin/config/content/modules/update/#{module.id}")

    assert editor
           |> element(~s(input[name="module[vars][1][link_default_type]"][value="url"]))
           |> render() =~ "checked"

    editor
    |> form("#module_form", %{
      "module" => %{"vars" => %{"1" => %{"link_default_type" => "identifier"}}}
    })
    |> render_change()

    editor |> form("#module_form") |> render_submit()
    assert_redirect(editor, "/admin/config/content/modules")

    # The page's blocks were synced when the module was saved
    page = E2eProject.Repo.get_by!(Page, uri: "kulturkalender")
    {view, _html} = open_form(conn, page)
    uid = view |> block_uids() |> hd()
    assert_opens_on_content(view, uid)

    # A block added now is copied from the module
    {view, _html} = open_form(conn, Page)
    uid = add_block(view, Page, module)
    assert_opens_on_content(view, uid)
  end

  # `cta` is the block's second var
  defp assert_opens_on_content(view, uid) do
    dialog = ~s(#block-#{uid} [id$="_vars_1-link-config"])
    assert has_element?(view, ~s(#block-#{uid} .link-preview.link-preview--empty))
    assert has_element?(view, ~s(#{dialog} input[type=radio][value="identifier"][checked]))
    assert has_element?(view, "#{dialog} .identifier-picker")

    # A default, not a lock: the editor can still type a URL
    [name] =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query(~s(#{dialog} input[type=radio][value="url"]))
      |> LazyHTML.attribute("name")

    path = name |> Plug.Conn.Query.decode() |> key_path()
    change = path |> Enum.reverse() |> Enum.reduce("url", &%{&1 => &2})
    view |> form("#entry_block_form-#{uid}", change) |> render_change(%{"_target" => path})

    assert has_element?(view, ~s(#{dialog} input[type=radio][value="url"][checked]))
    assert has_element?(view, ~s(#{dialog} .link-picker-url input[type=text]))
  end

  defp key_path(map) when is_map(map) and map_size(map) == 1,
    do: map |> Enum.at(0) |> then(fn {k, v} -> [k | key_path(v)] end)

  defp key_path(_), do: []

  defp block_uids(view) do
    view
    |> render()
    |> LazyHTML.from_document()
    |> LazyHTML.query("form[id^=entry_block_form-]")
    |> LazyHTML.attribute("id")
    |> Enum.map(&String.replace_prefix(&1, "entry_block_form-", ""))
  end
end
