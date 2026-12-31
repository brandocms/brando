defmodule Brando.Migrations.Brando262NameGalleryPicturesTest do
  # Not async: the migration locks public.galleries_gallery_objects until the sandbox rolls back
  use Brando.ConnCase

  import Brando.MigrationTemplates
  import Brando.Test.RecoveryDrafts, only: [draft: 2, edit: 3, store: 2]

  alias Brando.Galleries.GalleryObject

  @recovery "brando_261_add_entry_recovery.exs"
  @template "brando_262_name_gallery_pictures.exs"
  @tenant "tenant_pictures_staging"

  defp column(schema), do: List.keyfind(column_definitions(schema, "galleries_gallery_objects"), "uid", 0)

  test "each environment's pictures can have a name, and the ones that are there are read without" do
    expected = column("public")
    assert expected
    query!("ALTER TABLE galleries_gallery_objects DROP COLUMN uid")
    create_environment(@tenant, ["galleries_gallery_objects"])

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
