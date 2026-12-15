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
  def perform(%Oban.Job{} = job), do: TenantJob.run(job, fn -> attempt(job) end)

  defp attempt(job) do
    result = perform_tenant(job)

    if match?({:cancel, _}, result) or (match?({:error, _}, result) and job.attempt >= job.max_attempts) do
      record_failure(job)
    end

    result
  rescue
    error ->
      if job.attempt >= job.max_attempts, do: record_failure(job)
      reraise error, __STACKTRACE__
  end

  defp record_failure(job) do
    with %Images.Image{} = image <- Images.get_live_image(job.args["image_id"]),
         {:ok, cfg} <- Images.get_config_for(image),
         true <- Images.Delivery.versioned?(cfg) do
      Images.Delivery.record(image, %{"state" => "failed", "error" => "processing"})
    end
  end

  defp perform_tenant(
         %Oban.Job{
           args:
             %{
               "image_id" => image_id,
               "config_target" => config_target,
               "user_id" => user_id,
               "field_full_path" => field_full_path
             } = args
         } = job
       ) do
    silent? = Map.get(args, "silent", false)

    with {:ok, image} <- Images.get_image(image_id),
         {:ok, original} <- Images.restore_original(image) do
      process(job, image, original, config_target, user_id, field_full_path, silent?)
    else
      err ->
        handle_processing_error(job, image_id, field_full_path, err)
    end
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.seconds(400)

  # Progress and the completed callback are the uploader's; an uploader
  # deleted since gets them as the system, and the sizes are made all the same
  defp job_user(user_id) do
    case Users.get_job_user(user_id) do
      {:ok, user} -> user
      _ -> :system
    end
  end

  # An original restored from the CDN for this run is removed again unless
  # the image is handed over for delivery, which removes it with the sizes
  # (`keep_local_copy: false`). A retry restores it again.
  defp process(job, image, original, config_target, user_id, field_full_path, silent?) do
    result =
      try do
        with {:ok, _} <- broadcast_status(image, field_full_path, :processing),
             # Before the sizes go: an image over the limit, or with no type,
             # keeps the ones it has
             :ok <- Images.PixelLimit.check_image(image),
             user = job_user(user_id),
             {:ok, config} <- Images.get_config_for(config_target),
             {:ok, result, pending} <- Images.Delivery.generate(image, config, user, silent: silent?, replace: true) do
          update_processed(image, result, pending, config, user)
        end
      rescue
        error ->
          Images.discard_restored_original(image, original)
          reraise error, __STACKTRACE__
      end

    case result do
      {:processed, processed, config, user} ->
        # The entries that show it render again when a render reads anything
        # processing changed: held, within a size run, until its images are
        # done. Before the callback: a job that fails after the record is
        # stored is retried, and the retry reads the stored record as before
        unless Images.Delivery.versioned?(config) do
          Images.Rerender.after_processing(image, processed, Images.SizeRun.render_options(job.meta))
        end

        finish_processing(processed, original, config, user, field_full_path, job)
        broadcast_status(processed, field_full_path, :updated)

      {:not_updated, error} ->
        Images.discard_restored_original(image, original)
        error

      :file_replaced ->
        Images.discard_restored_original(image, original)
        :ok

      {:error, :too_many_pixels} ->
        Images.discard_restored_original(image, original)
        broadcast_processing_error(image.id, field_full_path)
        {:cancel, :too_many_pixels}

      # The path decides the type, and a retry reads the same path
      {:error, {:unsupported_image_type, _extension} = reason} ->
        Logger.error("==> ImageProcessor: image #{image.id} has no image type: #{inspect(image.path)}")
        Images.discard_restored_original(image, original)
        broadcast_processing_error(image.id, field_full_path)
        {:cancel, reason}

      err ->
        Images.discard_restored_original(image, original)
        handle_processing_error(job, image.id, field_full_path, err)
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

  defp handle_processing_error(job, image_id, field_full_path, error) do
    # Earlier attempts may still succeed; only a terminal broadcast should
    # release subscribers from their processing state.
    if job.attempt >= job.max_attempts do
      broadcast_processing_error(image_id, field_full_path)
    end

    {:error, error}
  end

  defp broadcast_processing_error(image_id, field_full_path) do
    case Images.get_image(image_id) do
      {:ok, image} ->
        ProcessingStatus.broadcast(:image, image, :failed)
        broadcast_status(image, field_full_path, :error)

      _error ->
        :noop
    end
  end

  defp broadcast_status(image, path, status) do
    topic = Images.image_topic(image.id)
    Logger.info("==> Broadcasting image #{status}: id=#{image.id}, path=#{inspect(path)}, channel=#{topic}")
    Phoenix.PubSub.broadcast(Brando.pubsub(), topic, {image, [:image, status], path})

    {:ok, image}
  end
end
