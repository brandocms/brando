defmodule BrandoAdmin.DraftRecoveryLiveTest do
  # The recovery copy panel on the page form: the notice, the copy table,
  # discarding, restoring, a failed restore, starting fresh, module changes,
  # and what a save does to the copies. These were browser tests in
  # e2e/playwright/tests/pages/drafts.spec.js and draft-media.spec.js. The
  # panel is server-rendered; copies are made here the way the form's hook
  # makes them, by sending `draft_capture`. Capturing as you type, clipboard,
  # downloads and reload recovery stay in those specs.
  use Brando.LiveCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Brando.Drafts
  alias Brando.Drafts.Modules
  alias Brando.Pages.Page
  alias BrandoAdmin.Components.Form.Drafts, as: FormDrafts

  @create "/admin/pages/create"

  defp identity(user, entry_id \\ nil), do: Drafts.identity(Page, entry_id, user.id)

  # The form component; the hook pushes its events there.
  defp form_cid(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.find("[data-phx-component]")
    |> Enum.filter(&(Floki.find(&1, "#page_form-el") != []))
    |> Enum.min_by(&(&1 |> Floki.raw_html() |> byte_size()))
    |> Floki.attribute("data-phx-component")
    |> hd()
    |> String.to_integer()
  end

  defp form_event(view, event, params), do: view |> with_target(form_cid(view)) |> render_click(event, params)

  # Types into the main fields, then captures as the hook does.
  defp capture(view, fields) do
    view |> form("#page_form_form", %{"page" => fields}) |> render_change()
    capture_form(view, view |> render() |> form_params("#page_form_form"))
  end

  # Captures `params` as the hook would send the form
  defp capture_form(view, params) do
    main = Plug.Conn.Query.encode(params)

    view
    |> with_target(form_cid(view))
    |> render_hook("draft_capture", %{"main" => main, "blocks" => %{}, "generation" => 1, "request_id" => 1})

    assert_push_event(view, "b:draft-saved", %{id: "page_form", generation: 1, request_id: 1}, 10_000)
    assert_status(view, "Recovery copy saved at")
  end

  # The first submit asks the browser for the blocks (`b:submit`), the second saves
  defp save(view) do
    view |> element("#page_form_form") |> render_submit(%{})
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit(%{})
  end

  # A reload: the open form is another tab of the editor's until it is gone
  defp reload(conn, view, path) do
    kill_live(view)
    mount(conn, path)
  end

  defp restore(view) do
    view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
    view |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
    refute has_element?(view, "[data-testid=draft-panel]")
  end

  # Every copy of the user's, settled or not
  defp copy_rows(user), do: Repo.all(from d in Drafts.EntryDraft, where: d.owner_id == ^user.id)

  defp assert_status(view, text) do
    assert view |> element("[data-testid=draft-status]") |> render() =~ text
  end

  defp mount(conn, path \\ @create) do
    {view, _html} = live_form(conn, path)
    view
  end

  defp open_panel(view) do
    view |> element(".draft-save-history") |> render_click()
    assert has_element?(view, "[data-testid=draft-panel]")
  end

  defp rows(view), do: view |> render() |> Floki.parse_document!() |> Floki.find(".draft-copy-table tbody tr")

  defp times(view),
    do: view |> render() |> Floki.parse_document!() |> Floki.find(".draft-copy-table time") |> Floki.attribute("datetime")

  defp select_copy(view, title) do
    view |> element("[data-testid=draft-panel] .draft-copy-table button", title) |> render_click()
  end

  defp title_value(view) do
    view |> render() |> Floki.parse_document!() |> Floki.find("#page_title") |> Floki.attribute("value")
  end

  # A copy captured from the form, and ten older ones from other sessions,
  # "Autumn campaign 1" to "10", a minute apart
  defp eleven_copies(conn, user) do
    view = mount(conn)
    capture(view, %{"title" => "Autumn campaign", "uri" => "autumn-campaign"})
    [copy] = Drafts.list(identity(user))

    for index <- 1..10 do
      payload = put_in(copy.payload, ["main", "title"], "Autumn campaign #{index}")

      {:ok, older} =
        Drafts.write(identity(user), Ecto.UUID.generate(), 1, payload, copy.base_fingerprint, copy.schema_version)

      older |> Ecto.Changeset.change(updated_at: DateTime.add(copy.updated_at, -index * 60, :second)) |> Repo.update!()
    end
  end

  test "identical copies are one choice, and discarding it leaves nothing to recover", %{conn: conn, current_user: user} do
    view = mount(conn)
    capture(view, %{"title" => "Autumn campaign", "uri" => "autumn-campaign"})

    # Three more copies with the same content, from other sessions
    [copy] = Drafts.list(identity(user))

    for _ <- 1..3 do
      {:ok, _} =
        Drafts.write(identity(user), Ecto.UUID.generate(), 1, copy.payload, copy.base_fingerprint, copy.schema_version)
    end

    view = mount(conn)
    assert has_element?(view, "[data-testid=draft-notice]")
    assert title_value(view) in [[], [""]]
    view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
    assert length(rows(view)) == 1

    view |> element("[data-testid=draft-panel] button[phx-click=draft_discard]") |> render_click()
    refute has_element?(view, "[data-testid=draft-panel]")

    view = mount(conn)
    refute has_element?(view, "[data-testid=draft-notice]")
    refute has_element?(view, ".draft-save-history")
  end

  test "closing and reopening the copies keeps their capture times and order", %{conn: conn, current_user: user} do
    eleven_copies(conn, user)

    view = mount(conn)
    open_panel(view)
    before = times(view)
    assert length(Enum.uniq(before)) == 11

    view |> element("[data-testid=draft-panel] button[phx-click=draft_dismiss]") |> render_click()
    open_panel(view)
    assert times(view) == before

    view = mount(conn)
    open_panel(view)
    assert times(view) == before
  end

  test "a failed restore is remembered, and starting fresh leaves both copies to choose from",
       %{conn: conn, current_user: user} do
    view = mount(conn)
    capture(view, %{"title" => "Autumn campaign", "uri" => "autumn-campaign"})
    [copy] = Drafts.list(identity(user))
    copy |> Ecto.Changeset.change(format_version: 999) |> Repo.update!()

    view = mount(conn)
    open_panel(view)
    select_copy(view, "Autumn campaign")
    form_event(view, "draft_restore", %{"id" => copy.id})
    assert view |> element("[data-testid=draft-panel] [role=alert]") |> render() =~ "unsupported format"
    refute has_element?(view, "button[phx-click=draft_restore_compatible]")

    # Even for an unsupported format, the download carries the original JSON
    # and the browser fills the inspector from that one copy.
    panel = view |> element("[data-testid=draft-panel]") |> render() |> Floki.parse_fragment!()
    assert ["data:application/json;base64," <> encoded] = Floki.attribute(panel, "a[download]", "href")
    assert Base.decode64!(encoded) == Jason.encode!(copy.payload, pretty: true)
    assert [{"pre", _, []}] = Floki.find(panel, ".draft-raw-content pre")

    # Tried once, it does not ask again
    view = mount(conn)
    refute has_element?(view, "[data-testid=draft-panel]")
    refute has_element?(view, "[data-testid=draft-notice]")

    open_panel(view)
    # Starting fresh opens a blank form
    view |> element("[data-testid=draft-panel] button[phx-click=draft_clean]", "Start fresh") |> render_click()
    assert_redirect(view, @create)
    view = mount(conn)
    assert title_value(view) in [[], [""]]
    refute has_element?(view, ".entry-block")
    refute has_element?(view, "[data-testid=draft-notice]")

    capture(view, %{"title" => "A fresh start"})
    view = mount(conn)
    open_panel(view)
    assert has_element?(view, "[data-testid=draft-panel] button", "Autumn campaign")
    assert has_element?(view, "[data-testid=draft-panel] button", "A fresh start")
  end

  # Settling the copies passed over (9dcc29c13): restoring one decides about
  # every copy on offer, as "Continue without restoring" does
  test "restoring a copy settles the ones passed over instead of renewing the notice",
       %{conn: conn, current_user: user} do
    eleven_copies(conn, user)

    view = mount(conn)
    view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
    assert length(rows(view)) == 11
    select_copy(view, "Autumn campaign 3")
    view |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
    assert title_value(view) == ["Autumn campaign 3"]
    refute has_element?(view, "[data-testid=draft-panel]")
    refute has_element?(view, "[data-testid=draft-notice]")

    # They stay listed behind the history button
    open_panel(view)
    assert length(rows(view)) == 11

    view = mount(conn)
    refute has_element?(view, "[data-testid=draft-notice]")
  end

  test "changed modules require review, and a save of the rest keeps the block content",
       %{conn: conn, current_user: user} do
    {:ok, module} =
      Brando.Content.create_module(
        Factory.params_for(:module, vars: [%{key: "heading", label: "Heading", type: :string, value: "Default"}]),
        user
      )

    view = mount(conn)
    capture(view, %{"title" => "Autumn campaign", "uri" => "autumn-campaign"})
    [copy] = Drafts.list(identity(user))

    blocks = %{
      "blocks" => [
        %{
          "block" => %{
            "type" => "module",
            "uid" => Brando.Utils.generate_uid(),
            "module_id" => module.id,
            "module_origin" => "local",
            "vars" => [%{"key" => "heading", "type" => "string", "value" => "A new season of ideas"}],
            "refs" => [],
            "children" => []
          }
        }
      ]
    }

    payload =
      copy.payload
      |> put_in(["main", "status"], "draft")
      |> Map.merge(%{"blocks" => blocks, "modules" => Modules.manifest(blocks)})

    {:ok, _} = Drafts.write(identity(user), copy.id, 2, payload, copy.base_fingerprint, copy.schema_version)
    {:ok, _} = Brando.Content.update_module(module, %{vars: []}, user)

    view = mount(conn)
    view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
    view |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
    assert has_element?(view, "[data-testid=draft-panel] [role=alert]")
    assert view |> element(".draft-block-issue pre") |> render() =~ "A new season of ideas"

    view |> element("[data-testid=draft-panel] button[phx-click=draft_restore_compatible]") |> render_click()
    assert title_value(view) == ["Autumn campaign"]
    refute has_element?(view, ".entry-block")
    assert view |> element(".draft-block-issue pre") |> render() =~ "A new season of ideas"

    # The copy left out of the save stays to recover
    save(view)
    {path, _flash} = assert_redirect(view, 5_000)
    assert path =~ "/admin/pages"
    page = Repo.get_by!(Page, uri: "autumn-campaign")
    view = mount(conn, "/admin/pages/update/#{page.id}")
    open_panel(view)
    assert view |> element(".draft-content-preview") |> render() =~ "A new season of ideas"
  end

  @tag :capture_log
  test "a rejected save keeps the whole copy, and offers it again", %{conn: conn, current_user: user} do
    view = mount(conn)
    capture(view, %{"title" => "Work surviving a rejected save", "uri" => "", "status" => "published"})

    save(view)
    assert has_element?(view, ".field-errors .field-error")
    refute Repo.get_by(Page, title: "Work surviving a rejected save")

    assert [copy] = copy_rows(user)
    assert copy.payload["main"]["title"] == "Work surviving a rejected save"
    refute copy.resolved_at

    view = mount(conn)
    assert has_element?(view, "[data-testid=draft-notice]")
  end

  # The save settles copies of the content saved before it (c137773a2), also
  # ones the form never saw: these are written after it opened, as an older
  # tab of the editor's would have
  test "a save retires the copies that match the content saved before it", %{conn: conn, current_user: user} do
    page = Factory.insert(:page, creator: user, title: "Previous saved content", uri: "previous-saved-content")
    path = "/admin/pages/update/#{page.id}"
    view = mount(conn, path)

    {:ok, entry} = Brando.Blueprint.EntryQuery.get(Page, page.id)
    socket = %Phoenix.LiveView.Socket{assigns: %{schema: Page, form_blueprint: Page.__form__(:default)}}
    blocks = %{"blocks" => Brando.Drafts.Params.snapshot(entry.entry_blocks)}

    payload = %{
      "main" => FormDrafts.main_params(socket, Page.changeset(entry, %{}, user)),
      "blocks" => blocks,
      "transformers" => %{},
      "modules" => Modules.manifest(blocks)
    }

    version = Brando.Blueprint.Snapshot.get_current_version(Page)

    for _ <- 1..3 do
      {:ok, _} =
        Drafts.write(identity(user, page.id), Ecto.UUID.generate(), 1, payload, Drafts.fingerprint(entry), version)
    end

    assert length(Drafts.list(identity(user, page.id))) == 3

    view |> form("#page_form_form", %{"page" => %{"title" => "New saved content"}}) |> render_change()
    save(view)
    assert_redirect(view, 5_000)

    assert Repo.get!(Page, page.id).title == "New saved content"
    assert Drafts.list(identity(user, page.id)) == []
    assert Enum.all?(copy_rows(user), & &1.resolved_at)

    view = mount(conn, path)
    refute has_element?(view, "[data-testid=draft-notice]")
    refute has_element?(view, ".draft-save-history")
  end

  test "entry-level image, file and video variables recover and are saved", %{conn: conn, current_user: user} do
    page = Factory.insert(:page, creator: user, title: "Media variables", uri: "media-variables")

    for {type, sequence} <- Enum.with_index([:image, :file, :video]) do
      Repo.insert!(%Brando.Content.Var{
        page_id: page.id,
        type: type,
        key: "recovery_#{type}",
        label: %{"en" => "Recovery #{type}"},
        sequence: sequence
      })
    end

    image = Factory.insert(:image, creator: user, status: :processed)
    file = Repo.insert!(%Brando.Files.File{filename: "guide.pdf", filesize: 1, config_target: "default"})
    video = Factory.insert(:video)
    picked = %{"0" => {"image_id", image.id}, "1" => {"file_id", file.id}, "2" => {"video_id", video.id}}

    counts =
      for schema <- [Brando.Images.Image, Brando.Files.File, Brando.Videos.Video], do: Repo.aggregate(schema, :count)

    path = "/admin/pages/update/#{page.id}"
    view = mount(conn, path)

    # As the browser serializes the form once each variable holds its asset
    params =
      Enum.reduce(picked, form_params(render(view), "#page_form_form"), fn {index, {field, id}}, params ->
        put_in(params, ["page", "vars", index, field], to_string(id))
      end)

    capture_form(view, params)
    view = reload(conn, view, path)
    restore(view)

    vars = view |> render() |> form_params("#page_form_form") |> get_in(["page", "vars"])
    for {index, {field, id}} <- picked, do: assert(vars[index][field] == to_string(id))

    save(view)
    assert_redirect(view, 5_000)

    saved =
      Repo.all(from v in Brando.Content.Var, where: v.page_id == ^page.id)
      |> Map.new(&{&1.key, {&1.image_id, &1.file_id, &1.video_id}})

    assert saved == %{
             "recovery_image" => {image.id, nil, nil},
             "recovery_file" => {nil, file.id, nil},
             "recovery_video" => {nil, nil, video.id}
           }

    assert counts ==
             for(
               schema <- [Brando.Images.Image, Brando.Files.File, Brando.Videos.Video],
               do: Repo.aggregate(schema, :count)
             )
  end
end
