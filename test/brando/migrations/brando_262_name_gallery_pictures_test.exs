defmodule Brando.Migrations.Brando262NameGalleryPicturesTest do
  # Not async: the migration locks public.galleries_gallery_objects until the sandbox rolls back
  use Brando.ConnCase

  import Brando.MigrationTemplates
  import Brando.Test.RecoveryDrafts, only: [draft: 2, edit: 3, store: 2]

  alias Brando.Galleries.GalleryObject

  @recovery "brando_261_add_entry_recovery.exs"
  @template "brando_262_name_gallery_pictures.exs"
  @tenant "tenant_pictures_staging"
  @tables ~w(galleries_gallery_objects content_modules content_table_templates content_blocks content_table_rows
    content_vars)

  defp column(schema), do: List.keyfind(column_definitions(schema, "galleries_gallery_objects"), "uid", 0)

  test "each environment's pictures can have a name, and the ones that are there are read without" do
    expected = column("public")
    assert expected
    query!("ALTER TABLE galleries_gallery_objects DROP COLUMN uid")
    create_environment(@tenant, @tables)

    query!("""
    INSERT INTO "#{@tenant}".galleries_gallery_objects (config, sequence, inserted_at, updated_at)
    VALUES ('{}', 0, now(), now())
    """)

    version = up(@template)

    for schema <- ["public", @tenant], do: assert(column(schema) == expected)
    assert [%GalleryObject{uid: nil}] = Repo.all(GalleryObject, prefix: @tenant)

    down(@template, version)
    for schema <- ["public", @tenant], do: refute(column(schema))
  end

  # The drafts name pictures by it, and the release that runs reads it
  test "rolling back together with brando_261 is refused before it takes the names, while a draft holds unsaved work" do
    draft = draft(Brando.Factory.insert(:page), Brando.Factory.insert(:random_user))
    {:ok, :open} = store(draft, [edit("title", "secret", 1)])
    versions = for template <- [@recovery, @template], do: {template, up(template)}
    roll_back = fn -> for {template, version} <- Enum.reverse(versions), do: down(template, version) end

    error = assert_raise RuntimeError, ~r/holds 1 drafts with unsaved work/, roll_back
    refute error.message =~ "secret"
    assert column("public")

    {:ok, :settled} = Brando.Drafts.settle(draft, [edit("title", "secret", 1)])
    roll_back.()
    refute column("public")
    refute table?("public", "entry_recovery_drafts")
  end
end

defmodule Brando.Migrations.Brando262RepeatedKeysTest do
  # Not async: the migration locks public.galleries_gallery_objects until the sandbox rolls back
  use Brando.LiveCase

  import Brando.MigrationTemplates
  import ExUnit.CaptureLog

  alias Brando.Content.Block
  alias Brando.Content.BlockPreloads
  alias Brando.Content.Blocks
  alias Brando.Content.Module
  alias Brando.Content.TableTemplate
  alias Brando.Content.Var
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures
  alias Brando.Revisions
  alias Brando.StoredVersions

  @template "brando_262_name_gallery_pictures.exs"
  @tenant "tenant_keys_staging"
  @tables ~w(galleries_gallery_objects content_modules content_table_templates content_blocks content_table_rows
    content_vars)
  @liquid "<p>{{ it }} {{ it__2 }}</p>{% for row in block.table_rows %}<i>{{ row.name }} {{ row.vars[0].value }}</i>{% endfor %}"
  @heex "<p>{@it} {@it__2}</p><i :for={row <- @block.table_rows}>{row.name} {hd(row.vars).value}</i>"

  # A page with a block of a Liquid and of a HEEx module. Each has two variables `it` beside
  # an `it__2`, and a table of a template with two columns `name`.
  setup c do
    template = Repo.insert!(%TableTemplate{uid: Brando.Utils.generate_uid(), name: "People"})
    add_vars!(table_template_id: template.id, name: "first", name: "last")
    page = Factory.insert(:page, creator: c.current_user)

    modules =
      for {type, code} <- [liquid: @liquid, heex: @heex] do
        module = ProposalFixtures.module!(c.current_user, "Module #{type}", "-", table_template_id: template.id)
        module = module |> Ecto.Changeset.change(type: type, code: code) |> Repo.update!()
        add_vars!(module_id: module.id, it: "first", it__2: "other", it: "last")

        {:ok, block} =
          module.id |> Blocks.build_module_block(c.current_user.id, nil, to_string(Page.Blocks), :module) |> Repo.insert()

        row = Repo.insert!(%Brando.Content.TableRow{block_id: block.id, sequence: 0, sync_uid: Ecto.UUID.generate()})
        add_vars!(table_row_id: row.id, name: "first cell", name: "last cell")
        Repo.insert!(%Page.Blocks{entry_id: page.id, block_id: block.id, sequence: 0})
        module
      end

    [page: page, modules: modules, template: template]
  end

  defp add_vars!([owner | vars]) do
    for {{key, value}, place} <- Enum.with_index(vars) do
      var = %Var{type: :string, key: to_string(key), label: %{"en" => "It"}, value: value, sequence: place}
      Repo.insert!(struct!(var, [owner]))
    end
  end

  defp load(page) do
    Page
    |> Repo.get!(page.id)
    |> Repo.preload(BlockPreloads.for_schema(Page))
    |> Map.update!(:entry_blocks, &Enum.sort_by(&1, fn %{id: id} -> id end))
  end

  defp html(page) do
    page = load(page)
    for %{block: %{module_id: id}} = block <- page.entry_blocks, do: {id, Brando.Villain.parse([block], page)}
  end

  defp named(vars), do: Enum.map(vars, &{&1.key, &1.value})
  defp named(schema, prefix), do: schema |> Repo.all(prefix: prefix) |> Repo.preload(:vars) |> Enum.map(&named(&1.vars))

  test "of the variables with one key the last one keeps it in every environment, and what prints is the same", c do
    create_environment(@tenant)
    copy_tables("public", @tenant, @tables, true)
    before = html(c.page)
    assert [{_, html}, {_, html}] = for({id, html} <- before, do: {id, String.replace(html, ~r/<!--.*?-->/s, "")})
    assert html =~ "<p>last other</p>"
    assert html =~ "<i>last cell first cell</i>"

    # The test config logs errors only
    migration = Brando.Repo.Migrations.Brando262NameGalleryPictures
    Logger.put_module_level(migration, :warning)
    on_exit(fn -> Logger.delete_module_level(migration) end)
    log = capture_log(fn -> up(@template) end)

    for schema <- ["public", @tenant] do
      assert [same, same] = named(Module, schema)
      assert same == [{"it__3", "first"}, {"it__2", "other"}, {"it", "last"}]
      assert named(Block, schema) == [same, same]
      assert named(TableTemplate, schema) == [[{"name__2", "first"}, {"name", "last"}]]

      assert named(Brando.Content.TableRow, schema) ==
               List.duplicate([{"name__2", "first cell"}, {"name", "last cell"}], 2)

      assert log =~ "[brando_262] #{schema}: gave 7 variables a key of their own."
    end

    # Its own, its block's and its table's
    for module <- c.modules, do: assert(log =~ "module #{module.id} (Module #{module.type}): 3, now it__3, name__2")
    assert log =~ "table template #{c.template.id} (People): 1, now name__2"
    assert html(c.page) == before

    assert capture_log(fn -> up(@template) end) == ""
    assert [[{"it__3", "first"} | _] | _] = named(Module, @tenant)
  end

  test "a revision from before goes in the same fields, and the form of a table with two such columns opens", c do
    StoredVersions.revision!(load(c.page), 7)
    up(@template)
    Repo.update_all(Var, set: [value: "since"])
    {:ok, _} = Revisions.set_entry_to_revision(Page, c.page.id, 7, c.current_user)

    for %{block: block} <- load(c.page).entry_blocks do
      assert named(block.vars) == [{"it__3", "first"}, {"it__2", "other"}, {"it", "last"}]
      assert [%{vars: cells}] = block.table_rows
      assert named(cells) == [{"name__2", "first cell"}, {"name", "last cell"}]
    end

    %{entry_blocks: [_liquid, heex]} = load(c.page)
    Repo.delete!(heex)
    {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}")

    for value <- ["first cell", "last cell"],
        do: assert(has_element?(view, ~s|input[name*="[table_rows]"][value="#{value}"]|))
  end
end

defmodule Brando.Migrations.Brando262RollbackTest do
  # Not async: commits, in a database of its own (`Brando.Test.Committed`)
  use ExUnit.Case, async: false

  import Brando.Test.Contention, only: [pause: 2, resume: 1, waiter: 1]
  import Brando.Test.RecoveryDrafts, only: [draft: 2, edit: 3, store: 2, values: 1]

  alias Brando.Galleries.Gallery
  alias Brando.Galleries.GalleryObject
  alias Brando.Pages.Page
  alias Brando.Test.Committed
  alias Brando.Test.Committed.Repo
  alias Brando.Users.User

  setup_all do
    Committed.template()
  end

  setup %{template: template}, do: Committed.start(template)

  test "rolling back waits for a save that has written its gallery and goes on to its draft" do
    owner = Repo.insert!(%User{name: "A", email: "a@example.com", password: "x", role: :superuser, language: :en})
    page = Repo.insert!(%Page{title: "Page", uri: "page", language: :en, template: "default.html", status: :draft})
    gallery = Repo.insert!(%Gallery{config_target: "default"})
    draft = draft(page, owner)

    write = fn ->
      Repo.insert!(%GalleryObject{gallery_id: gallery.id, uid: "picture", sequence: 0})
      store(draft, [edit("title", "Typed", 1)])
    end

    save = pause(fn -> Repo.transaction(write) end, ~s|INSERT INTO "galleries_gallery_objects"|)
    rollback = waiter(&roll_back/0)
    assert {:ok, {:ok, :open}} = resume(save)
    assert Task.await(rollback, 30_000) =~ "holds 1 drafts with unsaved work"
    assert values(draft) == %{"title" => "Typed"}
    assert [%{uid: "picture"}] = Repo.all(GalleryObject)
  end

  # On the task's own connection, which `Ecto.Migrator` would not use
  defp roll_back do
    path = Brando.MigrationTemplates.path("brando_262_name_gallery_pictures.exs")
    [{module, _bytecode}] = Code.compile_file(path)

    Repo.transaction(fn ->
      Ecto.Migration.Runner.run(Repo, Repo.config(), 1, module, :forward, :down, :down, log: false)
    end)
  rescue
    error in RuntimeError -> error.message
  end
end
