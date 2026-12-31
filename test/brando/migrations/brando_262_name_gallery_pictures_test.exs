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
