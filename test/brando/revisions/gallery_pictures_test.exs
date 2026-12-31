defmodule Brando.Revisions.GalleryPicturesTest do
  use Brando.ConnCase, async: true

  alias Brando.Content.Block
  alias Brando.Factory
  alias Brando.Galleries.GalleryObject
  alias Brando.Pages.Page
  alias Brando.Revisions

  test "a picture taken out of a block's gallery since comes back under the name it had" do
    user = Factory.insert(:random_user)
    page = Factory.insert(:page, creator: user)
    images = for _ <- 1..2, do: Factory.insert(:image, creator_id: user.id, status: :processed).id

    gallery = %{
      "config_target" => "default",
      "gallery_objects" => for({id, n} <- Enum.with_index(images), do: %{"image_id" => id, "sequence" => n})
    }

    data = %{"type" => "gallery", "data" => %{}}
    ref = %{"uid" => Brando.Utils.generate_uid(), "name" => "it", "data" => data, "gallery" => gallery}
    params = %{"uid" => Brando.Utils.generate_uid(), "type" => "module", "refs" => [ref]}
    params = Map.merge(params, %{"creator_id" => user.id, "source" => to_string(Page.Blocks)})
    block = %Block{} |> Block.recursive_block_changeset(params, user) |> Repo.insert!()
    Repo.insert!(%Page.Blocks{entry_id: page.id, block_id: block.id, sequence: 0})

    objects = fn ->
      page = Page |> Repo.get!(page.id) |> Repo.preload(Brando.Blueprint.preloads_for(Page))
      [%{block: %{refs: [%{gallery: gallery}]}}] = page.entry_blocks
      Enum.sort_by(gallery.gallery_objects, & &1.sequence)
    end

    [one, two] = objects.()
    {:ok, revision} = Page |> Repo.get!(page.id) |> Revisions.create_revision(user)
    Repo.delete!(one)
    assert {:ok, _} = Revisions.set_entry_to_revision(Page, page.id, revision.revision, user)

    assert [back, stayed] = objects.()
    assert {stayed.id, back.id == one.id} == {two.id, false}

    assert Enum.map([back, stayed], &{&1.image_id, GalleryObject.name(&1)}) ==
             Enum.zip(images, ["g#{one.id}", "g#{two.id}"])
  end
end
