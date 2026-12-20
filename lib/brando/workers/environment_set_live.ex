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

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"environment_id" => environment_id} = args} = job) do
    environment = Registry.get_environment(environment_id)

    cond do
      Map.has_key?(args, "review") and not reviewed_target?(environment, args) ->
        Environments.cancel_stale_review(job)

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
    opts = [creator_id: args["creator_id"], note: args["note"], review: args["review"]]

    case Environments.set_live(environment, opts) do
      {:ok, _} ->
        :ok

      {:error, :forbidden} when is_map_key(args, "review") ->
        Environments.cancel_unauthorized(job, :set_live, environment)

      {:error, :stale_review} ->
        Environments.cancel_stale_review(job)

      {:error, :environment_not_found} when is_map_key(args, "review") ->
        Environments.cancel_stale_review(job)

      # A busy review consumes one of the existing attempts. Oban runs
      # perform/1 from the start and rechecks the actor and review.
      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.hours(2)
end
