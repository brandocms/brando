defmodule BrandoAdmin.MultiSelectRelationResetTest do
  # "Reset value" in a multi-select of a has_many relation (a module set's
  # modules, as a project's categories): the next pick must not bring the
  # earlier selection back, and saved rows must be marked deleted, not just
  # dropped from the list. The pick list is rebuilt from the form's
  # changeset, so the reset has to clear it there. This was a browser test in
  # e2e/playwright/tests/projects/multi-select-reorder.spec.js; the
  # `b:validate` round trip of a pick stays covered by that spec's drag test.
  use Brando.LiveCase, async: true

  alias Brando.Content.ModuleSet
  alias Brando.Content.ModuleSetModule

  setup %{conn: conn, current_user: me} do
    [a, b, c] = for name <- ["A", "B", "C"], do: Factory.insert(:module, name: "Module #{name}", namespace: "general")
    set = Repo.insert!(%ModuleSet{title: "Set", creator_id: me.id})
    %{conn: conn, set: set, a: a, b: b, c: c}
  end

  defp open(%{conn: conn, set: set}) do
    {view, _} = live_form(conn, "/admin/config/content/module_sets/update/#{set.id}", "module_set_form")
    view
  end

  defp toggle_options(view),
    do: view |> element("#module_set_module_set_modules-field-base button.button-edit") |> render_click()

  defp click_option(view, module),
    do: view |> element("button.multiselect-option[value='#{module.id}']") |> render_click()

  defp reset(view), do: view |> element("button", "Reset value") |> render_click()

  defp save(view) do
    view |> with_target(cid_of(view, "#module_set_form-el")) |> render_hook("save_redirect_target", %{})
    view |> element("#module_set_form_form") |> render_submit()
  end

  defp saved_modules(set) do
    ModuleSet
    |> Repo.get!(set.id)
    |> Repo.preload(:module_set_modules)
    |> Map.fetch!(:module_set_modules)
    |> Enum.map(& &1.module_id)
  end

  test "a pick after a reset is the only one saved", c do
    view = open(c)
    toggle_options(view)
    for module <- [c.a, c.b, c.c], do: click_option(view, module)
    reset(view)
    click_option(view, c.b)
    toggle_options(view)
    save(view)

    assert saved_modules(c.set) == [c.b.id]
  end

  test "a reset of saved rows deletes them, and the new pick is saved", c do
    Repo.insert!(%ModuleSetModule{module_set_id: c.set.id, module_id: c.b.id, sequence: 0})
    view = open(c)
    toggle_options(view)
    reset(view)
    click_option(view, c.c)
    toggle_options(view)
    save(view)

    assert saved_modules(c.set) == [c.c.id]
  end
end
