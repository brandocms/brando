defmodule BrandoAdmin.GlobalSetRecoveryTest do
  # An editor's unsaved values in a global set after a reconnect: LiveView
  # mounts the Globals screen again and replays the form's `phx-change` with
  # what the browser holds. The form shows those values, and a save writes
  # them.
  # Not async: saving the set refreshes the globals cache, which is the node's
  use Brando.LiveCase, async: false

  alias Brando.Sites.GlobalSet

  setup %{current_user: user} do
    preserve_cache(:globals)
    image = Factory.insert(:image)

    {:ok, set} =
      Brando.Sites.create_global_set(
        %{
          label: "Settings",
          key: "settings",
          language: "en",
          vars: [
            %{key: "tagline", label: "Tagline", type: :string, value: "Hello", creator_id: user.id},
            %{key: "intro", label: "Intro", type: :text, value: "Saved intro", creator_id: user.id},
            %{key: "body", label: "Body", type: :rich_text, value: "<p>Saved</p>", creator_id: user.id},
            %{key: "open", label: "Open", type: :boolean, value_boolean: false, creator_id: user.id},
            %{key: "accent", label: "Accent", type: :color, value: "#000000", creator_id: user.id},
            %{
              key: "size",
              label: "Size",
              type: :select,
              value: "small",
              options: [%{label: "Small", value: "small"}, %{label: "Large", value: "large"}],
              creator_id: user.id
            },
            %{key: "opens_on", label: "Opens on", type: :date, value: "2026-01-01", creator_id: user.id},
            %{key: "starts_at", label: "Starts at", type: :datetime, value: "2026-01-01T10:00:00Z", creator_id: user.id},
            %{key: "hero", label: "Hero", type: :image, creator_id: user.id}
          ]
        },
        user
      )

    %{set: Repo.preload(set, :vars), image: image}
  end

  defp open_globals(conn) do
    {:ok, view, _html} = live(conn, "/admin/globals")
    render_async(view)
    view
  end

  defp form_id(set), do: "#global-set-form-#{set.id}"

  # The browser's form, as a reconnect replays it: every var's value, with
  # the editor's typing in it
  defp typed(set, image) do
    typed = %{
      "tagline" => %{"value" => "Typed tagline"},
      "intro" => %{"value" => "Typed intro"},
      "body" => %{"value" => "<p>Typed body</p>"},
      "open" => %{"value_boolean" => "true"},
      "accent" => %{"value" => "#ff0000"},
      "size" => %{"value" => "large"},
      "opens_on" => %{"value" => "2026-12-24"},
      "starts_at" => %{"value" => "2026-12-24T18:30:00Z"},
      "hero" => %{"image_id" => to_string(image.id)}
    }

    vars =
      set.vars
      |> Enum.sort_by(& &1.sequence)
      |> Enum.with_index()
      |> Map.new(fn {var, index} -> {to_string(index), Map.put(typed[var.key], "id", to_string(var.id))} end)

    %{"global_set" => %{"id" => to_string(set.id), "vars" => vars}}
  end

  defp input(view, set, key, field) do
    index = set.vars |> Enum.sort_by(& &1.sequence) |> Enum.find_index(&(&1.key == key))
    name = "global_set[vars][#{index}][#{field}]"

    view
    |> element(form_id(set))
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(~s|[name="#{name}"]|)
    |> Floki.raw_html()
  end

  # A date picker's input is the browser's own (`phx-update="ignore"`): its
  # hook takes the value the server renders from the wrapper's `data-value`
  defp picker_value(view, set, key, picker) do
    index = set.vars |> Enum.sort_by(& &1.sequence) |> Enum.find_index(&(&1.key == key))

    view
    |> element("[id$='_vars_#{index}_value-#{picker}']")
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.attribute("data-value")
    |> List.first()
  end

  defp render_var_ids(view, set) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.find("#{form_id(set)} [data-phx-component]")
    |> Enum.flat_map(&Floki.attribute(&1, "id"))
  end

  test "a reconnect shows the typed values and a save writes them", %{conn: conn, set: set, image: image} do
    before = open_globals(conn)
    ids = render_var_ids(before, set)

    # The reconnect: a fresh mount, then the form's replayed `phx-change`
    view = open_globals(conn)
    view |> form(form_id(set)) |> render_change(typed(set, image))

    assert input(view, set, "tagline", "value") =~ ~s(value="Typed tagline")
    assert input(view, set, "intro", "value") =~ "Typed intro"
    assert input(view, set, "body", "value") =~ "Typed body"
    assert input(view, set, "open", "value_boolean") =~ "checked"
    assert input(view, set, "accent", "value") =~ ~s(value="#ff0000")
    assert input(view, set, "size", "value") =~ ~s(value="large")
    assert picker_value(view, set, "opens_on", "datepicker") =~ "2026-12-24"
    assert picker_value(view, set, "starts_at", "datetimepicker") =~ "2026-12-24T18:30:00"
    assert input(view, set, "hero", "image_id") =~ ~s(value="#{image.id}")

    # The variables are the same components, once each
    assert render_var_ids(view, set) == ids

    # The save sends what the form shows. The date pickers' inputs are the
    # browser's, which holds the picked values; the test's copy of the page
    # keeps them as first rendered.
    %{"global_set" => %{"vars" => vars}} = typed(set, image)
    pickers = Map.filter(vars, fn {_index, row} -> row["value"] in ["2026-12-24", "2026-12-24T18:30:00Z"] end)
    view |> form(form_id(set)) |> render_submit(%{"global_set" => %{"vars" => pickers}})

    saved = GlobalSet |> Repo.get!(set.id) |> Repo.preload(:vars) |> Map.fetch!(:vars) |> Map.new(&{&1.key, &1})
    assert saved["tagline"].value == "Typed tagline"
    assert saved["intro"].value == "Typed intro"
    assert saved["body"].value =~ "Typed body"
    assert saved["open"].value_boolean == true
    assert saved["accent"].value == "#ff0000"
    assert saved["size"].value == "large"
    assert saved["opens_on"].value == "2026-12-24"
    assert saved["starts_at"].value =~ "2026-12-24T18:30:00"
    assert saved["hero"].image_id == image.id
  end

  describe "with two sets" do
    # Sorted by label, "About" comes before "Settings"
    setup %{current_user: user} do
      {:ok, about} =
        Brando.Sites.create_global_set(
          %{
            label: "About",
            key: "about",
            language: "en",
            vars: [%{key: "name", label: "Name", type: :string, value: "Acme", creator_id: user.id}]
          },
          user
        )

      %{about: about}
    end

    test "the second set's typed values come back after a reconnect, and it stays open after a save",
         %{conn: conn, set: set, about: about, image: image} do
      view = open_globals(conn)
      assert has_element?(view, form_id(about))

      view |> element("#set-settings-en") |> render_click()
      assert_patch(view, "/admin/globals?set=settings")
      view |> form(form_id(set)) |> render_change(typed(set, image))

      # The reconnect: a fresh mount on the page's address, then the form's
      # replayed `phx-change`
      {:ok, view, _html} = live(conn, "/admin/globals?set=settings")
      render_async(view)
      view |> form(form_id(set)) |> render_change(typed(set, image))

      assert input(view, set, "tagline", "value") =~ ~s(value="Typed tagline")

      %{"global_set" => %{"vars" => vars}} = typed(set, image)
      pickers = Map.filter(vars, fn {_index, row} -> row["value"] in ["2026-12-24", "2026-12-24T18:30:00Z"] end)
      view |> form(form_id(set)) |> render_submit(%{"global_set" => %{"vars" => pickers}})

      saved = GlobalSet |> Repo.get!(set.id) |> Repo.preload(:vars) |> Map.fetch!(:vars) |> Map.new(&{&1.key, &1})
      assert saved["tagline"].value == "Typed tagline"

      assert has_element?(view, form_id(set))
      refute has_element?(view, form_id(about))
      assert has_element?(view, ~s(#set-settings-en[aria-pressed="true"]))
    end

    test "a set keeps its typed values through a switch to another set and back",
         %{conn: conn, set: set, about: about, image: image} do
      {:ok, view, _html} = live(conn, "/admin/globals?set=settings")
      render_async(view)
      view |> form(form_id(set)) |> render_change(typed(set, image))

      view |> element("#set-about-en") |> render_click()
      assert_patch(view, "/admin/globals?set=about")
      assert has_element?(view, form_id(about))

      view |> element("#set-settings-en") |> render_click()
      assert_patch(view, "/admin/globals?set=settings")

      assert input(view, set, "tagline", "value") =~ ~s(value="Typed tagline")
    end

    test "a key that names no set opens the first", %{conn: conn, set: set, about: about} do
      {:ok, view, _html} = live(conn, "/admin/globals?set=gone")
      render_async(view)

      assert has_element?(view, form_id(about))
      refute has_element?(view, form_id(set))
    end
  end
end
