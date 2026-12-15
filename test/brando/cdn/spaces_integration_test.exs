defmodule Brando.CDN.SpacesIntegrationTest do
  @moduledoc """
  Explicitly enabled only for a disposable Spaces bucket. This test creates
  one generation and deletes only the unique keys allocated by this run.
  """
  # Not async: exercises the external bucket and the shared delivery queue.
  use Brando.ConnCase, async: false

  alias Brando.CDN
  alias Brando.Images
  alias Brando.Repo

  if System.get_env("BRANDO_SPACES_LIVE_TEST") != "1" do
    @moduletag skip: "Set BRANDO_SPACES_LIVE_TEST=1 and configure a disposable Space"
  end

  test "a real Space accepts the source, serves each rendition and restores the exact original" do
    region = System.fetch_env!("BRANDO_SPACES_TEST_REGION")
    bucket = System.fetch_env!("BRANDO_SPACES_TEST_BUCKET")

    cdn = %CDN.Config{
      enabled: true,
      versioned: true,
      bucket: bucket,
      media_url: "https://#{bucket}.#{region}.cdn.digitaloceanspaces.com",
      s3: %CDN.S3Config{
        host: "#{region}.digitaloceanspaces.com",
        region: region,
        access_key_id: System.fetch_env!("BRANDO_SPACES_TEST_KEY"),
        secret_access_key: System.fetch_env!("BRANDO_SPACES_TEST_SECRET")
      }
    }

    cfg = %{Brando.Type.ImageConfig.default_config() | formats: [:original, :webp, :avif], cdn: cdn}

    put_test_env(
      Images,
      Keyword.merge(Brando.config(Images), default_config: cfg, cdn: cdn, processor_module: Images.Processor.Vix)
    )

    put_test_env(:cdn_client, CDN.Client.ExAws)
    path = "test/fixtures/sample.jpg"
    entry = %{client_name: "integration.jpg", client_type: "image/jpeg", client_size: File.stat!(path).size}

    Oban.Testing.with_testing_mode(:manual, fn ->
      {:ok, image} = Brando.Uploads.store_upload(%{path: path, config_target: "default"}, entry, cfg, :system)
      source = Images.Utils.media_path(image.path)
      on_exit(fn -> File.rm_rf(Path.dirname(source)) end)
      {:ok, _} = Images.Processing.queue_processing(image, :system)
      assert %{success: 1} = Oban.drain_queue(queue: :image_processing, with_safety: false)
      pending = Repo.get!(Images.Image, image.id).delivery["pending"]
      keys = [pending["source"] | pending["keys"]]
      dir = Images.Utils.media_path("brando-images/default/#{pending["generation"]}")

      on_exit(fn ->
        File.rm_rf(dir)
        options = CDN.get_s3_config(cfg, as: :keyword_list)
        for key <- keys, do: assert(match?({:ok, _}, CDN.Client.ExAws.delete_object(bucket, key, options)))
      end)

      assert %{success: 1} = Oban.drain_queue(queue: :image_delivery, with_safety: false)
      saved = Repo.get!(Images.Image, image.id)
      assert saved.cdn
      assert :ok = Images.DeliveryCheck.verify(saved, cfg)
      File.rm!(source)
      assert Images.read_original(saved) == File.read(path)

      for key <- pending["keys"] do
        assert {:ok, %{status: 200, body: body}} = Req.get(cdn.media_url <> "/" <> key, decode_body: false)
        "media/" <> relative = key
        assert body == File.read!(Images.Utils.media_path(relative))
      end
    end)
  end
end
