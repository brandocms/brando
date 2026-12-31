defmodule Brando.Migrations.Brando262NameGalleryPicturesTest do
  # Not async: the migration locks public.galleries_gallery_objects until the sandbox rolls back
  use Brando.ConnCase

  import Brando.MigrationTemplates

  alias Brando.Galleries.GalleryObject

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
end
