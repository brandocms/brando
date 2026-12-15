defmodule Brando.Images.Processing do
  @moduledoc false
  import Ecto.Query

  alias Brando.Authorization.Boundary
  alias Brando.Images
  alias Brando.Images.Image
  alias Brando.Images.Operations
  alias Brando.Images.SizeRun
  alias Brando.Tenant.Job, as: TenantJob
  alias Brando.Type.ImageConfig
  alias Brando.Uploads.Store
  alias Brando.Users.User
  alias Brando.Worker
  alias Ecto.Changeset

  require Logger

  @type changeset :: Changeset.t()
  @type id :: binary | integer
  @type image :: Image.t()
  @type upload :: Store.t()
  @type user :: User.t() | :system

  @doc "Oban priority for library maintenance in the processing and delivery queues."
  @spec bulk_priority() :: pos_integer()
  def bulk_priority, do: 5

  @doc """
  Queue an image for processing.

  Use `:background` for library work that should yield to editor uploads
  at both stages. Editor uploads can also be `:silent` or run as the system.
  The optional `:prepare` function receives the job's changeset before insert.
  """
  def queue_processing(image, user, field_full_path \\ [], opts \\ []) do
    args =
      TenantJob.attach(%{
        image_id: image.id,
        config_target: image.config_target,
        user_id: Brando.Users.job_user_id(user),
        field_full_path: field_full_path,
        silent: Keyword.get(opts, :silent, false)
      })

    {_count, replaced} =
      Brando.Repo.delete_all(
        from j in Oban.Job,
          where: j.worker == ^Oban.Worker.to_string(Worker.ImageProcessor) and fragment("? @> ?", j.args, ^args),
          select: %{state: j.state, meta: j.meta, priority: j.priority}
      )

    prepare = Keyword.get(opts, :prepare, & &1)
    priority = if opts[:background], do: background_priority(image, replaced), else: 0

    args
    |> Worker.ImageProcessor.new(replace_args: true, priority: priority)
    |> SizeRun.carry_over(replaced)
    |> prepare.()
    |> Oban.insert()
  end

  @unfinished_states ~w(available scheduled executing retryable)

  # A size run may replace a waiting edit or supersede its pending generation.
  # Keep the editor's place in either queue. Smaller Oban priorities run first.
  defp background_priority(image, replaced) do
    priority = Brando.CDN.pending_upload_priority(image) || bulk_priority()

    for job <- replaced, job.state in @unfinished_states, reduce: min(priority, bulk_priority()) do
      current -> min(current, job.priority)
    end
  end

  @doc """
  Is an `ImageProcessor` job already queued or running for this image?

  For callers that re-queue *opportunistically* rather than because something
  changed — the image drawer re-queues on close. `queue_processing/4` deletes
  every matching job before inserting, which for a job in `executing` discards
  its row instead of deduping against it, leaving two passes writing the same
  derivative files. Ask this first and skip the re-queue.

  Matches on `image_id` alone: a job queued under a different
  `field_full_path` is still a pass over the same image.
  """
  def processing_queued?(%{id: image_id}) when not is_nil(image_id) do
    worker = Oban.Worker.to_string(Worker.ImageProcessor)
    args = TenantJob.attach(%{image_id: image_id})

    query =
      from j in Oban.Job,
        where:
          j.worker == ^worker and
            j.state in ^@unfinished_states and
            fragment("? @> ?", j.args, ^args),
        select: true,
        limit: 1

    Brando.Repo.one(query) == true
  end

  def processing_queued?(_image), do: false

  @doc """
  Recreate all transforms for a single image
  """
  @spec recreate_sizes_for_image(image, user, list()) :: {:ok, image} | {:error, changeset}
  def recreate_sizes_for_image(image, user, field_full_path \\ []) do
    queue_processing(image, user, field_full_path)
  end

  @doc """
  Recreate all transforms for all images.

  Queues a background job that walks the images in batches and queues each
  one for processing, so it is safe to call from the admin or a release shell
  (as `:system`). The run writes as the system, so `user` needs the right to
  update images: `{:error, :forbidden}` otherwise. Returns
  `{:error, :already_running}` while an earlier run is unfinished: until the
  last image it queued is processed, and the pages that show its images are
  rendered again (`Brando.Images.SizeRun`).
  """
  @spec recreate_sizes_for_images(user) :: {:ok, Oban.Job.t()} | {:error, :already_running | :forbidden | term}
  def recreate_sizes_for_images(user), do: start_image_maintenance("recreate_sizes", user)

  @doc """
  Recreate the sizes of the images whose config has changed since they were
  processed. See `changed_config?/2`.

  Images processed before Brando recorded configs are first adopted when
  their files already match their config (`Brando.Images.Adoption`), and only
  the rest are queued to be recreated. The walk broadcasts how many of each on
  `topic/0`, as `{:image_maintenance, %{task: "recreate_changed_sizes", state:
  :running | :done, adopted: n, queued: n}}`; `:done` is the end of the walk,
  not of the run, which `Brando.Images.SizeRun` reports.

  Runs in the background like `recreate_sizes_for_images/1`, and neither starts
  while the other is unfinished.
  """
  @spec recreate_sizes_for_changed_images(user) :: {:ok, Oban.Job.t()} | {:error, :already_running | :forbidden | term}
  def recreate_sizes_for_changed_images(user), do: start_image_maintenance("recreate_changed_sizes", user)

  @doc """
  The PubSub topic bulk image tasks report their progress on, for the
  current site and environment.
  """
  @spec topic(String.t() | nil) :: String.t()
  def topic(prefix \\ Brando.Tenant.current_prefix())
  def topic(nil), do: "brando:image_maintenance"
  def topic(prefix), do: "brando:image_maintenance:" <> prefix

  @doc """
  The fingerprint of the config images with `config_target` are processed
  with today, or nil when the target no longer resolves to a config.
  """
  @spec current_fingerprint(String.t()) :: String.t() | nil
  def current_fingerprint(config_target) do
    case current_config(config_target) do
      {:ok, _config, fingerprint} -> fingerprint
      :error -> nil
    end
  end

  @doc """
  The config images with `config_target` are processed with today, and its
  fingerprint, or `:error` when the target no longer resolves to a config.
  """
  @spec current_config(String.t()) :: {:ok, ImageConfig.t(), String.t()} | :error
  def current_config(config_target) do
    {:ok, config} = Images.get_config_for(config_target)
    {:ok, config, ImageConfig.fingerprint(config)}
  rescue
    # A removed field or module: processing would fail the same way, so there
    # is nothing to recreate these images with.
    _error -> :error
  end

  @doc """
  Records the current config of the images processed before Brando recorded
  configs, where their files already match it, so they aren't recreated.
  See `Brando.Images.Adoption.adopt_unrecorded/1` for the options and what is
  checked.
  """
  @spec adopt_unrecorded(keyword) :: Brando.Images.Adoption.counts()
  defdelegate adopt_unrecorded(opts \\ []), to: Brando.Images.Adoption

  @doc """
  Was the image processed with a config other than its target's current one?

  `current_fingerprint` is `current_fingerprint/1` for the image's target.
  Images processed before fingerprints were stored have none and count as
  changed. Images whose target no longer resolves never do.
  """
  @spec changed_config?(image, String.t() | nil) :: boolean
  def changed_config?(_image, nil), do: false
  def changed_config?(%{config_fingerprint: fingerprint}, current_fingerprint), do: fingerprint != current_fingerprint

  @doc """
  Counts the images `recreate_sizes_for_changed_images/1` would recreate.
  """
  @spec count_changed_images() :: non_neg_integer
  def count_changed_images do
    changed_config_targets() |> Map.values() |> Enum.sum()
  end

  @doc """
  The config targets whose current config differs from the one some of their
  images were made with, and how many images each: what
  `count_changed_images/0` counts, per target.
  """
  @spec changed_config_targets() :: %{String.t() => pos_integer}
  def changed_config_targets do
    %{changed: changed, unrecorded: unrecorded} = config_breakdown()
    Map.merge(changed, unrecorded, fn _target, a, b -> a + b end)
  end

  @doc """
  The config targets of images that no longer resolve to a config (a removed
  or renamed field, say), and how many images each. Such images are rendered
  with the default image config; `Brando.Images.ConfigResolver.stale_target_message/2`
  says so.
  """
  @spec stale_config_targets() :: %{String.t() => pos_integer}
  def stale_config_targets do
    query =
      from i in Image,
        where: is_nil(i.deleted_at) and not is_nil(i.config_target),
        group_by: i.config_target,
        select: {i.config_target, count(i.id)}

    for {target, count} <- Brando.Repo.all(query), current_config(target) == :error, into: %{}, do: {target, count}
  end

  @doc """
  The images `changed_config_targets/0` counts, split in two, by config target:
  `changed` were made with a config that has since changed; `unrecorded` were
  made before Brando recorded configs, so whether theirs changed isn't known.
  """
  @spec config_breakdown() :: %{changed: %{String.t() => pos_integer}, unrecorded: %{String.t() => pos_integer}}
  def config_breakdown do
    query =
      from i in Image,
        where: is_nil(i.deleted_at) and not is_nil(i.config_target),
        group_by: [i.config_target, i.config_fingerprint],
        select: {i.config_target, i.config_fingerprint, count(i.id)}

    rows = Brando.Repo.all(query)

    current =
      rows
      |> Enum.map(&elem(&1, 0))
      |> Enum.uniq()
      |> Map.new(&{&1, current_fingerprint(&1)})

    Enum.reduce(rows, %{changed: %{}, unrecorded: %{}}, fn {config_target, fingerprint, count}, acc ->
      cond do
        not changed_config?(%{config_fingerprint: fingerprint}, current[config_target]) -> acc
        is_nil(fingerprint) -> update_in(acc, [:unrecorded, config_target], &((&1 || 0) + count))
        true -> update_in(acc, [:changed, config_target], &((&1 || 0) + count))
      end
    end)
  end

  @doc """
  Set dominant color for a single image.

  Leaves the stored color alone when none can be read from the file.
  """
  @spec set_dominant_color(image, user) :: {:ok, image} | {:error, changeset | :no_dominant_color}
  def set_dominant_color(image, user) do
    case Images.Operations.Info.get_dominant_color(image.path) do
      nil -> {:error, :no_dominant_color}
      dominant_color -> Images.update_image(image, %{dominant_color: dominant_color}, user)
    end
  end

  @doc """
  Set dominant color for all images.

  Runs in the background like `recreate_sizes_for_images/1`.
  """
  @spec set_dominant_color_for_images(user) :: {:ok, Oban.Job.t()} | {:error, :already_running | :forbidden | term}
  def set_dominant_color_for_images(user), do: start_image_maintenance("dominant_colors", user)

  @doc """
  Is a bulk image task (`"recreate_sizes"`, `"recreate_changed_sizes"` or
  `"dominant_colors"`) queued or running for the current tenant?
  """
  @spec image_maintenance_running?(String.t()) :: boolean
  def image_maintenance_running?(task) do
    worker = Oban.Worker.to_string(Worker.ImageMaintenance)
    args = TenantJob.attach(%{task: task})

    query =
      from j in Oban.Job,
        where:
          j.worker == ^worker and
            j.state in ^@unfinished_states and
            fragment("? @> ?", j.args, ^args),
        select: true,
        limit: 1

    Brando.Repo.one(query) == true
  end

  # The run writes as the system, so starting it needs the right to update
  # images, read afresh, in both authorization modes. Both recreate tasks
  # queue the same per-image jobs, so one waits for the other, and for the
  # last image the other queued.
  defp start_image_maintenance(task, user) do
    recreate? = task in SizeRun.tasks()

    with {:ok, :allowed} <- Boundary.run(user, :update, Image, fn _ -> {:ok, :allowed} end) do
      cond do
        # Until its watcher has seen the pages that show its images rendered
        recreate? and SizeRun.running?() -> {:error, :already_running}
        recreate? -> start_size_run(task, user)
        image_maintenance_running?(task) -> {:error, :already_running}
        true -> insert_image_maintenance(task, user)
      end
    end
  end

  # Begun before the insert: a job run inline reports the run as it is queued.
  # Its watcher ends it however the walk and the images end. The walk and its
  # watcher are queued in one transaction: a walk that closed before its
  # watcher was there would end the run itself, without the pages.
  defp start_size_run(task, user) do
    run = SizeRun.begin(user)
    args = maintenance_args(task, user)

    case Brando.Repo.transaction(fn -> queue_size_run(args, run) end) do
      {:ok, job} ->
        Phoenix.PubSub.broadcast(Brando.pubsub(), topic(), {:image_maintenance, %{task: task, state: :started}})
        {:ok, job}

      error ->
        SizeRun.abort(user)
        error
    end
  end

  defp queue_size_run(args, run) do
    case args |> Map.put(:run, run) |> Worker.ImageMaintenance.new(priority: bulk_priority()) |> Oban.insert() do
      {:ok, job} ->
        with {:error, reason} <- SizeRun.queue_watcher(args, run) do
          Logger.warning("==> Image sizes: the run's watcher could not be queued: #{inspect(reason)}")
        end

        job

      {:error, reason} ->
        Brando.Repo.rollback(reason)
    end
  end

  defp insert_image_maintenance(task, user) do
    task
    |> maintenance_args(user)
    |> Worker.ImageMaintenance.new(priority: bulk_priority())
    |> Oban.insert()
  end

  defp maintenance_args(task, user), do: TenantJob.attach(%{task: task, user_id: Brando.Users.job_user_id(user)})

  @doc """
  Recreates sizes for an image field.

  This applies to ALL records with matching schema/field, for instance if we want to recreate
  all transforms for the `avatar` field of our `User` schema:

      iex(1)> recreate_sizes_for_image_field(User, :avatar, current_user)

    This will recreate all transforms for all users
  """
  @spec recreate_sizes_for_image_field(module, atom, user) :: {:ok, [id]}
  def recreate_sizes_for_image_field(schema, field_name, user) do
    {:ok, images} =
      Brando.Images.list_images(%{filter: %{config_target: {"image", schema, field_name}}})

    %{cfg: cfg} = Brando.Blueprint.Assets.__asset_opts__(schema, field_name)

    recreate_for_field(images, cfg, user)
  end

  def recreate_sizes_for_image_field("default", user) do
    {:ok, images} = Brando.Images.list_images(%{filter: %{config_target: "default"}})
    {:ok, cfg} = Brando.Images.get_config_for(%{config_target: "default"})

    recreate_for_field(images, cfg, user)
  end

  defp recreate_for_field(images, cfg, user) do
    if Images.effective_cdn(cfg).enabled do
      ids = for image <- images, {:ok, _} <- [queue_processing(image, user, [], background: true)], do: image.id
      {:ok, ids}
    else
      recreate_locally(images, cfg, user)
    end
  end

  defp recreate_locally(images, cfg, user) do
    operations =
      images
      |> Enum.filter(&(Images.PixelLimit.check_image(&1) == :ok))
      |> Enum.flat_map(fn image ->
        recreate_operations(image, cfg, user)
      end)

    {:ok, operation_results} = Operations.perform(operations, user)
    images_by_id = Map.new(images, &{&1.id, &1})

    updated_images =
      for {image_id, result} <- operation_results do
        images_by_id
        |> Map.fetch!(image_id)
        |> Changeset.change(%{
          sizes: result.sizes,
          formats: result.formats,
          config_fingerprint: ImageConfig.fingerprint(cfg)
        })
        |> Brando.Repo.update!()
      end

    rerender(images_by_id, updated_images)
    {:ok, Enum.map(updated_images, & &1.id)}
  end

  # The entries that show the images whose processing changed what a render
  # reads render again, once (`Brando.Images.Rerender`)
  defp rerender(before_by_id, updated) do
    changed = for image <- updated, Images.Rerender.changed?(before_by_id[image.id], image), do: image.id
    Images.Rerender.queue(changed)
  end

  # An image no operations can be made for keeps the sizes it has, and the
  # others are recreated all the same
  defp recreate_operations(image, cfg, user) do
    case Operations.create(image, cfg, user) do
      {:ok, operations} ->
        Images.Utils.delete_sized_images(image)
        operations

      {:error, reason} ->
        Logger.error("==> Processing: not recreating sizes for image #{image.id}: #{inspect(reason)}")
        []
    end
  end
end
