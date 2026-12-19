defmodule Brando.OperationsTest do
  use ExUnit.Case, async: true

  alias Brando.Images.Image
  alias Brando.Images.Operation
  alias Brando.Images.Operations

  @dir "images/exhibitions/cover"
  @size_keys ~w(large medium micro small thumb xlarge)
  @img_config %Brando.Type.ImageConfig{
    allowed_mimetypes: ["image/jpeg", "image/png", "image/gif"],
    default_size: "medium",
    upload_path: @dir,
    random_filename: true,
    size_limit: 10_240_000,
    sizes: %{
      "micro" => %{"size" => "25x25>", "quality" => 30, "crop" => true},
      "thumb" => %{"size" => "400x400>", "quality" => 90, "crop" => true},
      "small" => %{"size" => "700", "quality" => 90},
      "medium" => %{"size" => "1100", "quality" => 90},
      "large" => %{"size" => "1700", "quality" => 90},
      "xlarge" => %{"size" => "2100", "quality" => 90}
    }
  }

  test "create operations from file" do
    assert_operations(1, "image.jpeg", @img_config, :jpg, [:jpg])
  end

  test "create png operations from file" do
    assert_operations(2, "image.png", %{@img_config | formats: [:png]}, :png, [:png])
  end

  test "create gif operations from file" do
    assert_operations(3, "image.gif", %{@img_config | formats: [:gif]}, :gif, [:webp])
  end

  defp assert_operations(id, filename, config, type, processed_formats) do
    image = %Image{
      id: id,
      credits: nil,
      focal: %{"x" => 50, "y" => 50},
      height: 2600,
      path: "#{@dir}/#{filename}",
      sizes: Map.new(@size_keys, fn key -> {key, "#{@dir}/#{key}/image.#{type}"} end),
      title: nil,
      status: :unprocessed,
      width: 2600
    }

    # Leave these fields unset on the input so a change to their defaults still fails the test.
    expected_image = %{
      image
      | alt: nil,
        cdn: false,
        config_target: nil,
        creator_id: nil,
        deleted_at: nil,
        dominant_color: nil,
        formats: nil,
        inserted_at: nil,
        updated_at: nil
    }

    expected =
      for {key, index} <- Enum.with_index(@size_keys, 1) do
        %Operation{
          filename: filename,
          image_id: id,
          image_struct: expected_image,
          operation_index: index,
          processed_formats: processed_formats,
          size_cfg: Map.fetch!(@img_config.sizes, key),
          size_key: key,
          sized_image_dir: "#{@dir}/#{key}",
          sized_image_path: Map.fetch!(image.sizes, key),
          total_operations: 6,
          type: type,
          user_id: :system
        }
      end

    assert {:ok, operations} = Operations.create(image, config, :system)
    assert operations == expected
  end

  test "create_image_size gif (converted to webp)" do
    # Create the source file so the general clause's existence check passes
    src_path = Brando.Images.Utils.media_path("images/exhibitions/cover/image.gif")
    File.mkdir_p!(Path.dirname(src_path))
    File.write!(src_path, "GIF89a")

    op = %Brando.Images.Operation{
      filename: "image.gif",
      image_id: 1,
      processed_formats: [:webp],
      image_struct: %Brando.Images.Image{
        credits: nil,
        focal: %Brando.Images.Focal{x: 50, y: 50},
        height: 2600,
        path: "images/exhibitions/cover/image.gif",
        sizes: %{
          "micro" => "images/exhibitions/cover/micro/image.gif"
        },
        title: nil,
        width: 2600
      },
      size_cfg: %{"quality" => 1, "size" => "10"},
      size_key: "micro",
      type: :gif,
      user_id: :system,
      sized_image_dir: "images/exhibitions/cover/micro",
      sized_image_path: "images/exhibitions/cover/micro/image.gif",
      operation_index: 6,
      total_operations: 6
    }

    {:ok, result} = Brando.Images.Operations.Sizing.create_image_size(op)
    assert result.size_key == "micro"
    assert result.format == "webp"
    assert result.image_path =~ ".webp"
  end

  test "create_image_size cropped gif (converted to webp)" do
    # Create the source file so the general clause's existence check passes
    src_path = Brando.Images.Utils.media_path("images/exhibitions/cover/image.gif")
    File.mkdir_p!(Path.dirname(src_path))
    File.write!(src_path, "GIF89a")

    op = %Brando.Images.Operation{
      filename: "image.gif",
      image_id: 1,
      processed_formats: [:webp],
      image_struct: %Brando.Images.Image{
        credits: nil,
        focal: %Brando.Images.Focal{x: 50, y: 50},
        height: 2600,
        path: "images/exhibitions/cover/image.gif",
        sizes: %{
          "micro" => "images/exhibitions/cover/micro/image.gif"
        },
        title: nil,
        width: 2600
      },
      size_cfg: %{"quality" => 1, "size" => "10x10", "crop" => true},
      size_key: "micro",
      type: :gif,
      user_id: :system,
      sized_image_dir: "images/exhibitions/cover/micro",
      sized_image_path: "images/exhibitions/cover/micro/image.gif",
      operation_index: 6,
      total_operations: 6
    }

    {:ok, result} = Brando.Images.Operations.Sizing.create_image_size(op)
    assert result.size_key == "micro"
    assert result.format == "webp"
    assert result.image_path =~ ".webp"
  end
end
