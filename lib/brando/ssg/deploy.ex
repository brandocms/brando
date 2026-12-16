defmodule Brando.SSG.Deploy do
  @moduledoc """
  Deploys and rolls back persistent SSG artifacts.

  This is deliberately separate from Florist's OTP release deployment. A
  rollback here republishes an older static artifact; it does not switch the
  running Phoenix release or mutate its ephemeral `priv/static` directory.

  With the strategy `local` nothing is copied: a deploy or rollback records
  the build as the site's published build (`Brando.Sites.Site`'s
  `:published_build`) in the transaction that marks it deployed, and every
  node's registry cache learns of it once that commits, so the site's host
  answers from it on the next request (`Brando.SSG.LocalDelivery`).
  """

  import Ecto.Query, only: [from: 2]

  alias Brando.Repo
  alias Brando.Sites.DeployConfig
  alias Brando.Sites.Site
  alias Brando.SSG.Build
  alias Brando.SSG.BuildPath
  alias Brando.SSG.Builds
  alias Brando.SSG.Publishing
  alias Brando.SSG.TargetReview
  alias Brando.Tenant.Lock
  alias Brando.Webhooks.Client
  alias Brando.Webhooks.URLGuard
  alias Brando.Webhooks.Webhook

  require Logger

  @public_opts [prefix: "public"]

  @doc """
  Deploys a ready or archived build using its snapshotted configuration.
  With `only_if_deployed: true`, only while it is still the site's deployed
  build once the deploy lock is held (`{:error, :build_no_longer_deployed}`).
  With `unless_superseded: true`, not when the site's deployed build started
  later than this one by then (`{:error, :superseded}`): an automatic deploy,
  or one from the Publish button, does not put older content back online.
  """
  @spec deploy(Build.t(), keyword()) :: {:ok, Build.t()} | {:error, term()}
  def deploy(%Build{} = build, opts \\ []) do
    Brando.Authorization.Operations.run(:deploy, :publishing, build.site_id, opts, fn ->
      Lock.with(deploy_lock(build.site_id), fn -> deploy_locked(build.id, opts) end)
      |> notify_webhook(opts)
    end)
  end

  @doc "Redeploys an older artifact and makes it the site's current static release."
  @spec rollback(Site.t(), Build.t(), keyword()) :: {:ok, Build.t()} | {:error, term()}
  def rollback(site, build, opts \\ [])

  def rollback(%Site{id: site_id}, %Build{site_id: site_id} = build, opts) do
    deploy(build, Keyword.put(opts, :event, :rollback))
  end

  def rollback(%Site{}, %Build{}, _opts), do: {:error, :build_belongs_to_another_site}

  @doc """
  Prunes old ready, archived, and failed artifact directories while retaining
  history rows. The build the installation serves itself (`:published_build`)
  is never pruned: the builds are chosen and removed holding the lock a deploy
  or rollback holds, so one that publishes an archived build waits, or finds
  it pruned and is refused. While a deploy or rollback holds it, on any node,
  nothing is pruned and this returns `:skipped`: the next build prunes.
  """
  @spec prune(Site.t(), pos_integer()) :: {:ok, [Build.t()]} | :skipped | {:error, term()}
  def prune(%Site{} = site, keep) when is_integer(keep) and keep > 0 do
    case Lock.try_with(deploy_lock(site.id), fn -> prune_locked(site, keep) end) do
      :busy -> :skipped
      result -> result
    end
  end

  def prune(%Site{}, keep), do: {:error, {:invalid_retention_count, keep}}

  defp deploy_lock(site_id), do: Lock.deploy_key(site_id)

  # The published version is read under the lock, in the query that chooses
  defp prune_locked(site, keep) do
    published =
      from(s in Site, where: s.id == ^site.id and not is_nil(s.published_build), select: s.published_build)

    candidates =
      from(build in Build,
        where:
          build.site_id == ^site.id and build.status in [:ready, :archived, :failed] and
            is_nil(build.pruned_at) and
            build.version not in subquery(published),
        order_by: [desc: build.build_number],
        offset: ^keep
      )
      |> Repo.all(@public_opts)

    candidates
    |> Enum.reduce_while({:ok, []}, fn build, {:ok, pruned} ->
      with :ok <- remove_build_path(site, build),
           {:ok, updated} <- Builds.update(build, %{pruned_at: DateTime.utc_now()}) do
        {:cont, {:ok, [updated | pruned]}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, pruned} -> {:ok, Enum.reverse(pruned)}
      error -> error
    end
  end

  defp deploy_locked(build_id, opts) do
    build = Builds.get_build(build_id)

    with %Build{} <- build,
         true <- build.site.status == :active,
         :ok <- still_static(build.site),
         true <- build.status in [:ready, :deployed, :archived],
         :ok <- still_deployed(build, opts),
         :ok <- still_reviewed(build, opts),
         :ok <- not_superseded(build, opts),
         true <- managed_build_path?(build),
         true <- is_nil(build.pruned_at) and File.dir?(build.build_path),
         {:ok, deployed} <-
           Brando.MarkdownSources.Publication.guard_deploy(build, fn -> deploy_and_mark(build, opts) end) do
      {:ok, deployed}
    else
      nil -> {:error, :build_not_found}
      false -> {:error, :build_not_deployable}
      {:error, _reason} = error -> error
    end
  end

  defp still_deployed(%Build{status: status}, opts) do
    if opts[:only_if_deployed] && status != :deployed, do: {:error, :build_no_longer_deployed}, else: :ok
  end

  # An intervening rollback to an older version also invalidates a review.
  # The key being present with nil means the first publication was reviewed.
  defp still_reviewed(build, opts) do
    case Keyword.fetch(opts, :expected_deployed_id) do
      :error ->
        :ok

      {:ok, expected} ->
        deployed = Builds.deployed_build(build.site_id)

        cond do
          Publishing.review_access(build.site, %{id: opts[:creator_id]}) != :deploy -> {:error, :forbidden}
          build.status != :ready or (deployed && deployed.id) != expected -> {:error, :stale_review}
          BuildPath.retained_files(build.site, build) == :error -> {:error, :stale_review}
          true -> :ok
        end
    end
  end

  defp not_superseded(build, opts) do
    if opts[:unless_superseded] do
      later =
        from(other in Build,
          where:
            other.site_id == ^build.site_id and other.status == :deployed and other.id != ^build.id and
              coalesce(other.started_at, other.inserted_at) > ^(build.started_at || build.inserted_at)
        )

      if Repo.repo().exists?(later, @public_opts), do: {:error, :superseded}, else: :ok
    else
      :ok
    end
  end

  # Read under the deploy lock, which a change of delivery takes too
  # (`Brando.Tenant.Setup.update_delivery/4`): a site switched to dynamic
  # while this build waited gets nothing copied or published
  defp still_static(%Site{delivery_mode: :static}), do: :ok
  defp still_static(%Site{}), do: {:error, :site_not_static}

  defp deploy_and_mark(build, opts) do
    with :ok <- made_for_current_delivery(build),
         {:ok, notes} <- build |> run_strategy(opts) |> with_notes(),
         do: mark_deployed(build, notes)
  end

  # Lines a strategy has for the build log
  defp with_notes(:ok), do: {:ok, []}
  defp with_notes(result), do: result

  # A build carries the config it was made with: one made for a static host
  # would copy there, and archive the build the installation serves, while
  # the site's host kept answering from it. The reverse is `deploy_local/1`'s.
  defp made_for_current_delivery(%Build{deploy_config: config, site: site}) do
    if config["strategy"] not in [nil, "local"] and Site.local_delivery?(site),
      do: {:error, :build_made_for_another_delivery},
      else: :ok
  end

  defp run_strategy(%Build{deploy_config: config} = build, opts) do
    case config["strategy"] do
      "rsync" -> deploy_rsync(build, config["target"], opts)
      "s3" -> deploy_s3(build, config["target"], opts)
      "local" -> deploy_local(build)
      "cloudflare_pages" -> {:error, :cloudflare_pages_not_implemented}
      nil -> {:error, :deploy_strategy_not_configured}
      strategy -> {:error, {:unsupported_deploy_strategy, strategy}}
    end
  end

  # Nothing to copy: `mark_deployed/1` records the build as published. Only
  # while the site is still served by the installation, as a build carries
  # the config it was made with.
  defp deploy_local(%Build{site: site}) do
    cond do
      not DeployConfig.local_delivery_allowed?() -> {:error, :local_delivery_disabled}
      not Site.local_delivery?(site) -> {:error, :local_delivery_not_configured}
      true -> :ok
    end
  end

  defp deploy_rsync(_build, target, _opts) when target in [nil, ""],
    do: {:error, :deploy_target_not_configured}

  # With the site's own key and accepted host keys (`Brando.SSG.SSH`), and
  # deleting only what Brando uploaded or an admin confirmed
  # (`Brando.SSG.TargetReview`), all read when the deploy runs; the port is
  # the build's, 22 for a build from before the port
  defp deploy_rsync(build, target, opts) do
    # The build carries the config it was made with, which may predate the
    # check on save; the site's allowed targets are read afresh with the build
    case DeployConfig.check_rsync_target(target, build.site) do
      :ok ->
        port = build.deploy_config["port"] || 22

        case TargetReview.deploy(build, target, port, opts) do
          {:error, :host_key_not_accepted} -> {:error, unaccepted_host(build.site, target, port)}
          result -> result
        end

      {:error, :lookup_failed} ->
        {:error, :deploy_target_lookup_failed}

      {:error, :invalid} ->
        {:error, :invalid_deploy_target}
    end
  rescue
    exception -> {:error, {:rsync_failed, Exception.message(exception)}}
  end

  # A host accepted for the site's settings is no help to a build made for others
  defp unaccepted_host(%Site{deploy_config: config}, target, port) do
    if match?(%DeployConfig{target: ^target}, config) and (config.port || 22) == port,
      do: :host_key_not_accepted,
      else: :build_target_changed
  end

  defp deploy_s3(_build, target, _opts) when target in [nil, ""],
    do: {:error, :deploy_target_not_configured}

  defp deploy_s3(build, target, opts) do
    # The build carries the config it was made with, which may predate the
    # check on save; the site's allowed targets are read afresh with the build
    with {:ok, bucket, prefix} <- DeployConfig.s3_destination(target, build.site),
         request = Keyword.get(opts, :s3_request, &ExAws.request/1),
         {:ok, existing_keys} <- list_s3_keys(bucket, prefix, request),
         :ok <- delete_s3_keys(bucket, existing_keys, request) do
      upload_s3_files(build, bucket, prefix, request)
    else
      :error -> {:error, :invalid_deploy_target}
      {:error, _reason} = error -> error
    end
  rescue
    exception -> {:error, {:s3_upload_failed, Exception.message(exception)}}
  end

  defp upload_s3_files(build, bucket, prefix, request) do
    build.build_path
    |> regular_files()
    |> Enum.reduce_while(:ok, fn path, :ok ->
      case upload_s3_file(build, bucket, prefix, path, request) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp upload_s3_file(build, bucket, prefix, path, request) do
    key = path |> Path.relative_to(build.build_path) |> then(&Path.join(prefix, &1))
    operation = ExAws.S3.put_object(bucket, key, File.read!(path), content_type: MIME.from_path(path))

    case request.(operation) do
      {:ok, _response} -> :ok
      {:error, reason} -> {:error, {:s3_upload_failed, key, reason}}
    end
  end

  defp list_s3_keys(bucket, prefix, request, continuation_token \\ nil, keys \\ []) do
    opts =
      [prefix: s3_prefix(prefix)]
      |> then(fn opts ->
        if continuation_token, do: Keyword.put(opts, :continuation_token, continuation_token), else: opts
      end)

    operation = ExAws.S3.list_objects_v2(bucket, opts)

    case request.(operation) do
      {:ok, %{body: body}} ->
        page_keys = Enum.map(Map.get(body, :contents, []), & &1.key)
        all_keys = keys ++ page_keys

        if body[:is_truncated] in [true, "true"] and body[:next_continuation_token] do
          list_s3_keys(bucket, prefix, request, body.next_continuation_token, all_keys)
        else
          {:ok, all_keys}
        end

      {:error, reason} ->
        {:error, {:s3_list_failed, reason}}

      response ->
        {:error, {:invalid_s3_list_response, response}}
    end
  end

  defp delete_s3_keys(_bucket, [], _request), do: :ok

  defp delete_s3_keys(bucket, keys, request) do
    keys
    |> Enum.chunk_every(1_000)
    |> Enum.reduce_while(:ok, fn chunk, :ok ->
      case bucket |> ExAws.S3.delete_all_objects(chunk) |> request.() do
        {:ok, _response} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:s3_delete_failed, reason}}}
      end
    end)
  end

  defp s3_prefix(""), do: ""
  defp s3_prefix(prefix), do: String.trim_trailing(prefix, "/") <> "/"

  defp regular_files(root) do
    root
    |> Path.join("**/*")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
  end

  defp managed_build_path?(%Build{site: %Site{} = site, build_path: build_path}) do
    Path.dirname(Path.expand(build_path)) == Path.expand(Builds.build_root(site))
  end

  defp managed_build_path?(%Build{}), do: false

  defp mark_deployed(build, notes) do
    now = DateTime.utc_now()

    Repo.transaction(fn ->
      from(other in Build,
        where:
          other.site_id == ^build.site_id and other.status == :deployed and
            other.id != ^build.id
      )
      |> Repo.update_all([set: [status: :archived, updated_at: now]], @public_opts)

      publish_locally(build, now)

      case Builds.update(build, %{
             status: :deployed,
             deployed_at: now,
             build_log: build.build_log <> Enum.map_join(notes, &log_line/1) <> log_line("Artifact deployed")
           }) do
        {:ok, deployed} -> deployed
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
    |> case do
      {:ok, deployed} ->
        Builds.broadcast(deployed)
        {:ok, deployed}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # In the transaction that marks the build deployed; every node's registry
  # cache refreshes once it has committed
  defp publish_locally(%Build{deploy_config: %{"strategy" => "local"}} = build, now) do
    from(site in Site, where: site.id == ^build.site_id)
    |> Repo.update_all([set: [published_build: build.version, updated_at: now]], @public_opts)

    Brando.Tenant.Cache.invalidate()
  end

  defp publish_locally(_build, _now), do: :ok

  defp notify_webhook({:ok, build} = result, opts) do
    case build.deploy_config["webhook_url"] do
      url when is_binary(url) and url != "" ->
        event = Keyword.get(opts, :event, :deploy)
        webhook = Keyword.get(opts, :webhook, &default_webhook/2)

        payload = %{
          event: event,
          build_id: build.id,
          site_id: build.site_id,
          version: build.version,
          status: build.status
        }

        case webhook.(url, payload) do
          :ok ->
            result

          {:ok, _response} ->
            result

          # The log says what the URL is (the settings said so when saved),
          # not what answered: the status or error would map internal hosts.
          {:error, {:url, reason}} ->
            Builds.append_log(build, "Deployment webhook not sent: its URL #{Webhook.url_error(reason)}")
            result

          {:error, reason} ->
            Logger.warning("SSG deployment webhook for build #{build.id} failed: #{inspect(reason)}")
            Builds.append_log(build, "Deployment webhook failed")
            result
        end

      _not_configured ->
        result
    end
  end

  defp notify_webhook(error, _opts), do: error

  # Checked again before every delivery and posted to the address checked,
  # without following redirects (Brando.Webhooks.Client).
  defp default_webhook(url, payload) do
    case URLGuard.resolve(url) do
      {:ok, target} ->
        headers = [{"content-type", "application/json"}, {"user-agent", "Brando-SSG"}]

        case Client.post(target, headers, Jason.encode!(payload)) do
          %{status: status} when status in 200..299 -> :ok
          %{status: nil, error: error} -> {:error, error}
          %{status: status} -> {:error, {:http_status, status}}
        end

      {:error, reason} ->
        {:error, {:url, reason}}
    end
  end

  defp remove_build_path(site, build) do
    root = Builds.build_root(site) |> Path.expand()
    path = Path.expand(build.build_path)

    if Path.dirname(path) == root do
      case File.rm_rf(path) do
        {:ok, _removed} -> :ok
        {:error, reason, failed_path} -> {:error, {:prune_failed, failed_path, reason}}
      end
    else
      {:error, {:unsafe_build_path, path}}
    end
  end

  defp log_line(message) do
    timestamp = Calendar.strftime(DateTime.utc_now(), "%Y-%m-%d %H:%M:%S UTC")
    "[#{timestamp}] #{message}\n"
  end
end
