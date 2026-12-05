defmodule BrandoAdmin.Live.Content.ModuleEditorLiveTest do
  # A module's vars and refs through the editor's LiveView: a select var
  # with an option and a text ref are created, duplicated with what they
  # hold, saved, and removed again behind the confirmation a save that
  # removes them asks for.
  use Brando.LiveCase, async: true

  alias Brando.Content.Module

  @form "#module_form"

  setup do
    put_test_env(:authorization_mode, :legacy)
    put_test_env(:tenancy_mode, :none)
  end

  defp saved(id), do: Module |> Repo.get!(id) |> Repo.preload([:vars, :refs], force: true)

  defp change(view, params), do: view |> element(@form) |> render_change(%{"module" => params})

  # A delete button drops its row by the index it carries
  defp drop(view, label, param) do
    [index] =
      view
      |> element("button[aria-label='#{label}']")
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.attribute("value")

    change(view, %{param => [index]})
  end

  test "vars and refs are duplicated with their values, saved, and removed after the confirmation", %{conn: conn} do
    {:ok, list, _html} = live(conn, "/admin/config/content/modules")
    {:error, {:live_redirect, %{to: path}}} = list |> element("button", "Create new") |> render_click()
    "/admin/config/content/modules/update/" <> id = path
    {:ok, view, _html} = live(conn, path)

    render_click(view, "create_var", %{"type" => "select"})
    view |> element("button[phx-click*=add_select_var_option]") |> render_click()

    change(view, %{
      "vars" => %{
        "0" => %{
          "key" => "theme",
          "label" => %{"en" => "Theme"},
          "options" => %{"0" => %{"label" => %{"en" => "Dark"}, "value" => "dark"}}
        }
      }
    })

    # The copy goes first, with the option
    view |> element("button[aria-label='Duplicate variable theme']") |> render_click()
    assert has_element?(view, "input[name='module[vars][0][key]'][value='theme_copy']")
    assert has_element?(view, "input[name='module[vars][0][options][0][label][en]'][value='Dark']")
    assert has_element?(view, "input[name='module[vars][0][options][0][value]'][value='dark']")

    render_click(view, "create_ref", %{"type" => "text"})

    change(view, %{
      "refs" => %{
        "0" => %{
          "name" => "intro_text",
          "description" => "Editable introduction",
          "data" => %{"data" => %{"text" => "Intro text"}}
        }
      }
    })

    view |> element("button[aria-label='Duplicate reference intro_text']") |> render_click()
    assert has_element?(view, "input[name='module[refs][0][name]'][value='intro_text_copy']")
    assert view |> element("textarea[name='module[refs][0][description]']") |> render() =~ "Editable introduction"
    assert has_element?(view, "input[name='module[refs][0][data][data][text]'][value='Intro text']")

    view |> form(@form) |> render_submit()

    module = saved(id)
    assert module.vars |> Enum.map(& &1.key) |> Enum.sort() == ["theme", "theme_copy"]
    theme_copy = Enum.find(module.vars, &(&1.key == "theme_copy"))
    assert [%{label: %{"en" => "Dark"}, value: "dark"}] = theme_copy.options
    assert module.refs |> Enum.map(& &1.name) |> Enum.sort() == ["intro_text", "intro_text_copy"]
    intro_copy = Enum.find(module.refs, &(&1.name == "intro_text_copy"))
    assert intro_copy.description == "Editable introduction"
    assert intro_copy.data.data.text == "Intro text"

    {:ok, view, _html} = live(conn, path)
    drop(view, "Delete variable theme_copy", "drop_var_ids")
    drop(view, "Delete reference intro_text_copy", "drop_ref_ids")
    refute has_element?(view, "button[aria-label='Edit variable theme_copy']")
    refute has_element?(view, "button[aria-label='Edit reference intro_text_copy']")

    # Removing them changes every block of the module: the save waits, naming them
    view |> form(@form) |> render_submit()
    assert has_element?(view, "#module-destructive-modal", "theme_copy")
    assert has_element?(view, "#module-destructive-modal", "intro_text_copy")
    assert length(saved(id).vars) == 2

    view |> element("#module-destructive-modal button", "Save anyway") |> render_click()

    module = saved(id)
    assert Enum.map(module.vars, & &1.key) == ["theme"]
    assert Enum.map(module.refs, & &1.name) == ["intro_text"]
  end
end
