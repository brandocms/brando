defmodule BrandoAdmin.FileDrawerSyncTest do
  # A file uploaded to a field and saved in its drawer reaches the other
  # editors of the entry. The drawer's save once skipped
  # `ship_all_field_changes`: another editor never saw the file until a
  # reload, and their next save could put the old one back. The upload's
  # delivery ships the field too now, so this fails only when neither does.
  # This was a browser test in
  # e2e/playwright/tests/projects/file-field-sync.spec.js.
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1]

  alias BrandoAdmin.Components.Form

  setup %{current_user: me} do
    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})

    {:ok, article} =
      Brando.SyncTest.create_article(%{title: "Files", slug: "files", language: "en", status: "published"}, me)

    %{other_conn: log_in_user(Phoenix.ConnTest.build_conn(), other), path: "/admin/articles/update/#{article.id}/media"}
  end

  defp send_update(pid, module, message) do
    Phoenix.LiveView.send_update(pid, module, message)
    _ = :sys.get_state(pid)
  end

  defp shown(view, field), do: view |> render() |> form_params("#article_form_form") |> get_in(["article", field])

  test "a file saved in its drawer reaches the other editor without a reload", c do
    {a, _html} = live_form(c.conn, c.path, "article_form")
    {b, _html} = live_form(c.other_conn, c.path, "article_form")
    pdf = Repo.insert!(%Brando.Files.File{filename: "guide.pdf", filesize: 1, config_target: "default"})

    # A uploads a file to the field, and closes its drawer: the drawer's
    # form is submitted
    send_update(a.pid, Form,
      id: "article_form",
      event: "entry_field_upload_complete",
      asset_type: :file,
      field: :pdf,
      path: [],
      asset: pdf
    )

    send_update(a.pid, Form,
      id: "article_form",
      action: :update_edit_file,
      edit_file: %{id: pdf.id, path: [], field: :pdf, relation_field: nil, file: pdf}
    )

    a |> element("#file-drawer-form") |> render_submit(%{"file" => %{"title" => "Guide"}})

    assert shown(a, "pdf_id") == to_string(pdf.id)
    await(fn -> shown(b, "pdf_id") == to_string(pdf.id) end)
  end
end
