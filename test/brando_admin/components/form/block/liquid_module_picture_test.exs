defmodule BrandoAdmin.Components.Form.Block.LiquidModulePictureTest do
  use Brando.ConnCase, async: true

  alias Brando.Content.Var
  alias Brando.Factory
  alias BrandoAdmin.Components.Form.Block
  alias Ecto.Changeset

  @code ~s({% picture cover {size: "xlarge"} %})
  @size "brando-images/default/generation/xlarge/image.jpg"
  @src "https://cdn.example.com/media/" <> @size

  setup do
    cdn = %{enabled: true, media_url: "https://cdn.example.com", versioned: true}
    put_test_env(Brando.Images, Keyword.put(Brando.config(Brando.Images), :cdn, cdn))

    image =
      Factory.insert(:image,
        creator: Factory.insert(:random_user),
        status: :processed,
        cdn: true,
        path: "brando-private/default/source/original.jpg",
        delivery: %{"active" => %{"public" => false}},
        sizes: %{"xlarge" => @size}
      )

    %{image: image}
  end

  test "the module picture previews a public size of a private original", %{image: image} do
    var = %Var{type: :image, key: "cover", image_id: image.id, image: image}
    assert {:module_picture, "cover", @src} in Block.liquid_splits(@code, [Changeset.change(var)], nil)
  end

  test "a var with only an image ID follows the published generation", %{image: image} do
    var = %Var{type: :image, key: "cover", image_id: image.id}
    changeset = var |> Ecto.put_meta(state: :loaded) |> Changeset.change()
    assert {:module_picture, "cover", @src} in Block.liquid_splits(@code, [changeset], nil)

    next = "brando-images/default/next/xlarge/image.jpg"
    {:ok, _} = image |> Changeset.change(sizes: %{"xlarge" => next}) |> Brando.Images.update_image(:system)

    assert {:module_picture, "cover", "https://cdn.example.com/media/" <> next} in Block.liquid_splits(
             @code,
             [changeset],
             nil
           )
  end

  test "an upload with no public sizes yet previews through the authenticated editor", %{image: image} do
    pending = %{image | status: :unprocessed, cdn: false, delivery: nil, sizes: %{}}
    var = %Var{type: :image, key: "cover", image_id: pending.id, image: pending}
    src = "/admin/api/content/image/#{pending.id}/original"
    assert {:module_picture, "cover", src} in Block.liquid_splits(@code, [Changeset.change(var)], nil)
  end

  test "picking and clearing a picture updates the module preview", %{image: image} do
    splits = Block.liquid_splits(@code, [], nil)
    socket = Phoenix.Component.assign(%Phoenix.LiveView.Socket{}, :liquid_splits, splits)
    picked = Block.update_liquex_block_var(socket, "cover", :image, %{image: image})
    assert {:module_picture, "cover", @src} in picked.assigns.liquid_splits

    cleared = Block.update_liquex_block_var(picked, "cover", :image, %{image: nil})
    assert {:module_picture, "cover", ""} in cleared.assigns.liquid_splits
  end
end
