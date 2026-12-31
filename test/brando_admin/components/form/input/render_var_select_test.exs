defmodule BrandoAdmin.Components.Form.Input.RenderVarSelectTest do
  # A select var's choices are typed in the module editor by another admin.
  # Select escapes option labels itself (OptionLabelsTest), so they arrive as
  # plain strings: escaping them here as well would show `&lt;` to editors.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Brando.Content.Var
  alias BrandoAdmin.Components.Form.Input.RenderVar

  test "option labels arrive as plain strings, for Select to escape once" do
    label = ~s(<img src="data:," onerror="document.title=1">Small & co)

    # A string, not `{:safe, _}`: Select treats a safe tuple as markup.
    assert [%{label: ^label, value: "s"}] =
             RenderVar.select_options([%Var.Option{label: %{"en" => label, "no" => label}, value: "s"}])
  end

  # A component of the site's own can draw a variable to edit, without the list it is in
  test "\"Add option\" asks the LiveView when nothing says which list the variable is in" do
    var = Phoenix.Component.to_form(Ecto.Changeset.change(%Var{type: :select, key: "size", options: []}), as: "var")
    html = render_component(RenderVar, id: "size-var", var: var, edit: true)

    assert [click] =
             html
             |> Floki.parse_document!()
             |> Floki.attribute("button[phx-click*=add_select_var_option]", "phx-click")

    assert [["push", push]] = Jason.decode!(click)
    refute is_map_key(push, "target")
  end
end
