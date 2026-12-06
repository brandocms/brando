defmodule E2eProject.SingleDatasourceTest do
  # A single-entry datasource block offers the selection picker, and keeps
  # one entry: choosing another replaces it, choosing it again clears it.
  # The site renders the chosen project. Picks from the E2E app's projects,
  # in a Liquid and a HEEx module. The remove button's own change event is
  # block-identifiers.spec.js's. Not async: the form's LiveView shares the
  # test's sandbox.
  use E2eProjectWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Brando.Pages.Page

  for {type, code} <- [
        liquid:
          ~s(<div class="single-project">{% for entry in entries %}{{ entry.title }}{% endfor %}</div>),
        heex:
          ~s(<div class="single-project"><span :for={entry <- @entries}>{entry.title}</span></div>)
      ] do
    test "a single datasource block chooses, replaces and clears one entry (#{type})", %{
      conn: conn
    } do
      {conn, user} = log_in_as(conn, role: :superuser)
      module = module!(unquote(type), unquote(code))
      uri = "single-picker-#{unquote(type)}"

      page =
        insert_entry(Page, %{title: "Single picker", uri: uri, template: "default.html"},
          user: user
        )

      {view, _html} = open_form(conn, page)
      uid = add_block(view, Page, module)
      assert selected(view, uid) == []

      open_picker(view, uid)
      choose(view, uid, "Test Project Alpha")
      assert selected(view, uid) == ["Test Project Alpha"]
      choose(view, uid, "Test Project Beta")
      assert selected(view, uid) == ["Test Project Beta"]
      assert pressed(view, uid) == ["Test Project Beta"]

      view = save_and_open(conn, view, page)
      assert selected(view, uid) == ["Test Project Beta"]
      assert rendered(uri) =~ "Test Project Beta"
      refute rendered(uri) =~ "Test Project Alpha"

      # Replaced, then chosen again before the save: the row it had is kept
      open_picker(view, uid)
      choose(view, uid, "Test Project Alpha")
      choose(view, uid, "Test Project Beta")

      view
      |> element(~s(#block-#{uid}-dropdown [phx-click="open_block_config"]))
      |> render_click()

      change(view, uid, ["entry_block", "block", "description"], "Chosen project")
      view |> element(~s(.btn--primary[phx-click*="close_block_config"])) |> render_click()
      assert selected(view, uid) == ["Test Project Beta"]

      view = save_and_open(conn, view, page)
      assert selected(view, uid) == ["Test Project Beta"]

      remove_selected(view, uid)
      assert selected(view, uid) == []
      view = save_and_open(conn, view, page)
      assert selected(view, uid) == []
      refute rendered(uri) =~ "Test Project Beta"

      open_picker(view, uid)
      choose(view, uid, "Test Project Gamma")
      choose(view, uid, "Test Project Gamma")
      assert selected(view, uid) == []
    end
  end

  defp module!(type, code) do
    module =
      Brando.Repo.insert!(%Brando.Content.Module{
        uid: Brando.Utils.generate_uid(),
        type: type,
        name: %{"en" => "One project"},
        namespace: %{"en" => "03 DATASOURCE"},
        class: "single-project-#{type}",
        code: code,
        datasource: true,
        datasource_module: "Elixir.E2eProject.Projects.Project",
        datasource_type: :single,
        datasource_query: "one_project"
      })

    # The picker caches the modules it offers for good, this one with them,
    # which the sandbox's rollback deletes
    Brando.Cache.Query.evict_schema(Brando.Content.Module)
    on_exit(fn -> Brando.Cache.Query.evict_schema(Brando.Content.Module) end)
    module
  end

  defp open_picker(view, uid),
    do: view |> element(~s(#block-#{uid}-selected-identifiers .select-button)) |> render_click()

  defp choose(view, uid, title),
    do:
      view
      |> element(~s(#select-entries-#{uid} button.identifier[data-label="#{title}"]))
      |> render_click()

  defp selected(view, uid),
    do: labels(view, "#block-#{uid}-selected-identifiers .selected-entries .identifier")

  defp pressed(view, uid),
    do: labels(view, ~s(#select-entries-#{uid} .identifier[aria-pressed="true"]))

  defp labels(view, selector),
    do:
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query(selector)
      |> LazyHTML.attribute("data-label")

  # A change to one field of the block's form, as the browser sends it
  defp change(view, uid, path, value) do
    change = path |> Enum.reverse() |> Enum.reduce(value, &%{&1 => &2})
    view |> form("#entry_block_form-#{uid}", change) |> render_change(%{"_target" => path})
  end

  # The selected entry's remove button posts the block's form with its own
  # name and value, as its `JS.dispatch("change")` does
  defp remove_selected(view, uid) do
    button =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query(
        ~s(#block-#{uid}-selected-identifiers button[name$="[drop_block_identifier_ids][]"])
      )

    [name] = LazyHTML.attribute(button, "name")
    [value] = LazyHTML.attribute(button, "value")
    path = name |> String.trim_trailing("[]") |> Plug.Conn.Query.decode() |> key_path()
    change = path |> Enum.reverse() |> Enum.reduce(["", value], &%{&1 => &2})
    view |> form("#entry_block_form-#{uid}") |> render_change(Map.put(change, "_target", path))
  end

  defp key_path(map) when is_map(map) and map_size(map) == 1,
    do: map |> Enum.at(0) |> then(fn {k, v} -> [k | key_path(v)] end)

  defp key_path(_), do: []

  defp save_and_open(conn, view, page) do
    assert {:ok, _path} = save_form(view, Page)
    {view, _html} = open_form(conn, page)
    view
  end

  defp rendered(uri), do: build_conn() |> get("/#{uri}") |> html_response(200)
end
