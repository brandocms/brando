defmodule Brando.Worker.ImageDeliveryMaintenance do
  @moduledoc """
  Walk a site's image library in bounded batches. Each image gets its own
  job so a single unreadable original cannot stop the rest of a backfill.
  """

  use Oban.Worker,
    queue: :image_delivery,
    max_attempts: 3,
    unique: [period: :infinity, states: [:available, :scheduled, :executing, :retryable]]

  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization.Boundary
  alias Brando.Images
  alias Brando.Images.Delivery
  alias Brando.Images.DeliveryCheck
  alias Brando.Repo
  alias Brando.Tenant.Job, as: TenantJob

  @actions ~w(sync verify repair restore)
  @batch 50

  def start(action, actor) when action in @actions do
    if Boundary.superuser?(actor) do
      enqueue(%{action: action, after_id: 0})
    else
      {:error, :forbidden}
    end
  end

  def start(_, _), do: {:error, :invalid_action}

  defp enqueue(args), do: args |> TenantJob.attach() |> new(priority: Images.Processing.bulk_priority()) |> Oban.insert()

  def inventory do
    query = from i in Images.Image, where: is_nil(i.deleted_at)

    rows =
      Repo.all(
        from i in query,
          group_by: [i.config_target, i.delivery["state"], i.delivery["verification"]],
          select: {i.config_target, i.delivery["state"], i.delivery["verification"], count(i.id)}
      )

    counts = Enum.reduce(rows, %{local: 0, pending: 0, delivered: 0, failed: 0, verified: 0}, &count/2)

    failures =
      Repo.all(
        from i in query,
          where: i.delivery["state"] == "failed",
          order_by: i.id,
          limit: 10,
          select: {i.id, i.delivery["error"]}
      )

    Map.merge(counts, %{failures: failures, running: running?()})
  end

  defp count({target, state, verification, n}, counts) do
    {:ok, cfg} = Images.get_config_for(%{config_target: target})

    if Delivery.versioned?(cfg) do
      key =
        case state do
          "delivered" -> :delivered
          "failed" -> :failed
          "pending" -> :pending
          _ -> :local
        end

      counts = Map.update!(counts, key, &(&1 + n))
      if verification == "ok" && key == :delivered, do: %{counts | verified: counts.verified + n}, else: counts
    else
      counts
    end
  end

  defp running? do
    workers = Enum.map([__MODULE__, Brando.Worker.ImageUploader, Brando.Worker.ImageProcessor], &Oban.Worker.to_string/1)

    Repo.one(
      from j in Oban.Job,
        where:
          j.worker in ^workers and j.state in ~w(available scheduled executing retryable) and
            fragment("? @> ?", j.args, ^TenantJob.context_fragment()),
        select: true,
        limit: 1
    ) == true
  end

  @impl true
  def perform(job), do: TenantJob.run(job, fn -> run(job.args) end)

  defp run(%{"action" => action, "after_id" => cursor}) when action in @actions do
    ids =
      Repo.all(
        from i in Images.Image,
          where: is_nil(i.deleted_at) and i.id > ^cursor,
          order_by: i.id,
          limit: @batch,
          select: i.id
      )

    for id <- ids, do: {:ok, _} = enqueue(%{action: action, image_id: id})
    if length(ids) == @batch, do: {:ok, _} = enqueue(%{action: action, after_id: List.last(ids)})
    :ok
  end

  defp run(%{"action" => action, "image_id" => id}) when action in @actions do
    with %Images.Image{} = image <- Images.get_live_image(id),
         {:ok, cfg} <- Images.get_config_for(image),
         %{enabled: true, versioned: true} = cdn <- Images.effective_cdn(cfg) do
      execute(action, image, %{cfg | cdn: cdn})
    else
      _ -> :ok
    end
  end

  defp execute("sync", %{delivery: %{"active" => _}}, _), do: :ok
  defp execute("sync", image, _), do: reprocess(image)

  defp execute("repair", %{delivery: %{"state" => state}} = image, _) when state in ["failed", "pending"],
    do: reprocess(image)

  # During an upload the old URLs remain valid and the new set is not
  # ready. Verification must never turn a pending upload into a success.
  defp execute(action, %{delivery: %{"pending" => _}}, _) when action in ["verify", "restore"], do: :ok

  defp execute("verify", %{delivery: %{"active" => _}} = image, cfg) do
    case DeliveryCheck.verify(image, cfg) do
      :ok -> Delivery.record(image, %{"verification" => "ok", "state" => "delivered", "error" => nil})
      {:error, reason} -> failed(image, to_string(reason))
    end

    :ok
  end

  defp execute("restore", %{delivery: %{"active" => _}} = image, cfg) do
    case DeliveryCheck.restore(image, cfg) do
      :ok -> Delivery.record(image, %{"restored" => true})
      {:error, _} -> failed(image, "restore")
    end

    :ok
  end

  defp execute(_, _, _), do: :ok

  defp reprocess(image) do
    if is_nil(Brando.CDN.pending_upload_priority(image)) and not Images.Processing.processing_queued?(image) do
      {:ok, _} = Images.Processing.queue_processing(image, :system, [], silent: true, background: true)
    end

    :ok
  end

  defp failed(image, error),
    do: Delivery.record(image, %{"state" => "failed", "verification" => "failed", "error" => error})
end
