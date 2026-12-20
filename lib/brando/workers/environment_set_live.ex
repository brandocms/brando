defmodule Brando.Worker.EnvironmentSetLive do
  @moduledoc """
  Switches a scheduled environment live after creating an archive, if
  whoever scheduled it still may (`Environments.scheduler_authorized?/2`);
  otherwise cancelled, which the site's operation log records
  (`Brando.Environments.cancel_unauthorized/3`).
  """

  use Oban.Worker, queue: :environment_operations, max_attempts: 3

  alias Brando.Environments
  alias Brando.Tenant.Registry

  @doc "The environment to promote in a reviewed or ordinary switch."
  def target_id(%Oban.Job{args: %{"reviewed_environment_id" => id}}), do: id
  def target_id(%Oban.Job{args: %{"environment_id" => id}}), do: id

  @doc "Whether the job requires the review checks, even if its review is incomplete."
  def reviewed?(%Oban.Job{args: args}), do: Map.has_key?(args, "reviewed_environment_id") or Map.has_key?(args, "review")

  @impl Oban.Worker
  def perform(%Oban.Job{} = job) do
    if reviewed?(job) do
      Environments.run_reviewed_switch(job, fn -> perform_switch(job, true) end)
    else
      perform_switch(job, false)
    end
  end

  defp perform_switch(%{args: args} = job, reviewed?) do
    environment = Registry.get_environment(target_id(job))

    cond do
      reviewed? and not reviewed_target?(environment, args) ->
        Environments.cancel_review(job, :stale_review)

      is_nil(environment) ->
        {:cancel, :environment_not_found}

      Environments.scheduler_authorized?(args["creator_id"], environment.site_id) ->
        switch(job, environment)

      true ->
        Environments.cancel_unauthorized(job, :set_live, environment)
    end
  end

  defp reviewed_target?(%{site_id: site_id}, %{"site_id" => site_id, "review" => digest, "creator_id" => id}),
    do: is_binary(digest) and is_integer(id)

  defp reviewed_target?(_, _), do: false

  defp switch(%{args: args} = job, environment) do
    opts = [creator_id: args["creator_id"], note: args["note"], review: args["review"], review_job_id: job.id]

    case Environments.set_live(environment, opts) do
      {:ok, _} ->
        :ok

      {:error, :forbidden} when is_map_key(args, "review") ->
        Environments.cancel_unauthorized(job, :set_live, environment)

      {:error, reason} when reason in [:stale_review, :environment_not_found] and is_map_key(args, "review") ->
        Environments.cancel_review(job, :stale_review)

      {:error, :job_cancelled} ->
        # A refresh at cancellation may have shown the now-discarded archive.
        Environments.announce(environment.site_id)
        {:cancel, :job_cancelled}

      {:error, :review_busy} when job.attempt >= job.max_attempts ->
        Environments.cancel_review(job, :review_busy)

      # A busy review consumes one of the existing attempts. Oban runs
      # perform/1 from the start and rechecks the actor and review.
      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.hours(2)
end
