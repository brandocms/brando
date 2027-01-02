defmodule BrandoAdmin.PaletteColorsTogetherTest do
  # Two editors in one palette. Its colors are stored without an id, so only
  # their place in the stored list, and what a save called them, tells one
  # from another.
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1]
  import Brando.Test.Support, only: [put_test_env: 2]
  import Brando.TransformerForms, only: [form_assigns: 2]
  import Ecto.Query, only: [where: 2]

  alias Brando.Content.Palette
  alias Brando.EditSession
  alias Brando.Test.FormRows

  @names ["Ink", "Paper", "Sea"]

  setup %{conn: conn, current_user: user} do
    put_test_env(:collaborative_text, false)
    colors = for name <- @names, do: %Palette.Color{name: name, key: String.downcase(name), hex_value: "#112233"}
    palette = Factory.insert(:palette, creator: user, status: :published, colors: colors)
    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    path = "/admin/config/content/palettes/update/#{palette.id}"
    {a, _} = live_form(conn, path, "palette_form")
    {b, _} = live_form(log_in_user(Phoenix.ConnTest.build_conn(), other), path, "palette_form")
    %{palette: palette, a: a, b: b, path: path, other: other}
  end

  defp target(view), do: with_target(view, cid_of(view, "#palette_form-el"))
  defp params(html) when is_binary(html), do: form_params(html, "#palette_form_form")
  defp params(view), do: view |> render() |> params()

  defp names(view), do: for(color <- FormRows.rows(params(view)["palette"], "colors"), do: color["name"])
  defp send_event(view, event), do: view |> target() |> render_hook("validate", with_operation(event, view))

  defp event(view, path, value, html \\ nil),
    do: send_event(view, FormRows.change(params(html || render(view)), ["palette" | path], value))

  defp rename(view, index, name, html \\ nil), do: event(view, ["colors", to_string(index), "name"], name, html)
  defp remove(view, index), do: send_event(view, FormRows.remove(params(view), ["palette", "colors"], index))
  defp move(view, order), do: send_event(view, FormRows.reorder(params(view), ["palette", "colors"], order))

  defp save(view) do
    view |> target() |> render_hook("save_redirect_target", %{})
    view |> element("#palette_form_form") |> render_submit(view |> params() |> with_operation(view))
  end

  # Something outside the admin writes the colors, and no form hears of it
  defp write_outside(palette, names) do
    colors = for name <- names, do: %Palette.Color{name: name, key: String.downcase(name), hex_value: "#abcdef"}
    Repo.update_all(where(Palette, id: ^palette.id), set: [colors: colors])
  end

  defp stored(palette), do: Enum.map(Repo.reload!(palette).colors, & &1.name)
  defp both(c, names), do: for(view <- [c.a, c.b], do: await(fn -> names(view) == names end))

  test "each change lands in its own color, from a page that is behind too", c do
    drawn = render(c.b)
    move(c.a, [2, 0, 1])
    rename(c.b, 1, "Paper by B", drawn)
    both(c, ["Sea", "Ink", "Paper by B"])
    remove(c.a, 1)
    both(c, ["Sea", "Paper by B"])
    save(c.b)
    assert stored(c.palette) == ["Sea", "Paper by B"]
  end

  # A save gives the list other stored rows, so its colors other places
  test "a color stays the one it was through a colleague's saves", c do
    drawn = render(c.b)
    remove(c.a, 0)
    rename(c.a, 0, "Paper by A")
    save(c.a)
    assert stored(c.palette) == ["Paper by A", "Sea"]
    rename(c.b, 2, "Sea by B", drawn)
    both(c, ["Paper by A", "Sea by B"])
    save(c.a)
    rename(c.b, 1, "Sea by B, again")
    both(c, ["Paper by A", "Sea by B, again"])
    save(c.b)
    assert stored(c.palette) == ["Paper by A", "Sea by B, again"]
    {reopened, _} = live_form(c.conn, c.path, "palette_form")
    assert names(reopened) == ["Paper by A", "Sea by B, again"]
  end

  # Another one's save puts its stamp in the form, over the one from this editor's own
  test "the last editor is the one who saved last, also when they take turns", c do
    for {view, %{id: id}, name} <- [
          {c.a, c.current_user, "First"},
          {c.b, c.other, "Second"},
          {c.a, c.current_user, "Third"}
        ] do
      rename(view, 0, name)
      both(c, [name, "Paper", "Sea"])
      save(view)
      assert %{updated_by_id: ^id} = Repo.reload!(c.palette)
      await(fn -> Enum.all?([c.a, c.b], &(form_assigns(&1, "palette_form").entry.updated_by_id == id)) end)
    end
  end

  test "of two colors that hold the same, the one that is removed goes", c do
    rename(c.a, 1, "Ink")
    event(c.a, ["colors", "1", "key"], "ink")
    both(c, ["Ink", "Ink", "Sea"])
    event(c.b, ["colors", "1", "hex_value"], "#445566")
    remove(c.a, 0)
    both(c, ["Ink", "Sea"])
    save(c.a)
    assert [%{name: "Ink", hex_value: "#445566"}, %{name: "Sea"}] = Repo.reload!(c.palette).colors
  end

  # Every color holds what it did, though one of them is another
  test "a color removed and added again as it was is saved", c do
    remove(c.a, 2)
    both(c, ["Ink", "Paper"])
    c.a |> element("#palette_colors-table .add-entry-button") |> render_click()

    for {name, value} <- [{"name", "Sea"}, {"key", "sea"}, {"hex_value", "#112233"}],
        do: event(c.a, ["colors", "2", name], value)

    both(c, @names)
    save(c.a)
    assert stored(c.palette) == @names
    operations = c.palette |> EditSession.ref_for() |> EditSession.whereis() |> EditSession.text(:operations)
    assert for({key, %{pending?: true}} <- operations, do: key) == []
  end

  # It says nothing of what the form showed, and a color has no id to tell it by
  for {how, change} <- [
        changeset: quote(do: &Ecto.Changeset.change(&1, name: "Paper by A")),
        struct: quote(do: &%{&1 | name: "Paper by A"})
      ] do
    test "a color a component of the site's own changed on its copy of the palette is that color, as a #{how}", c do
      rename(c.b, 0, "Ink by B")
      c.b |> element("#palette_colors-table .add-entry-button") |> render_click()

      for {name, value} <- [name: "New by B", key: "new-b", hex_value: "#112233"],
          do: event(c.b, ["colors", "3", to_string(name)], value)

      both(c, ["Ink by B", "Paper", "Sea", "New by B"])

      colors = List.update_at(c.palette.colors, 1, unquote(change))
      hand_back(c.a, c.palette |> Ecto.Changeset.change() |> Ecto.Changeset.put_embed(:colors, colors))
      both(c, ["Ink by B", "Paper by A", "Sea", "New by B"])

      # One of its own, and none of the others again
      new = %Palette.Color{name: "New by A", key: "new", hex_value: "#112233"}
      hand_back(c.a, c.palette |> Ecto.Changeset.change() |> Ecto.Changeset.put_embed(:colors, colors ++ [new]))
      await(fn -> length(names(c.b)) == 5 end)
      assert Enum.sort(names(c.b)) == ["Ink by B", "New by A", "New by B", "Paper by A", "Sea"]
      save(c.b)
      assert Enum.sort(stored(c.palette)) == ["Ink by B", "New by A", "New by B", "Paper by A", "Sea"]
    end
  end

  defp hand_back(view, changeset) do
    Phoenix.LiveView.send_update(view.pid, BrandoAdmin.Components.Form,
      id: "palette_form",
      action: :update_changeset,
      changeset: changeset
    )
  end

  # Nothing tells which of the colors written elsewhere is which of these
  test "colors written outside the forms are other colors", c do
    rename(c.b, 1, "Paper by B")
    await(fn -> Enum.at(names(c.a), 1) == "Paper by B" end)

    colors =
      for name <- ["Sand", "Clay"], do: %Palette.Color{name: name, key: String.downcase(name), hex_value: "#abcdef"}

    c.palette |> Repo.reload!() |> Ecto.Changeset.change(colors: colors) |> Repo.update!() |> EditSession.sync_saved()
    both(c, ["Sand", "Clay"])
    assert c.b |> element("[data-testid=loose-rows]") |> render() =~ "Paper by B"
    save(c.b)
    assert stored(c.palette) == ["Sand", "Clay"]
  end

  # The version before this one drew the page, which says nothing of its colors
  for names <- [["Paper", "Sea"], ["Ink", "Clay", "Sea"]] do
    @tag names: names
    test "what a page from before the upgrade has is kept as a copy, with #{length(names)} stored colors by now", c do
      c.a |> element("#palette_colors-table .add-entry-button") |> render_click()
      rename(c.a, 1, "Paper by A")
      rename(c.a, 3, "New")
      page = c.a |> params() |> Map.drop(["_rows_rev", "__entry_draft"]) |> Map.put("_target", ["image_editor_upload"])
      # A stored color had no key in it
      nameless = fn {index, color} ->
        {index, if(color["_key"] =~ "new-at-", do: Map.delete(color, "_key"), else: color)}
      end

      page = update_in(page["palette"]["colors"], &Map.new(&1, nameless))
      for view <- [c.a, c.b], do: kill_live(view)
      if pid = EditSession.whereis(EditSession.ref_for(c.palette)), do: Process.exit(pid, :kill)
      Repo.delete_all(Brando.Drafts.RecoveryDraft)
      write_outside(c.palette, c.names)

      # Its script sends the form when it is back, and is answered that it is kept
      {a, _} = live_form(c.conn, c.path, "palette_form")
      a |> target() |> render_hook("recover_form", page)
      assert names(a) == c.names
      main = Plug.Conn.Query.encode(page)
      a |> target() |> render_hook("draft_capture", %{"main" => main, "generation" => 1, "request_id" => 1})
      assert_push_event(a, "b:draft-saved", %{generation: 1, request_id: 1})

      a |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
      a |> element("button[phx-click=draft_restore]") |> render_click()
      settle(a)
      assert names(a) == ["Ink", "Paper by A", "Sea", "New"]
    end
  end

  test "a save of something else leaves the colors as they are stored", c do
    rename(c.a, 1, "Paper by A")
    save(c.a)
    assert stored(c.palette) == ["Ink", "Paper by A", "Sea"]
    write_outside(c.palette, ["Sand", "Clay"])
    event(c.a, ["instructions"], "Written by A")
    save(c.a)
    assert %{instructions: "Written by A"} = Repo.reload!(c.palette)
    assert stored(c.palette) == ["Sand", "Clay"]
  end

  test "nothing of a color is unsaved once it is saved", c do
    rename(c.a, 1, "Paper by A")
    save(c.a)
    assert stored(c.palette) == ["Ink", "Paper by A", "Sea"]
    operations = c.palette |> EditSession.ref_for() |> EditSession.whereis() |> EditSession.text(:operations)
    assert for({key, %{pending?: true}} <- operations, do: key) == []
  end
end
