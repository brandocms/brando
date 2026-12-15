defmodule Brando.Worker.ImageProcessorTest do
  # The type of an image's original comes from its path's extension. One with
  # none (an image stored before slugging kept the extension) cannot be
  # processed, and a retry would read the same path.
  use ExUnit.Case, async: true
  use Brando.ConnCase

  import ExUnit.CaptureLog

  alias Brando.Images.Image
  alias Brando.Tenant.Storage

  @sample Path.expand("../../fixtures/sample.jpg", __DIR__)

  # Gives the image it sizes another file halfway, as an approved
  # `replace_image_file` does while the image's job is running on another node
  defmodule ReplacingProcessor do
    @moduledoc false
    import Ecto.Query, only: [from: 2]

    def process_image(%{image_id: id} = params) do
      Brando.Repo.update_all(from(i in Image, where: i.id == ^id and i.path != "images/replaced/new.jpg"),
        set: [path: "images/replaced/new.jpg", sizes: %{"small" => "images/replaced/small/new.jpg"}]
      )

      Brando.Images.Processor.Dummy.process_image(params)
    end

    defdelegate get_dominant_color(path), to: Brando.Images.Processor.Dummy
  end

  setup do
    dir = Path.join(Storage.current_media_root(), "images/no-type")
    File.mkdir_p!(Path.join(dir, "small"))
    on_exit(fn -> File.rm_rf(dir) end)

    File.cp!(@sample, Path.join(dir, ".jpg"))
    File.write!(Path.join(dir, "small/x.jpg"), "a size made earlier")

    image =
      Brando.Factory.insert(:image, %{
        path: "images/no-type/.jpg",
        formats: [:jpg],
        sizes: %{"small" => "images/no-type/small/x.jpg"},
        status: :processed
      })

    {:ok, image: image, size: Path.join(dir, "small/x.jpg")}
  end

  @tag :capture_log
  test "a failed format write keeps previously published local sizes", %{image: image, size: size} do
    cfg = %{
      Brando.Type.ImageConfig.default_config()
      | srcset: %{default: [{"small", "40w"}]},
        sizes: %{"small" => %{"size" => "40"}},
        formats: [:avif, :jpg]
    }

    opts = Keyword.merge(Brando.config(Brando.Images), processor_module: Brando.Images.Processor.Vix, default_config: cfg)
    put_test_env(Brando.Images, opts)
    image = image |> Ecto.Changeset.change(path: "images/no-type/x.jpg") |> Brando.Repo.update!()
    File.cp!(@sample, Brando.Images.Utils.media_path(image.path))
    # A directory at the output path forces a write error even with a working encoder.
    File.mkdir!(Path.rootname(size) <> ".avif")
    args = %{"image_id" => image.id, "config_target" => "default", "user_id" => nil, "field_full_path" => []}

    assert_raise Brando.Exception.ImageProcessingError, fn ->
      perform_job(Brando.Worker.ImageProcessor, args)
    end

    assert File.read!(size) == "a size made earlier"
    assert Brando.Repo.get!(Image, image.id).formats == [:jpg]
  end

  test "an image whose path has no image type is cancelled, keeping its sizes", %{image: image, size: size} do
    Phoenix.PubSub.subscribe(Brando.pubsub(), Brando.Images.image_topic(image.id))
    args = %{"image_id" => image.id, "config_target" => "default", "user_id" => nil, "field_full_path" => []}

    log =
      capture_log(fn ->
        assert {:cancel, {:unsupported_image_type, ""}} = perform_job(Brando.Worker.ImageProcessor, args)
      end)

    assert log =~ "has no image type"
    assert_receive {%Image{id: id}, [:image, :error], []} when id == image.id
    assert File.exists?(size)
    assert Brando.Repo.get!(Image, image.id).sizes == image.sizes
  end

  # On a node that has not loaded the schema yet, as an interactive release
  # just after it starts, the path's field names have no atoms. The worker
  # only passes the path on; the form converts it.
  test "a field path naming no atom on this node is passed on as stored", %{image: image} do
    Phoenix.PubSub.subscribe(Brando.pubsub(), Brando.Images.image_topic(image.id))
    field = "no_atom_has_this_name_#{System.unique_integer([:positive])}"
    path = ["items", 0, field]
    args = %{"image_id" => image.id, "config_target" => "default", "user_id" => nil, "field_full_path" => path}

    capture_log(fn ->
      assert {:cancel, {:unsupported_image_type, ""}} = perform_job(Brando.Worker.ImageProcessor, args)
    end)

    assert_receive {%Image{id: id}, [:image, :error], ^path} when id == image.id
  end

  test "a run that started on the image's previous file writes nothing over the file it has now" do
    images_config = Brando.config(Brando.Images)
    put_test_env(Brando.Images, Keyword.put(images_config, :processor_module, ReplacingProcessor))

    path = "images/replaced/old-#{System.unique_integer([:positive])}.jpg"
    file = Path.join(Storage.current_media_root(), path)
    File.mkdir_p!(Path.dirname(file))
    File.cp!(@sample, file)

    image =
      Brando.Factory.insert(:image, %{
        path: path,
        width: 800,
        height: 600,
        formats: [:jpg],
        sizes: %{},
        status: :unprocessed,
        config_fingerprint: nil
      })

    args = %{"image_id" => image.id, "config_target" => "default", "user_id" => nil, "field_full_path" => []}
    # Its job is done: the image's own job makes the sizes of the file it has
    assert :ok = perform_job(Brando.Worker.ImageProcessor, args)

    now = Brando.Repo.get!(Image, image.id)
    assert now.path == "images/replaced/new.jpg"
    assert now.sizes == %{"small" => "images/replaced/small/new.jpg"}
    assert {now.status, now.config_fingerprint} == {:unprocessed, nil}
  end

  test "a bulk recreate skips it and keeps its sizes", %{image: image, size: size} do
    Brando.Repo.update_all(Image, set: [config_target: "default"])

    capture_log(fn ->
      assert {:ok, ids} = Brando.Images.Processing.recreate_sizes_for_image_field("default", :system)
      refute image.id in ids
    end)

    assert File.exists?(size)
  end
end
