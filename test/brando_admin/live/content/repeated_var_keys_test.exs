defmodule BrandoAdmin.Live.Content.RepeatedVarKeysTest do
  # What prints and what is edited goes by a variable's key, so two of them in one module or
  # table template can't have the same one
  use Brando.LiveCase, async: true

  alias Brando.Content
  alias Brando.Content.Module
  alias Brando.Content.TableTemplate
  alias Brando.Content.Var
  alias Brando.ProposalFixtures
  alias Phoenix.Socket.Broadcast

  @message "Two variables have the key photo. Give one of them another key."

  defp vars(keys), do: for(key <- keys, do: %{type: "string", key: key, label: "Label"})
  defp keys(schema, id), do: schema |> Repo.get!(id) |> Repo.preload(:vars) |> Map.fetch!(:vars) |> Enum.map(& &1.key)

  setup c, do: Brando.endpoint().subscribe("user:#{c.current_user.id}")

  test "a module with two isn't saved, and its editor says which key", c do
    module = ProposalFixtures.module!(c.current_user, "Teaser", "-", vars: vars(~w(photo caption)))
    {:ok, view, _html} = live(c.conn, "/admin/config/content/modules/update/#{module.id}")
    form = &form(view, "#module_form", %{"module" => %{"vars" => %{"1" => %{"key" => &1}}}})

    "photo" |> form.() |> render_change()
    assert has_element?(view, "#module_vars_1_key-error", @message)
    "photo" |> form.() |> render_submit()
    render_click(view, "confirm_destructive_save")
    assert has_element?(view, "#module_vars_1_key-error", @message)
    refute has_element?(view, "#module_vars_0_key-error", @message)
    assert_receive %Broadcast{event: "toast", payload: %{payload: @message}}
    assert keys(Module, module.id) == ~w(photo caption)

    "portrait" |> form.() |> render_submit()
    render_click(view, "confirm_destructive_save")
    assert keys(Module, module.id) == ~w(photo portrait)
  end

  test "nor is a table template", c do
    {:ok, template} = Content.create_table_template(%{name: "People", vars: vars(~w(photo caption))}, c.current_user)

    {view, _html} =
      live_form(c.conn, "/admin/config/content/table_templates/update/#{template.id}", "table_template_form")

    params = %{"table_template" => %{"vars" => %{"1" => %{"key" => "photo"}}}}
    view |> form("#table_template_form_form", params) |> render_submit()
    settle(view)
    assert has_element?(view, "#table_template_vars_1_key-error", @message)
    assert keys(TableTemplate, template.id) == ~w(photo caption)
  end

  test "a variable that takes the key of one that is taken out is saved", c do
    module = ProposalFixtures.module!(c.current_user, "Teaser", "-", vars: vars(~w(photo caption)))
    assert {:ok, _} = Content.update_module(module, %{vars: vars(~w(photo))}, c.current_user)
    assert keys(Module, module.id) == ~w(photo)
  end

  test "a paste of several modules brings them all", c do
    for name <- ~w(Teaser Banner), do: ProposalFixtures.module!(c.current_user, name, "-", vars: vars(~w(photo caption)))
    {:ok, modules} = Content.list_modules(%{preload: [:vars, :refs, :children]})
    encoded = modules |> Content.prepare_modules_for_export(c.current_user.id) |> Content.serialize_modules()

    {:ok, view, _html} = live(c.conn, "/admin/config/content/modules")
    view |> element("#module-import-form") |> render_change(%{"encoded_modules" => encoded})
    render_click(view, "import_modules")
    assert Repo.aggregate(Module, :count) == 4
  end

  for place <- [:module, :child, :table_template] do
    test "a paste with two in the #{place} brings nothing", c do
      pair = %{vars: for(key <- ~w(photo photo), do: %Var{type: :string, key: key, label: %{"en" => "Label"}})}
      none = %{vars: [], refs: []}
      name = %{"en" => "Pasted"}
      base = Map.merge(none, %{name: name, namespace: name, help_text: name, class: "c", code: "-", children: []})
      fine = struct(Module, base)

      pasted =
        case unquote(place) do
          :module -> struct(fine, pair)
          :child -> %{fine | children: [struct(%{fine | children: %Ecto.Association.NotLoaded{}}, pair)]}
          :table_template -> %{fine | table_template: struct(%TableTemplate{name: "People"}, pair)}
        end

      {:ok, view, _html} = live(c.conn, "/admin/config/content/modules")
      encoded = Content.serialize_modules([fine, pasted])
      view |> element("#module-import-form") |> render_change(%{"encoded_modules" => encoded})
      render_click(view, "import_modules")
      assert_receive %Broadcast{event: "toast", payload: %{payload: @message}}
      assert Repo.aggregate(Module, :count) == 0
      assert {:error, @message} = Content.import_module_with_children(pasted)
    end
  end
end
