defmodule Brando.Images.Delivery do
  @moduledoc """
  Image generations. The row keeps the last complete set of public sizes
  while the worker uploads a candidate. Only the current candidate may
  replace it. A generation's objects are never reused by a later resize.
  """

  import Ecto.Query, only: [from: 2]

  alias Brando.CDN
  alias Brando.Images
  alias Brando.Repo

  @immutable "public, max-age=31536000, immutable"

  def versioned?(cfg), do: match?(%{enabled: true, versioned: true}, Images.effective_cdn(cfg))
  def site, do: Brando.Tenant.current_site_key() || "default"

  def source_path(cfg, path) do
    if versioned?(cfg) do
      Path.join(["brando-private", site(), Ecto.UUID.generate(), Path.basename(path)])
    else
      path
    end
  end

  def original_key(%{delivery: %{"active" => %{"path" => path, "source" => key}}, path: path}), do: key
  def original_key(image), do: Path.join("media", image.path)

  def hash(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

  def read_remote(image, cfg) do
    with {:ok, bytes} <- CDN.get_object(original_key(image), cfg), do: verify_hash(image, bytes)
  end

  defp verify_hash(%{delivery: %{"active" => %{"path" => path, "sha256" => expected}}, path: path}, bytes) do
    if hash(bytes) == expected, do: {:ok, bytes}, else: {:error, :original_checksum_mismatch}
  end

  defp verify_hash(_, bytes), do: {:ok, bytes}

  def generate(image, cfg, user, opts) do
    cond do
      versioned?(cfg) ->
        generate_version(image, cfg, user, opts, true)

      image.delivery || String.starts_with?(image.path, "brando-private/") ->
        # A private source must never pass through the flat public uploader.
        if Images.effective_cdn(cfg).enabled,
          do: {:error, :versioned_delivery_required},
          else: generate_version(image, cfg, user, opts, false)

      true ->
        generate_flat(image, cfg, user, opts)
    end
  end

  defp generate_version(image, cfg, user, opts, remote?) do
    generation = Ecto.UUID.generate()
    root = Path.join(["brando-images", site(), generation])

    with {:ok, result} <- generate_files(image, cfg, user, root, opts) do
      pending = if remote?, do: manifest(image, result, generation, cfg), else: :local
      {:ok, result, pending}
    end
  end

  defp generate_flat(image, cfg, user, opts) do
    with {:ok, operations} <- Images.Operations.create(image, cfg, user),
         {:ok, results} <- Images.Operations.perform(operations, user, opts) do
      {:ok, Map.fetch!(results, image.id), nil}
    end
  end

  defp generate_files(image, cfg, user, root, opts) do
    if Images.Metadata.type(image.path) == :svg do
      path = Path.join(root, "display.svg")
      dest = Images.Utils.media_path(path)
      File.mkdir_p!(Path.dirname(dest))
      File.cp!(Images.Utils.media_path(image.path), dest)
      {:ok, %{sizes: Map.new(cfg.sizes, fn {key, _} -> {key, path} end), formats: [:svg]}}
    else
      with {:ok, operations} <- Images.Operations.create(image, cfg, user),
           operations = Enum.map(operations, &destination(&1, root)),
           {:ok, results} <- Images.Operations.perform(operations, user, opts) do
        {:ok, Map.fetch!(results, image.id)}
      end
    end
  end

  defp destination(op, root) do
    dir = Path.join(root, to_string(op.size_key))
    path = Path.join(dir, "image" <> Path.extname(op.sized_image_path))
    %{op | sized_image_dir: dir, sized_image_path: path}
  end

  defp file_hash(path) do
    path
    |> Images.Utils.media_path()
    |> File.stream!(1_048_576)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp manifest(image, result, generation, cfg) do
    cdn = Images.effective_cdn(cfg)

    digest = file_hash(image.path)
    id = get_in(image.delivery, ["id"]) || Ecto.UUID.generate()
    visibility = if cdn.public_originals, do: "public", else: "private"
    source = Path.join(["media", "brando-sources", site(), id, visibility, digest <> Path.extname(image.path)])
    [_local | keys] = CDN.image_keys(%{image | sizes: result.sizes, formats: result.formats, delivery: nil})

    %{
      "id" => id,
      "generation" => generation,
      "source" => source,
      "path" => image.path,
      "bucket" => cdn.bucket,
      "public" => cdn.public_originals,
      "sha256" => digest,
      "sizes" => result.sizes,
      "formats" => Enum.map(result.formats, &to_string/1),
      "fingerprint" => Brando.Type.ImageConfig.fingerprint(cfg),
      "keys" => keys
    }
  end

  def store(image, params, :local, _cfg) do
    history = Map.take(image.delivery || %{}, ["id", "originals"])
    changes = Map.merge(params, %{cdn: false, delivery: history})
    image |> Ecto.Changeset.change(changes) |> Images.update_image(:system)
  end

  def store(image, params, nil, cfg) do
    params = if Images.effective_cdn(cfg).enabled, do: Map.put(params, :cdn, false), else: params
    Images.update_image(image, params, :system)
  end

  def store(image, params, pending, _cfg) do
    delivery =
      (image.delivery || %{})
      |> Map.drop(["error", "verification"])
      |> Map.merge(%{"id" => pending["id"], "pending" => pending, "state" => "pending"})

    # The initial set is locally usable while the first upload is pending.
    changes = if image.cdn, do: Map.drop(params, [:sizes, :formats, :config_fingerprint]), else: params
    image |> Ecto.Changeset.change(Map.put(changes, :delivery, delivery)) |> Images.update_image(:system)
  end

  def deliver(image, generation, user, meta) do
    with %{"generation" => ^generation, "path" => path} = pending when path == image.path <-
           get_in(image.delivery, ["pending"]),
         {:ok, cfg} <- Images.get_config_for(image),
         cdn = Images.effective_cdn(cfg),
         :ok <- validate_destination(cdn, pending),
         :ok <- unchanged_source(pending),
         :ok <- upload(pending, %{cfg | cdn: cdn}, user),
         :ok <- Images.DeliveryCheck.check_edge(cdn, pending) do
      publish(image, pending, cdn, meta)
    else
      {:error, _} = error -> error
      _superseded -> :superseded
    end
  end

  defp unchanged_source(pending) do
    if file_hash(pending["path"]) == pending["sha256"], do: :ok, else: {:error, :source_changed}
  rescue
    error in File.Error -> {:error, error.reason}
  end

  defp validate_destination(%{enabled: true, versioned: true, bucket: bucket, public_originals: public}, %{
         "bucket" => bucket,
         "public" => public,
         "source" => source
       }) do
    if String.starts_with?(source, "media/brando-sources/#{site()}/"), do: :ok, else: {:error, :wrong_site}
  end

  defp validate_destination(_, _), do: {:error, :destination_changed}

  defp upload(pending, cfg, user) do
    private = [acl: :private, cache_control: "private, no-store", remove_local: false]
    public = [acl: :public_read, cache_control: @immutable, remove_local: false]
    original = {"media/" <> pending["path"], pending["source"], if(pending["public"], do: public, else: private)}
    files = [original | Enum.map(pending["keys"], &{&1, &1, public})]

    Enum.reduce_while(files, :ok, fn {src, dest, opts}, :ok ->
      case CDN.upload_image(src, dest, cfg, user, opts) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp publish(image, pending, cdn, meta) do
    locked(image.id, fn current ->
      if current && current.path == image.path && get_in(current.delivery, ["pending"]) == pending do
        activate(current, pending, cdn, meta)
      else
        :superseded
      end
    end)
  end

  defp activate(current, pending, cdn, meta) do
    active = Map.drop(pending, ["sizes", "formats", "fingerprint"])
    history = get_in(current.delivery, ["originals"]) || []
    originals = Enum.uniq([pending["source"] | history])
    delivery = %{"id" => pending["id"], "active" => active, "state" => "delivered", "originals" => originals}

    changes = %{
      cdn: true,
      delivery: delivery,
      sizes: pending["sizes"],
      formats: Enum.map(pending["formats"], &String.to_existing_atom/1),
      config_fingerprint: pending["fingerprint"]
    }

    with {:ok, saved} <- current |> Ecto.Changeset.change(changes) |> Images.update_image(:system) do
      # Queue in the publication transaction. A queue failure rolls back
      # publication, so a retry still sees the candidate and its old URLs.
      opts = Images.SizeRun.render_options(meta)
      Images.Rerender.queue([saved.id], Keyword.put(opts, :confirm, !cdn.keep_local_copy))
      unless cdn.keep_local_copy, do: Brando.Worker.ImageLocalCleanup.schedule(saved)
      {:ok, saved}
    end
  end

  def locked(id, fun) do
    {:ok, result} =
      Repo.transaction(fn ->
        fun.(Repo.one(from i in Images.Image, where: i.id == ^id, lock: "FOR UPDATE"))
      end)

    result
  end

  def record(image, attrs, before_write \\ fn -> :ok end) do
    with {:ok, _} <- record_if_current(image, attrs, before_write, & &1.delivery), do: :ok
  end

  # Verification or publication of an already pending generation can
  # finish while a resize is running. Only a newer generation supersedes
  # the resize. Preserve any metadata the other worker wrote.
  def processing_failed(image, check_attempt) do
    attrs = %{"state" => "failed", "error" => "processing"}
    record_if_current(image, attrs, check_attempt, &latest_generation/1)
  end

  defp latest_generation(image) do
    get_in(image.delivery, ["pending", "generation"]) || get_in(image.delivery, ["active", "generation"])
  end

  defp record_if_current(image, attrs, before_write, identity) do
    locked(image.id, fn current ->
      with %{deleted_at: nil} when current.path == image.path and current.focal == image.focal <- current,
           true <- identity.(current) == identity.(image),
           :ok <- before_write.() do
        delivery = Map.merge(current.delivery || %{}, attrs)
        Repo.update_all(from(i in Images.Image, where: i.id == ^image.id), set: [delivery: delivery])
        {:ok, %{current | delivery: delivery}}
      else
        {:error, _} = error -> error
        _ -> :superseded
      end
    end)
  end
end
