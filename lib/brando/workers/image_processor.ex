defmodule Brando.Worker.ImageProcessor do
  @moduledoc false
  use Oban.Worker, queue: :image_processing, max_attempts: 5

  import Ecto.Query, only: [from: 2]

  alias Brando.Assets.CompletedCallback
  alias Brando.Assets.ProcessingStatus
  alias Brando.Images
  alias Brando.Tenant.Job, as: TenantJob
  alias Brando.Type.ImageConfig
  alias Brando.Users

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{} = job), do: TenantJob.run(job, fn -> perform_tenant(job) end)

  @impl Oban.Worker
  def timeout(_job), do: :timer.seconds(400)

  defp perform_tenant(%Oban.Job{args: %{"image_id" => image_id, "field_full_path" => path}} = job) do
    case Images.get_image(image_id) do
      {:ok, image} -> process(job, image, path)
      err -> {:error, err}
    end
  end

  defp process(job, image, path) do
    with {:processed, processed, original, config, user} <- attempt(job, image, fn -> generate(job, image, path) end) do
      # Queue the first local sizes before the callback or delivery can
      # fail. A replacement keeps its published sizes until activation.
      unless processed.cdn && Images.Delivery.versioned?(config) do
        Images.Rerender.after_processing(image, processed, Images.SizeRun.render_options(job.meta))
      end

      attempt(job, processed, fn ->
        finish_processing(processed, original, config, user, path, job)
        broadcast_status(processed, path, :updated)
      end)
    end
  end

  # Delivery.record compares this snapshot with the locked row. Generation
  # uses the image it loaded. The callback uses the candidate it stored.
  defp attempt(job, image, fun) do
    result = fun.()

    # Only the terminal result of the current attempt releases editors.
    if match?({:cancel, _}, result) or (match?({:error, _}, result) and job.attempt >= job.max_attempts) do
      report_failure(job, image)
    end

    result
  rescue
    error ->
      if job.attempt >= job.max_attempts, do: report_failure(job, image)
      reraise error, __STACKTRACE__
  end

  defp report_failure(job, image) do
    if record_failure(job, image) != :superseded do
      ProcessingStatus.broadcast(:image, image, :failed)
      broadcast_status(image, job.args["field_full_path"], :error)
    end
  end

  defp record_failure(job, image) do
    with {:ok, cfg} <- Images.get_config_for(image),
         true <- Images.Delivery.versioned?(cfg) do
      Images.Delivery.record(image, %{"state" => "failed", "error" => "processing"}, fn -> current_attempt(job) end)
    end
  end

  # Requeueing deletes the executing job even when the image is unchanged.
  # Check its attempt under the image lock. Inline jobs have no row.
  defp current_attempt(%Oban.Job{state: "executing", id: id, attempt: attempt}) when is_integer(id) do
    query = from j in Oban.Job, where: j.id == ^id and j.state == "executing" and j.attempt == ^attempt, select: true
    if Brando.Repo.one(query), do: :ok, else: :superseded
  end

  defp current_attempt(_job), do: :ok

  # Progress and the completed callback are the uploader's; an uploader
  # deleted since gets them as the system, and the sizes are made all the same
  defp job_user(user_id) do
    case Users.get_job_user(user_id) do
      {:ok, user} -> user
      _ -> :system
    end
  end

  defp generate(job, image, path) do
    case Images.restore_original(image) do
      {:ok, original} -> generate(job, image, path, original)
      err -> {:error, err}
    end
  end

  # An original restored from the CDN for this run is removed again unless
  # the image is handed over for delivery, which removes it with the sizes
  # (`keep_local_copy: false`). A retry restores it again.
  defp generate(job, image, field_full_path, original) do
    %{"config_target" => config_target, "user_id" => user_id} = job.args
    silent? = Map.get(job.args, "silent", false)

    result =
      try do
        with {:ok, _} <- broadcast_status(image, field_full_path, :processing),
             # Check dimensions before decoding the original for resizing.
             :ok <- Images.PixelLimit.check_image(image),
             user = job_user(user_id),
             {:ok, config} <- Images.get_config_for(config_target),
             {:ok, result, pending} <- Images.Delivery.generate(image, config, user, silent: silent?) do
          update_processed(image, result, pending, config, user)
        end
      rescue
        error ->
          Images.discard_restored_original(image, original)
          reraise error, __STACKTRACE__
      end

    case result do
      {:processed, processed, config, user} ->
        {:processed, processed, original, config, user}

      {:not_updated, error} ->
        Images.discard_restored_original(image, original)
        error

      :file_replaced ->
        Images.discard_restored_original(image, original)
        :ok

      {:error, :too_many_pixels} ->
        Images.discard_restored_original(image, original)
        {:cancel, :too_many_pixels}

      # The path decides the type, and a retry reads the same path
      {:error, {:unsupported_image_type, _extension} = reason} ->
        Logger.error("==> ImageProcessor: image #{image.id} has no image type: #{inspect(image.path)}")
        Images.discard_restored_original(image, original)
        {:cancel, reason}

      err ->
        Images.discard_restored_original(image, original)
        {:error, err}
    end
  end

  defp update_processed(image, result, pending, config, user) do
    image_params =
      Map.merge(
        %{
          formats: result.formats,
          sizes: result.sizes,
          status: :processed,
          config_fingerprint: ImageConfig.fingerprint(config)
        },
        upright_dimensions(image)
      )

    # The sizes are the system's work, written whatever the uploader's role is
    # by now; the uploader is still the one the callback and progress are for.
    # Written only while the image has the file this run loaded: one given
    # another since (`replace_image_file`) has a job of its own for it
    {:ok, result} =
      Brando.Repo.transaction(fn ->
        with %Images.Image{} = current <-
               Brando.Repo.one(from i in Images.Image, where: i.id == ^image.id, lock: "FOR UPDATE"),
             true <- current.path == image.path and current.focal == image.focal,
             {:ok, image} <- Images.Delivery.store(current, image_params, pending, config) do
          {:processed, image, config, user}
        else
          false -> :file_replaced
          error -> {:not_updated, error}
        end
      end)

    result
  end

  # A callback that raises fails the job before the image is handed over
  defp finish_processing(image, original, config, user, field_full_path, job) do
    try do
      CompletedCallback.run(config, image, user)
    rescue
      error ->
        Images.discard_restored_original(image, original)
        reraise error, __STACKTRACE__
    end

    {:ok, _} =
      if Images.Delivery.versioned?(config) do
        Brando.CDN.queue_upload(image, user, field_full_path,
          priority: job.priority,
          meta: Map.take(job.meta || %{}, ["image_size_run"])
        )
      else
        Brando.CDN.maybe_upload_image(image, field_full_path, user, config, priority: job.priority)
      end

    ProcessingStatus.broadcast(:image, image, :done)
  end

  # Images uploaded before Brando recorded upright dimensions have those of
  # the file as stored. A photo stored on its side gets them turned, so that
  # rendering (width and height, srcset widths) matches what is shown.
  defp upright_dimensions(%{path: path, width: width, height: height}) when is_binary(path) do
    with {:ok, img} <- Image.open(Images.Utils.media_path(path)),
         true <- Images.Utils.rotated?(img),
         {upright_width, upright_height} when {upright_width, upright_height} != {width, height} <-
           Images.Utils.upright_dimensions(img) do
      %{width: upright_width, height: upright_height}
    else
      _ -> %{}
    end
  end

  defp upright_dimensions(_image), do: %{}

  defp broadcast_status(image, path, status) do
    topic = Images.image_topic(image.id)
    Logger.info("==> Broadcasting image #{status}: id=#{image.id}, path=#{inspect(path)}, channel=#{topic}")
    Phoenix.PubSub.broadcast(Brando.pubsub(), topic, {image, [:image, status], path})

    {:ok, image}
  end
end
