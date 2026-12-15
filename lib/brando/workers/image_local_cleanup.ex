defmodule Brando.Worker.ImageLocalCleanup do
  @moduledoc """
  Keep the local fallback for a day after publication. Re-check the
  generation, its renders and remote files before removing local files.
  """

  use Oban.Worker, queue: :image_delivery, max_attempts: 3

  import Ecto.Query, only: [from: 2]

  alias Brando.CDN
  alias Brando.Content.RenderQueue
  alias Brando.Content.RenderState
  alias Brando.Images
  alias Brando.Repo
  alias Brando.Tenant.Job, as: TenantJob

  def schedule(image), do: schedule(image, image.delivery["active"]["generation"])

  # Legacy paths are reused. Never let a deferred cleanup remove a newer
  # upload's files. Images with no dependent HTML can be removed at once.
  def flat(image, cfg, jobs) do
    cond do
      cfg.cdn.keep_local_copy -> :ok
      jobs != [] -> schedule(image, flat_version(image.id))
      Images.DeliveryInventory.shared?(image) -> :ok
      true -> CDN.remove_local_copies(image, cfg)
    end
  end

  defp flat_version(id) do
    Repo.one(from i in Images.Image, where: i.id == ^id, select: fragment("'flat:' || xmin::text"))
  end

  defp schedule(image, generation) do
    %{image_id: image.id, generation: generation}
    |> TenantJob.attach()
    |> new(schedule_in: :timer.hours(24) |> div(1000), priority: Images.Processing.bulk_priority())
    |> Oban.insert!()
  end

  # Recheck once a day for a week in total. A failed render or a retained
  # recovery copy may need an editor, and snoozes do not consume attempts.
  @max_snoozes 6

  @impl true
  def perform(job), do: TenantJob.run(job, fn -> maybe_defer(clean(job.args), job.meta) end)

  defp maybe_defer(:defer, meta) do
    if (meta["snoozed"] || 0) < @max_snoozes, do: {:snooze, 86_400}, else: :ok
  end

  defp maybe_defer(result, _), do: result

  defp clean(%{"image_id" => id, "generation" => generation}) do
    with %{cdn: true} = image <- Images.get_live_image(id),
         true <- current?(image, generation),
         false <- Images.Processing.processing_queued?(image),
         false <- Images.DeliveryInventory.shared?(image),
         {:ok, cfg} <- Images.get_config_for(image),
         %{enabled: true, keep_local_copy: false} = cdn <- Images.effective_cdn(cfg),
         cfg = %{cfg | cdn: cdn},
         :ok <- rendered(image, cdn),
         :ok <- verify(image, cfg) do
      Images.Delivery.locked(id, &remove(&1, image, generation, cfg))
    else
      {:error, _} = error -> error
      :defer -> :defer
      _ -> :ok
    end
  end

  defp current?(%{delivery: nil, id: id}, "flat:" <> _ = version), do: flat_version(id) == version

  defp current?(%{delivery: %{"active" => %{"generation" => generation}}} = image, generation) do
    image.delivery["state"] == "delivered" && !image.delivery["restored"] &&
      image.delivery["active"]["path"] == image.path
  end

  defp current?(_, _), do: false

  defp verify(%{delivery: nil} = image, cfg) do
    if Images.Delivery.versioned?(cfg), do: :keep, else: Images.DeliveryCheck.check_edge(cfg.cdn, CDN.image_keys(image))
  end

  defp verify(image, cfg), do: Images.DeliveryCheck.verify(image, cfg)

  defp dependencies(id), do: [id] |> Images.Rerender.entries() |> Images.Rerender.with_embeddings()

  defp rendered(image, cdn) do
    entries = dependencies(image.id)

    if RenderQueue.unfinished?(entries) || !RenderState.clear_for_cleanup?(entries) ||
         local_links?(entries, local_keys(image), cdn.media_url),
       do: :defer,
       else: :ok
  end

  defp remove(current, image, generation, cfg) do
    if current && current.cdn && current.delivery == image.delivery && current?(current, generation) &&
         !Images.Processing.processing_queued?(current) do
      with :ok <- rendered(current, cfg.cdn), do: CDN.remove_local_copies(local_keys(current), cfg)
    else
      :ok
    end
  end

  defp local_keys(%{delivery: nil} = image), do: CDN.image_keys(image)

  defp local_keys(image) do
    keys = image.delivery["active"]["keys"]
    # Imported flat paths can be shared by another row or environment.
    if String.starts_with?(image.path, "brando-private/"), do: ["media/" <> image.path | keys], else: keys
  end

  # A successful render can still use a local URL, as can its rollback copy.
  # Strip the known public URLs before looking for the same relative paths.
  defp local_links?(entries, keys, base) do
    urls = :binary.compile_pattern(Enum.map(keys, &Path.join(base, &1)))
    paths = :binary.compile_pattern(Enum.map(keys, &String.replace_prefix(&1, "media/", "")))

    RenderState.any_html?(entries, fn html ->
      html |> String.replace(urls, "") |> String.contains?(paths)
    end)
  end
end
