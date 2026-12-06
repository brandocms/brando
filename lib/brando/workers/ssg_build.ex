defmodule Brando.Worker.SSGBuild do
  @moduledoc """
  Builds one versioned static artifact under a named tenant environment.

  The build reports to its creator as `BrandoAdmin.Work` under
  `work_key/1`: queued (`Brando.SSG.Builds.request_build/3`), building with
  its count of pages, then ready, deployed or failed. Its deploys and
  rollbacks (`Brando.Worker.SSGDeploy`) report under the same key. The work
  is global: builds belong to no one site's admin.

  A build with `auto_deploy` owes its deploy once it is ready: an attempt
  that finds it ready, its deploy neither done nor given up, deploys it (the
  one before stopped in between). The deploy is skipped when a build that
  started later is the deployed one by then, or when the build's Markdown
  publication was superseded, and the build then owes nothing. A failed
  build, and a deploy that failed, are recorded and told to the
  environment's `failed_job` routes (`Brando.SSG.Publishing`).
  """

  use Oban.Worker, queue: :ssg_builds, max_attempts: 3, unique: [period: :infinity, fields: [:args]]
  use Gettext, backend: Brando.Gettext

  alias Brando.SSG.Build
  alias Brando.SSG.Builds
  alias Brando.SSG.ContentChanges
  alias Brando.SSG.Deploy
  alias Brando.SSG.Publishing
  alias Brando.SSG.SSH
  alias Brando.SSG.TargetReview
  alias BrandoAdmin.Work

  require Logger

  # A build waits behind the one before it on the serial queue
  @queued_timeout to_timeout(hour: 1)

  @doc "The `BrandoAdmin.Work` key a build, its deploys and rollbacks report under."
  @spec work_key(pos_integer()) :: String.t()
  def work_key(build_id), do: "static:#{build_id}"

  @doc """
  Reports a build as queued to its creator, before its job is queued: the
  job may run, and report, as soon as it is committed. Not inside a
  caller's transaction, which may still roll the build back.
  """
  @spec report_queued(Build.t()) :: :ok
  def report_queued(%Build{} = build) do
    report(build, fn user, key ->
      Work.start(user, key, gettext("Static build %{version} is queued", version: build.version),
        global: true,
        timeout: @queued_timeout
      )
    end)
  end

  @doc "Reports a build as failed to its creator: its job could not be queued, or the build failed."
  @spec report_failed(Build.t()) :: :ok
  def report_failed(%Build{} = build) do
    report(build, &Work.fail(&1, &2, gettext("Static build %{version} failed", version: build.version), global: true))
  end

  @doc """
  Marks a build's job for its creator's `BrandoAdmin.Work`. The job reports
  its own progress and outcome; tracked, a job Oban gives up on (killed at
  its timeout three times) ends the work as failed. A job lost with its node
  says nothing: its work times out.
  """
  @spec track(Ecto.Changeset.t(), Build.t()) :: Ecto.Changeset.t()
  def track(changeset, %Build{creator_id: nil}), do: changeset

  def track(changeset, %Build{} = build) do
    Work.track(changeset, build.creator_id, work_key(build.id),
      finish: false,
      failed:
        Work.in_locale(build.creator_id, fn -> gettext("Static build %{version} failed", version: build.version) end),
      timeout: @queued_timeout,
      global: true
    )
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"build_id" => build_id} = args}) do
    case Builds.get_build(build_id) do
      %Build{} = build -> perform_build(build, args)
      nil -> {:cancel, :build_not_found}
    end
  end

  defp perform_build(%Build{status: :ready, auto_deploy: true, deploy_failed_at: nil} = build, _args),
    do: deploy_owed(build)

  defp perform_build(%Build{site: %{status: status}} = build, _args) when status != :active,
    do: cancel_unbuildable(build, :site_not_active)

  # Switched to dynamic since it was queued or scheduled: nothing to build
  # for, and an automatic deploy would still copy to the static host
  defp perform_build(%Build{site: %{delivery_mode: mode}, status: status} = build, _args)
       when mode != :static and status in [:queued, :building],
       do: cancel_unbuildable(build, :site_not_static)

  defp perform_build(%Build{environment: nil} = build, _args), do: cancel_unbuildable(build, :environment_not_found)

  defp perform_build(%Build{status: status} = build, args) when status in [:queued, :building],
    do: run_with_recorded_set(build, args)

  defp perform_build(%Build{status: status}, _args) when status in [:ready, :deployed, :archived], do: :ok
  defp perform_build(%Build{status: :failed}, _args), do: {:cancel, :build_already_failed}
  defp perform_build(%Build{}, _args), do: {:cancel, :build_not_queued}

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(30)

  defp run_with_recorded_set(build, args) do
    case deleted_asset_set(build, args) do
      nil -> authorize_and_run(build)
      asset_set_id -> cancel_failed(build, {:asset_set_deleted, asset_set_id})
    end
  end

  # The set the build recorded, when it is gone: deleting a set clears the
  # build's `asset_set_id`, but not the job's. A job queued without the key
  # has only the build's row to go by.
  defp deleted_asset_set(%Build{asset_set_id: id, asset_set: %{id: id}}, _args) when is_integer(id), do: nil

  defp deleted_asset_set(%Build{asset_set_id: id}, _args) when is_integer(id), do: id

  defp deleted_asset_set(%Build{}, %{"asset_set_id" => id}) when is_integer(id), do: id
  defp deleted_asset_set(%Build{}, _args), do: nil

  defp authorize_and_run(build) do
    case Brando.Authorization.Operations.authorize(%{id: build.creator_id}, :build, :publishing, build.site_id) do
      :ok -> run_build(build)
      {:error, reason} -> cancel_unbuildable(build, reason)
    end
  end

  # A build that is ready stays ready: a problem in or before its deploy is
  # a failed deploy. One raised goes to Oban, whose retry deploys what the
  # build owes, and which records the deploy as given up after the last.
  defp run_build(build) do
    case build_ready(build) do
      {:ok, ready} -> deploy_and_finish(ready)
      {:error, reason, result} -> fail_build(build, reason, result)
      {:error, reason} -> fail_build(build, reason, %{})
    end
  end

  defp build_ready(build) do
    report(build, fn user, key ->
      Work.update(user, key, gettext("Building static version %{version}", version: build.version), global: true)
    end)

    with {:ok, building} <-
           Builds.update(build, %{
             status: :building,
             started_at: build.started_at || ContentChanges.now(),
             build_log: build.build_log <> log_line(build_start_message(build))
           }),
         result <- call_builder(building) do
      finish_build(building, result)
    end
  rescue
    exception -> {:error, {:exception, Exception.message(exception)}}
  end

  # A retry, or an attempt after one that stopped once the build was ready
  defp deploy_owed(%Build{site: %{status: status}} = build) when status != :active,
    do: record_deploy_failure(build, :site_not_active)

  defp deploy_owed(%Build{environment: nil} = build), do: record_deploy_failure(build, :environment_not_found)
  defp deploy_owed(build), do: deploy_and_finish(build)

  defp deploy_and_finish(ready) do
    case maybe_deploy(ready) do
      {:ok, final} ->
        finish(final)

      {:error, reason} when reason in [:superseded, :markdown_publication_superseded] ->
        {:ok, ready} =
          Builds.update(ready, %{auto_deploy: false, build_log: ready.build_log <> log_line(skipped_message(reason))})

        finish(ready)

      {:error, reason} ->
        record_deploy_failure(ready, reason)
    end
  end

  defp skipped_message(:superseded), do: "Not deployed: a build that started later was deployed meanwhile"

  defp skipped_message(:markdown_publication_superseded),
    do: "Not deployed: its Markdown publication was superseded by a newer build or a change to the source"

  defp finish(build) do
    :ok = prune_and_log(build)
    report(build, &Work.finish(&1, &2, ready_message(build), global: true))
    :ok
  end

  defp call_builder(build) do
    builder = Application.get_env(:brando, :ssg_builder, Brando.SSG)

    builder.build(build.site, build.environment,
      output_path: build.build_path,
      asset_set: build.asset_set,
      progress: fn
        {:rendering, processed, total, _url}
        when processed == 1 or processed == total or rem(processed, 10) == 0 ->
          Builds.record_progress(build.id, processed - 1, total)

          if build.creator_id,
            do: Work.update(build.creator_id, work_key(build.id), nil, done: processed - 1, total: total, global: true)

        _event ->
          :ok
      end
    )
  end

  defp finish_build(build, {:ok, result}) do
    now = DateTime.utc_now()

    Builds.update(build, %{
      status: :ready,
      built_at: now,
      file_count: result.file_count,
      total_size: result.total_size,
      url_count: result.url_count,
      processed_urls: result.processed_urls,
      failed_urls: result.failed_urls,
      build_log: build.build_log <> notes_log(result) <> log_line("Build completed with #{result.file_count} files")
    })
  end

  defp finish_build(_build, {:error, reason, result}), do: {:error, reason, result}
  defp finish_build(_build, {:error, reason}), do: {:error, reason}
  defp finish_build(_build, result), do: {:error, {:invalid_builder_result, result}}

  defp maybe_deploy(%Build{auto_deploy: true} = build),
    do: Deploy.deploy(build, creator_id: build.creator_id, unless_superseded: true)

  defp maybe_deploy(build), do: {:ok, build}

  defp prune_and_log(%Build{site: site, deploy_config: config} = build) do
    case Deploy.prune(site, config["retention_count"] || 10) do
      {:ok, _pruned} ->
        :ok

      :skipped ->
        Logger.info("Skipped pruning the builds of site #{site.key}: a deploy or rollback holds its lock")
        Builds.append_log(build, "Artifact pruning skipped: a deploy or rollback was running; the next build prunes")
        :ok

      {:error, reason} ->
        Builds.append_log(build, "Artifact pruning failed: #{inspect(reason)}")
        :ok
    end
  end

  defp record_deploy_failure(build, reason) do
    Builds.append_log(build, automatic_deploy_log(reason))
    Publishing.deploy_failed(build)

    report(build, fn user, key ->
      Work.fail(user, key, gettext("Static build %{version} is ready, but deployment failed", version: build.version),
        global: true
      )
    end)

    # The build is done; another attempt would not deploy it
    {:cancel, {:deploy_failed, reason}}
  end

  # As the deploy job logs it (`Brando.Worker.SSGDeploy`): what a remote host
  # said is escaped and cut
  defp automatic_deploy_log({:rsync_failed, _status, _output} = reason),
    do: "Automatic deployment failed: #{SSH.failure_message(reason)}"

  defp automatic_deploy_log(reason) do
    case SSH.refusal_message(reason) || TargetReview.refusal_message(reason) do
      nil -> "Automatic deployment failed: #{inspect(reason)}"
      message -> "Automatic deployment refused: #{message}"
    end
  end

  defp fail_build(build, reason, result) do
    current = Builds.get_build(build.id) || build

    attrs = %{
      status: :failed,
      built_at: DateTime.utc_now(),
      file_count: Map.get(result, :file_count, current.file_count),
      total_size: Map.get(result, :total_size, current.total_size),
      url_count: Map.get(result, :url_count, current.url_count),
      # What was written, so the build history says how many failed
      processed_urls: Map.get(result, :built_urls, Map.get(result, :processed_urls, current.processed_urls)),
      failed_urls: Map.get(result, :failed_urls, current.failed_urls),
      build_log: current.build_log <> notes_log(result) <> log_line("Build failed: #{failure_message(reason)}")
    }

    case Builds.update(current, attrs) do
      {:ok, failed} ->
        report_failed(failed)
        Publishing.notify_failed(failed, :build)
        {:error, reason}

      {:error, changeset} ->
        {:error, {:persist_build_failure_failed, reason, changeset}}
    end
  end

  # Failed for good: another attempt would find the same
  defp cancel_failed(build, reason) do
    case fail_build(build, reason, %{}) do
      {:error, ^reason} -> {:cancel, reason}
      error -> error
    end
  end

  defp failure_message({:asset_set_deleted, asset_set_id}) do
    "The asset set this build was queued with (##{asset_set_id}) was deleted before the build ran. " <>
      "Nothing was built or published; queue a new build."
  end

  # A job runs on whichever node takes it, and passes no other origin
  defp failure_message({:no_http_listener, endpoint}) do
    "#{inspect(endpoint)} has no HTTP listener on #{node()}, the node that ran the build. " <>
      "Static builds must run on a node that serves the endpoint."
  end

  defp failure_message(reason), do: Brando.SSG.error_message(reason)

  defp ready_message(%Build{status: :deployed, version: version}),
    do: gettext("Static build %{version} is deployed", version: version)

  defp ready_message(%Build{version: version}), do: gettext("Static build %{version} is ready", version: version)

  # In the creator's language: the job has none of its own
  defp report(%Build{creator_id: nil}, _fun), do: :ok

  defp report(%Build{} = build, fun) do
    creator = if match?(%Brando.Users.User{}, build.creator), do: build.creator, else: build.creator_id
    Work.in_locale(creator, fn -> fun.(build.creator_id, work_key(build.id)) end)
    :ok
  end

  defp cancel_unbuildable(build, reason) do
    with {:ok, failed} <-
           Builds.update(build, %{
             status: :failed,
             built_at: DateTime.utc_now(),
             build_log: build.build_log <> log_line("Build cancelled: #{cancel_message(reason)}")
           }),
         do: Publishing.notify_failed(failed, :build)

    report(build, fn user, key ->
      Work.fail(user, key, gettext("Static build %{version} was cancelled", version: build.version), global: true)
    end)

    {:cancel, reason}
  end

  defp cancel_message(:site_not_static),
    do: "the site's delivery is no longer static, so nothing was built or deployed"

  defp cancel_message(reason), do: inspect(reason)

  # What the build skipped without failing (`Brando.SSG.build/3`'s `:notes`)
  defp notes_log(result), do: result |> Map.get(:notes, []) |> Enum.map_join(&log_line/1)

  defp log_line(message) do
    timestamp = Calendar.strftime(DateTime.utc_now(), "%Y-%m-%d %H:%M:%S UTC")
    "[#{timestamp}] #{message}\n"
  end

  defp build_start_message(%Build{status: :building}), do: "Build restarted after an interrupted attempt"
  defp build_start_message(%Build{}), do: "Build started"
end
