defmodule BrandoAdmin.FormPageLayoutTest do
  # The page the tests have a form in (`Brando.Test.AdminPage`) against the one an
  # editor has it in
  use Brando.LiveCase, async: true

  test "a form's page in the tests is the admin's without the views nested in it", c do
    page = Factory.insert(:page, creator: c.current_user)
    path = "/admin/pages/update/#{page.id}"

    [alone, whole] =
      for alone? <- [true, false] do
        put_test_env(:form_page_alone, alone?)
        {view, html} = live_form(c.conn, path)
        {length(Phoenix.LiveViewTest.live_children(view)), around(html)}
      end

    assert {0, [{"div", _, [_ | _]}] = page} = alone
    assert {4, ^page} = whole
  end

  test "before LiveView connects it is the admin's own", c do
    page = Factory.insert(:page, creator: c.current_user)
    html = c.conn |> get("/admin/pages/update/#{page.id}") |> html_response(200)
    assert html =~ ~s(id="entry-skeleton")
    assert html =~ ~s(id="brando-nav")
  end

  test "a test that asks for the views it left out is told how to have them", c do
    page = Factory.insert(:page, creator: c.current_user)
    {view, _} = live_form(c.conn, "/admin/pages/update/#{page.id}")

    for ask <- [&live_children/1, &find_live_child(&1, "brando-nav")],
        do: assert_raise(ExUnit.AssertionError, ~r/admin_views: true/, fn -> ask.(view) end)
  end

  # The elements around the form, which is the view's own, without what is
  # another each time: the upload token and LiveView's marks
  defp around(html) when is_binary(html) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query("#admin")
    |> LazyHTML.to_tree(skip_whitespace_nodes: true)
    |> LazyHTML.Tree.postwalk(fn
      {"article", attributes, [{"div", [{"data-entry-form", _} | _], _form}]} -> {"article", attributes, [:form]}
      {tag, attributes, children} -> {tag, Enum.reject(attributes, &changes?/1), children}
      text -> text
    end)
  end

  defp changes?({"data-authorization-upload", _}), do: true
  defp changes?({name, _}), do: String.starts_with?(name, "data-phx-")
end
