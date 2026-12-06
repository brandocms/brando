defmodule E2eProject.MarkdownSourceTest do
  # A Markdown source placement shows the version an editor approved, until
  # they approve another (review) or for as long as the repository pushes
  # (follow). A signed push imports a version without saving the open form
  # or approving it. The source and its versions come from the E2E app's
  # provider (`E2E.MarkdownProvider`); the hidden version input's recovery
  # after a reconnect is markdown-source.spec.js's. Not async: it sets the
  # application's Markdown connection, and the form's LiveView shares the
  # test's sandbox.
  use E2eProjectWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Brando.Pages.Page

  @secret "e2e-markdown-webhook-secret-do-not-use-in-production"
  @data ["entry_block", "block", "refs", "0", "data", "data"]

  setup do
    for key <- [:markdown_sources, :markdown_sources_provider] do
      previous = Application.fetch_env(:brando, key)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:brando, key, value)
          :error -> Application.delete_env(:brando, key)
        end
      end)
    end

    Application.put_env(:brando, :markdown_sources,
      github_hook_ranges: [],
      connections: %{
        "e2e-docs" => %{
          repository: "brando-e2e/docs",
          repository_id: 2582,
          secret: @secret,
          destinations: [nil]
        }
      }
    )

    Application.put_env(:brando, :markdown_sources_provider, E2E.MarkdownProvider)
    :ok
  end

  test "an approved version is shown until another is approved, then the repository is followed",
       %{conn: conn} do
    {conn, user} = log_in_as(conn, role: :superuser)
    E2E.MarkdownProvider.setup(user)
    # Its module goes into the picker's cache, and the sandbox's rollback
    # deletes it
    on_exit(fn -> Brando.Cache.Query.evict_schema(Brando.Content.Module) end)
    [source] = Brando.MarkdownSources.list_sources()
    module = E2eProject.Repo.get_by!(Brando.Content.Module, class: "repository-document")

    {:ok, sources, _html} = live(conn, "/admin/config/markdown-sources")
    assert has_element?(sources, "#markdown-source-#{source.id}", "Installation guide")

    page =
      insert_entry(
        Page,
        %{
          title: "Connected documentation",
          uri: "connected-documentation",
          template: "default.html"
        },
        user: user
      )

    {view, _html} = open_form(conn, page)
    uid = add_block(view, Page, module)

    change(view, uid, @data ++ ["source_id"], to_string(source.id))
    assert selected_policy(view, uid) == "review"

    first = version(source, "a")
    preview(view, uid, first)
    assert preview_text(view, uid) =~ "First guide"
    accept(view, uid)
    assert version_id(view, uid) == to_string(first.id)

    view = save_and_open(conn, view, page)
    assert selected_policy(view, uid) == "review"
    assert active_commit(view, uid) == "aaaaaaaaaaaa"
    assert rendered() =~ "First guide"

    # An import neither saves the open form nor approves what it brings
    fill_form(view, Page, title: "Unsaved local title")
    push("b")
    refresh(view, uid)
    assert active_commit(view, uid) == "aaaaaaaaaaaa"
    assert title(view) == "Unsaved local title"
    assert E2eProject.Repo.get!(Page, page.id).title == "Connected documentation"
    assert rendered() =~ "First guide"

    # A newer import does not widen the approval of the version on display
    second = version(source, "b")
    preview(view, uid, second)
    assert preview_text(view, uid) =~ "Second guide"
    E2E.MarkdownProvider.advance(user, "c", "Third")
    push("c")
    refresh(view, uid)
    assert preview_text(view, uid) =~ "Second guide"
    accept(view, uid)
    assert version_id(view, uid) == to_string(second.id)
    assert title(view) == "Unsaved local title"

    view = save_and_open(conn, view, page)
    assert rendered() =~ "Second guide"

    change(view, uid, @data ++ ["policy"], "follow")
    assert active_commit(view, uid) == "cccccccccccc"
    view = save_and_open(conn, view, page)
    assert selected_policy(view, uid) == "follow"

    E2E.MarkdownProvider.advance(user, "d", "Fourth")
    push("d")
    assert rendered() =~ "Fourth guide"
    # The same delivery again changes nothing
    push("d")
    refresh(view, uid)
    assert active_commit(view, uid) == "dddddddddddd"
  end

  defp version(source, commit),
    do:
      source.id
      |> Brando.MarkdownSources.versions()
      |> Enum.find(&(&1.commit == String.duplicate(commit, 40)))

  defp editor(uid), do: "#block-#{uid} .markdown-source-editor"

  # A change to one field of the block's form, as the browser sends it
  defp change(view, uid, path, value) do
    change = path |> Enum.reverse() |> Enum.reduce(value, &%{&1 => &2})
    view |> form("#entry_block_form-#{uid}", change) |> render_change(%{"_target" => path})
  end

  defp preview(view, uid, version),
    do:
      view
      |> element(~s(#{editor(uid)} select[name="markdown_preview_version"]))
      |> render_change(%{"markdown_preview_version" => version.id})

  defp accept(view, uid),
    do: view |> element(~s(#{editor(uid)} [phx-click="accept_version"])) |> render_click()

  defp refresh(view, uid),
    do: view |> element(~s(#{editor(uid)} [phx-click="refresh_versions"])) |> render_click()

  defp preview_text(view, uid), do: text(view, "#{editor(uid)} .markdown-source-preview")

  # The third of the details: the commit shown
  defp active_commit(view, uid),
    do: text(view, "#{editor(uid)} .markdown-source-meta div:nth-child(3) dd")

  defp selected_policy(view, uid),
    do: attribute(view, ~s(#{editor(uid)} select[name$="[policy]"] option[selected]), "value")

  defp version_id(view, uid),
    do: attribute(view, ~s(#{editor(uid)} input[type=hidden][name$="[version_id]"]), "value")

  defp title(view), do: attribute(view, ~s(input[name="page[title]"]), "value")

  defp text(view, selector), do: view |> query(selector) |> LazyHTML.text() |> String.trim()

  defp attribute(view, selector, name),
    do: view |> query(selector) |> LazyHTML.attribute(name) |> List.first()

  defp query(view, selector),
    do: view |> render() |> LazyHTML.from_document() |> LazyHTML.query(selector)

  defp save_and_open(conn, view, page) do
    assert {:ok, _path} = save_form(view, Page)
    {view, _html} = open_form(conn, page)
    view
  end

  defp rendered, do: build_conn() |> get("/connected-documentation") |> html_response(200)

  # A signed GitHub push for `commit`, over https as outside the E2E server
  defp push(commit) do
    body =
      Jason.encode!(%{
        repository: %{id: 2582},
        ref: "refs/heads/main",
        after: String.duplicate(commit, 40),
        deleted: false
      })

    signature = :crypto.mac(:hmac, :sha256, @secret, body) |> Base.encode16(case: :lower)

    conn =
      Oban.Testing.with_testing_mode(:manual, fn ->
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> put_req_header("x-hub-signature-256", "sha256=" <> signature)
        |> put_req_header("x-github-event", "push")
        |> put_req_header("x-github-delivery", "markdown-unit-delivery-#{commit}")
        |> post("https://localhost/api/markdown-sources/webhooks/e2e-docs", body)
      end)

    assert conn.status == 202
    # The import it queued
    Oban.drain_queue(queue: :default, with_recursion: true)
  end
end
