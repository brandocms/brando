defmodule BrandoAdmin.FormPageLayoutTest do
  # The page the tests have a form in (`Brando.Test.AdminPage`) against the one an
  # editor has it in
  use Brando.LiveCase, async: true

  test "a form's page in the tests is the admin's without the views nested in it", c do
    page = Factory.insert(:page, creator: c.current_user)

    [alone, whole] =
      for alone? <- [true, false] do
        put_test_env(:form_page_alone, alone?)
        {view, html} = live_form(c.conn, "/admin/pages/update/#{page.id}")

        {length(Phoenix.LiveViewTest.live_children(view)),
         html |> LazyHTML.from_document() |> LazyHTML.query("#admin") |> around()}
      end

    assert {0, [{"div", _, [_ | _]}] = page} = alone
    assert {4, ^page} = whole
  end

  test "a test that asks for the views it left out is told how to have them", c do
    page = Factory.insert(:page, creator: c.current_user)
    {view, _} = live_form(c.conn, "/admin/pages/update/#{page.id}")

    for ask <- [&live_children/1, &find_live_child(&1, "brando-nav")],
        do: assert_raise(ExUnit.AssertionError, ~r/admin_views: true/, fn -> ask.(view) end)
  end

  # The elements and the names of their attributes, down to the form
  defp around(nodes) when is_struct(nodes), do: nodes |> LazyHTML.to_tree(skip_whitespace_nodes: true) |> around()
  defp around(nodes), do: for({tag, attributes, children} <- nodes, do: around(tag, attributes, children))

  defp around("article" = tag, attributes, _form), do: {tag, attributes, []}
  defp around(tag, attributes, children), do: {tag, Enum.map(attributes, &elem(&1, 0)), around(children)}
end
