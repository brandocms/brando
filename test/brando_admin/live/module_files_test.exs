defmodule BrandoAdmin.ModuleFilesTest do
  # Not async: applying definitions locks the block tables (`LOCK TABLE`) until the
  # test ends, which every test writing blocks would wait on
  use Brando.LiveCase, async: false
  alias Brando.Content.Definition.{Archive, Renames}
  alias Brando.Content.{Definitions, Module}
  alias Ecto.Changeset

  setup %{current_user: user} do
    source = File.read!("test/fixtures/definitions/hero.exs.txt")
    {:ok, binary} = Archive.pack(%{"hero.exs" => source})
    {:ok, archive} = Archive.read(binary)
    {:ok, plan} = Definitions.plan(archive.bundle, user)
    {:ok, _} = Definitions.apply(plan, user)
    %{module: Repo.get_by!(Module, uid: "hero-test")}
  end

  defp download(view, selector) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.find(selector)
    |> Floki.attribute("href")
    |> hd()
    |> String.replace_prefix("data:application/zip;base64,", "")
    |> Base.decode64!()
  end

  defp upload(view, binary) do
    input =
      file_input(view, "#module-files-import-form", :definition_zip, [
        %{name: "modules.zip", content: binary, type: "application/zip"}
      ])

    render_upload(input, "modules.zip")
    view |> form("#module-files-import-form", references: "") |> render_submit()
  end

  defp export(view) do
    view |> element("#module-files button[phx-click=export]") |> render_click()
    download(view, "#module-files-download")
  end

  defp edited(binary, class) do
    {:ok, archive} = Archive.read(binary)

    files =
      Map.new(archive.files, fn {name, body} ->
        if String.ends_with?(name, ".exs"),
          do: {name, String.replace(body, "class \"hero\"", "class \"#{class}\"")},
          else: {name, body}
      end)

    {:ok, binary} = Archive.pack(files)
    binary
  end

  test "admin export, preview, apply and updated ZIP form an identity-preserving round trip", c do
    {:ok, view, _} = live(c.conn, "/admin/config/content/modules")
    binary = export(view)
    html = upload(view, edited(binary, "from-admin-zip"))
    assert html =~ "Review import"
    assert html =~ "Nothing has been applied"
    assert html =~ "from-admin-zip"
    assert Repo.get!(Module, c.module.id).class == "hero"
    assert view |> element("#module-files-apply") |> render_click() =~ "Import complete"
    after_import = Repo.get!(Module, c.module.id)
    assert after_import.class == "from-admin-zip"
    assert after_import.version == c.module.version + 1

    updated = download(view, "#module-files-updated-download")
    assert {:ok, archive} = Archive.read(updated)
    assert {:ok, plan} = Definitions.plan(archive.bundle, c.current_user)
    assert [%{action: :noop}] = plan.items
    view |> element("#module-files button[phx-click=reset]") |> render_click()
    upload(view, updated)
    view |> element("#module-files-apply") |> render_click()
    assert Repo.get!(Module, c.module.id) == after_import
    assert Repo.aggregate(Module, :count) == 1
  end

  test "an import that removes a var blocks hold says so, and links to Resolve blocks", c do
    block =
      Repo.insert!(%Brando.Content.Block{
        uid: Brando.Utils.generate_uid(),
        type: :module,
        module_id: c.module.id,
        creator_id: c.current_user.id
      })

    Repo.insert!(%Brando.Content.Var{block_id: block.id, key: "theme", type: :select, label: %{"en" => "Theme"}})

    {:ok, view, _} = live(c.conn, "/admin/config/content/modules")
    {:ok, archive} = view |> export() |> Archive.read()

    files =
      Map.new(archive.files, fn {name, body} ->
        if String.ends_with?(name, ".exs") do
          without = Regex.replace(~r/\n  vars do\n.*?\n  end\n/s, body, "")
          assert without != body
          {name, String.replace(without, "class={@theme}", ~s(class="hero"))}
        else
          {name, body}
        end
      end)

    {:ok, binary} = Archive.pack(files)
    upload(view, binary)
    assert has_element?(view, "[data-testid=module-files-removal][data-uid=hero-test]")
    view |> element("#module-files-apply") |> render_click()

    assert has_element?(view, "#module-files-result [data-testid=module-files-removal][data-uid=hero-test]")

    assert has_element?(
             view,
             ~s(#module-files-result a[data-testid=module-files-resolve][href="/admin/config/content/modules/update/#{c.module.id}/stale-blocks"])
           )
  end

  test "an import whose rename is over the apply's limit says what it leaves, with the command", c do
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    blocks =
      for _ <- 1..(Renames.limit()[:blocks] + 1),
          do: %{
            uid: Brando.Utils.generate_uid(),
            type: :module,
            module_id: c.module.id,
            module_origin: :local,
            creator_id: c.current_user.id,
            inserted_at: now,
            updated_at: now
          }

    {_, inserted} = Repo.insert_all(Brando.Content.Block, blocks, returning: [:id])

    Repo.insert_all(
      Brando.Content.Var,
      for(
        %{id: id} <- inserted,
        do: %{block_id: id, key: "theme", type: :select, label: %{"en" => "Theme"}, inserted_at: now, updated_at: now}
      )
    )

    {:ok, view, _} = live(c.conn, "/admin/config/content/modules")
    {:ok, archive} = view |> export() |> Archive.read()

    files =
      Map.new(archive.files, fn {name, body} ->
        if String.ends_with?(name, ".exs") do
          renamed =
            String.replace(
              body,
              ~s(var "theme", "select" do\n),
              ~s(var "tone", "select" do\n      renamed_from "theme"\n)
            )

          assert renamed != body
          {name, String.replace(renamed, "class={@theme}", "class={@tone}")}
        else
          {name, body}
        end
      end)

    {:ok, binary} = Archive.pack(files)
    upload(view, binary)
    command = "mix brando.modules resolve --uid hero-test --user #{c.current_user.id} --map var:theme=tone --apply"
    assert view |> element("[data-testid=module-files-left][data-uid=hero-test]") |> render() =~ command

    view |> element("#module-files-apply") |> render_click()

    assert view |> element("#module-files-result [data-testid=module-files-left][data-uid=hero-test]") |> render() =~
             command
  end

  test "conflicts disable apply and stale previews cannot overwrite admin edits", c do
    {:ok, view, _} = live(c.conn, "/admin/config/content/modules")
    binary = edited(export(view), "desired")
    upload(view, binary)
    c.module |> Changeset.change(class: "concurrent") |> Repo.update!()
    assert view |> element("#module-files-apply") |> render_click() =~ "target changed"
    assert Repo.get!(Module, c.module.id).class == "concurrent"
    # The uploaded file is still there to preview again, now as a conflict
    view |> form("#module-files-import-form", references: "") |> render_submit()
    assert has_element?(view, ".module-files-counts", "Conflict: 1")
    assert has_element?(view, "#module-files-apply[disabled]")
    assert Repo.get!(Module, c.module.id).class == "concurrent"
  end

  test "a definition never imported from files here is imported only when replaced", c do
    Repo.delete_all(Brando.Content.DefinitionApply)
    c.module |> Changeset.change(class: "made-here") |> Repo.update!()
    source = File.read!("test/fixtures/definitions/hero.exs.txt")
    {:ok, binary} = Archive.pack(%{"hero.exs" => String.replace(source, ~s(class "hero"), ~s(class "from-zip"))})

    {:ok, view, _} = live(c.conn, "/admin/config/content/modules")
    upload(view, binary)
    assert has_element?(view, "#module-files-apply[disabled]")

    view |> element("[data-testid=module-files-replace]") |> render_click()
    refute has_element?(view, "#module-files-apply[disabled]")
    view |> element("#module-files-apply") |> render_click()
    assert Repo.get!(Module, c.module.id).class == "from-zip"
  end

  test "Replace is chosen again for each file", c do
    Repo.delete_all(Brando.Content.DefinitionApply)
    c.module |> Changeset.change(class: "made-here") |> Repo.update!()
    source = File.read!("test/fixtures/definitions/hero.exs.txt")
    {:ok, hero} = Archive.pack(%{"hero.exs" => String.replace(source, ~s(class "hero"), ~s(class "from-zip"))})

    {:ok, other} =
      Archive.pack(%{
        "other.exs" =>
          source |> String.replace("hero-test", "other-test") |> String.replace("Example.Hero", "Example.Other")
      })

    {:ok, view, _} = live(c.conn, "/admin/config/content/modules")
    upload(view, hero)
    view |> element("[data-testid=module-files-replace]") |> render_click()
    refute has_element?(view, "#module-files-apply[disabled]")
    # Another file, then the first again
    view |> element("#module-files button[phx-click=reset]") |> render_click()
    upload(view, other)
    view |> element("#module-files button[phx-click=reset]") |> render_click()
    upload(view, hero)
    assert has_element?(view, "#module-files-apply[disabled]")
  end

  test "selected export includes only the selected module tree", c do
    %Module{}
    |> Module.changeset(
      %{
        uid: "other-module",
        name: %{"en" => "Other"},
        namespace: %{"en" => "General"},
        help_text: %{"en" => "Another module"},
        class: "other",
        code: "<p>Other</p>",
        type: :liquid
      },
      c.current_user
    )
    |> Repo.insert!()

    {:ok, view, _} = live(c.conn, "/admin/config/content/modules")
    render_click(view, "export_module_files", %{ids: Jason.encode!([c.module.id])})
    assert {:ok, archive} = view |> export() |> Archive.read()
    assert [%{"uid" => "hero-test"}] = archive.bundle["modules"]
  end

  test "cancel, malformed input and edited mappings discard the previous preview", c do
    {:ok, view, _} = live(c.conn, "/admin/config/content/modules")
    binary = export(view)
    upload(view, binary)
    view |> element("#module-files button[phx-click=reset]") |> render_click()
    refute has_element?(view, "#module-files-preview")
    assert upload(view, "broken") =~ "expected a valid ZIP"
    upload(view, binary)
    view |> element("#module-files button[phx-click=reset]") |> render_click()

    input =
      file_input(view, "#module-files-import-form", :definition_zip, [
        %{name: "modules.zip", content: binary, type: "application/zip"}
      ])

    render_upload(input, "modules.zip")
    assert view |> form("#module-files-import-form", references: "[]") |> render_submit() =~ "JSON object"
    refute has_element?(view, "#module-files-apply")
    assert Repo.get!(Module, c.module.id).version == c.module.version
  end

  # brandocms/brando#3541
  test "an invalid definition in a ZIP shows each problem on its own line, naming the file and var", c do
    source =
      "test/fixtures/definitions/hero.exs.txt"
      |> File.read!()
      |> String.replace("width :half", ~s(width :huge\n      placeholder %{"no" => "Velg"}))

    {:ok, binary} = Archive.pack(%{"sections/hero.exs" => source})
    {:ok, view, _} = live(c.conn, "/admin/config/content/modules")
    upload(view, binary)

    lines =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("#module-files .module-files-feedback.error p")
      |> Enum.map(&LazyHTML.text/1)

    # The archive's single top folder is left out, as the import reads it
    assert Enum.sort(lines) == [
             ~s|hero.exs: var "theme": placeholder must be a string (got a map)|,
             ~s|hero.exs: var "theme": width must be one of full, half, third, fourth, auto, fill (got "huge")|
           ]

    assert Repo.get!(Module, c.module.id).version == c.module.version
  end

  test "a viewer cannot forge component export or import events", c do
    put_test_env(:authorization_mode, :groups)
    alias Brando.Authorization.{Catalog, Groups, Migration, Scope}
    assert {:ok, _} = Migration.run()
    viewer = Factory.insert(:random_user, role: :user, config: %Brando.Users.UserConfig{})
    scope = Scope.standalone(c.current_user)
    grants = ["brando.admin.access", Catalog.get(:read, Module).key]
    assert {:ok, group} = Groups.create(scope, %{name: "Module viewers"}, grants)
    assert {:ok, :ok} = Groups.add_member(scope, group.id, viewer.id)
    conn = log_in_user(Phoenix.ConnTest.build_conn(), viewer)
    {:ok, view, _} = live(conn, "/admin/config/content/modules")
    assert has_element?(view, "#module-files button[phx-click=export][disabled]")
    assert render_click(view, "export_module_files", %{ids: Jason.encode!([c.module.id])}) =~ "permission"
    refute has_element?(view, "#module-files-download")
    assert view |> form("#module-files-import-form", references: "") |> render_submit() =~ "permission"
    assert Repo.get!(Module, c.module.id).version == c.module.version
  end

  test "reference mappings can be supplied after reading the uploaded bundle", c do
    image = Factory.insert(:image)

    source =
      File.read!("test/fixtures/definitions/hero.exs.txt")
      |> String.replace("uid \"hero-test\"", "uid \"with-cover\"")
      |> String.replace("description \"Headline\"", "description \"Headline\"\n      assets image: \"cover\"")

    {:ok, binary} = Archive.pack(%{"hero.exs" => source})
    {:ok, view, _} = live(c.conn, "/admin/config/content/modules")
    assert upload(view, binary) =~ "requires a destination reference mapping"
    refute has_element?(view, "#module-files-apply")

    mappings = Jason.encode!(%{"cover" => image.id})
    view |> form("#module-files-import-form", references: mappings) |> render_change()
    assert view |> form("#module-files-import-form", references: mappings) |> render_submit() =~ "Review import"
    view |> element("#module-files-apply") |> render_click()
    module = Repo.get_by!(Module, uid: "with-cover") |> Repo.preload(:refs)
    assert hd(module.refs).image_id == image.id
  end
end
