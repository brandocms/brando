defmodule Brando.Impact.Environments do
  @moduledoc """
  Compare the readable, published URL inventory of two environments of one
  dynamic site. Only the selected path runs application templates.
  """
  import Ecto.Query, only: [dynamic: 2, from: 2]

  alias Brando.Assets.{SiteAssets, SiteAssetSet, Vite}
  alias Brando.Authorization.{Boundary, Groups, Scope}
  alias Brando.Impact.{Dynamic, EnvironmentSnapshot, Page, Photos}
  alias Brando.Repo
  alias Brando.Tenant
  alias Brando.Tenant.Registry
  alias Brando.Users.{User, UserSite}

  def review(site_id, target_id, user), do: review(site_id, target_id, user, false)

  defp review(site_id, target_id, user, lock?) do
    with true <- Tenant.enabled?() and is_integer(user.id),
         %{delivery_mode: :dynamic, status: :active} = site <- Registry.get_site(site_id),
         true <- Tenant.AdminContext.allowed?(site, user),
         true <- Brando.Environments.scheduler_authorized?(user.id, site.id),
         %{live: true} = live <- Enum.find(site.environments, & &1.live),
         %{live: false} = target <- Enum.find(site.environments, &(&1.id == target_id)),
         {:ok, before} <- inventory(site, live, user, lock?),
         {:ok, proposed} <- inventory(site, target, user, lock?) do
      settings = Map.take(site, [:id, :key, :languages, :default_language])

      {:ok,
       %{
         site_id: site.id,
         before: live,
         proposed: target,
         rows: rows(before.pages, proposed.pages),
         assets_changed: before.assets != proposed.assets,
         fingerprint: Brando.Drafts.checksum({user.id, settings, before, proposed})
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :stale_review}
    end
  end

  defp rows(before, proposed) do
    paths = Enum.uniq(Map.keys(before) ++ Map.keys(proposed))

    paths
    |> Enum.map(fn path ->
      old = before[path]
      new = proposed[path]
      %{path: path, before: old, proposed: new, state: state(old, new)}
    end)
    |> Enum.sort_by(&{&1.state == :unchanged, &1.path})
  end

  defp state(nil, _), do: :added
  defp state(_, nil), do: :removed
  defp state(%{hash: hash, schema: schema}, %{hash: hash, schema: schema}), do: :unchanged
  defp state(_, _), do: :changed

  defp inventory(site, env, user, lock?) do
    within(site, env, user, fn ->
      with {:ok, pages, guard} <- EnvironmentSnapshot.read(lock?),
           {:ok, assets} <- assets(site, env) do
        {:ok,
         %{
           environment: Map.take(env, [:id, :key, :name, :domain, :redirect_hosts, :asset_set_id]),
           assets: assets,
           guard: guard,
           pages: pages
         }}
      end
    end)
  end

  defp within(site, env, user, fun) do
    Tenant.with_prefix(Tenant.prefix(site, env), fn ->
      Boundary.with_scope(Scope.site(user, site, env), fun)
    end)
  end

  defp assets(site, env) do
    set = SiteAssets.effective_set(asset_scope(site), env)

    SiteAssets.with_set(set, fn ->
      {Brando.Site.Frontend.current(), set && set.id, Page.fingerprint(Vite.Manifest.read(:app))}
    end)
  end

  defp asset_scope(site), do: if(Tenant.mode() == :multi, do: site)

  @doc """
  Hold the active selection even when there is no set yet. Environment
  overrides are protected by the caller's environment row locks.
  """
  def guard_switch!(site, env, user_id, expected) do
    scope = asset_scope(site)
    if not SiteAssets.try_lock_selection(scope), do: Repo.rollback(:review_busy)
    filter = if scope, do: dynamic([s], s.site_id == ^scope.id), else: dynamic([s], is_nil(s.site_id))

    Repo.all(from(s in SiteAssetSet, where: ^filter, order_by: s.id, select: s.id, lock: "FOR SHARE NOWAIT"),
      prefix: "public"
    )

    if check(env, user_id, expected, true) != :ok, do: Repo.rollback(:stale_review)
  end

  def check(_env, _user_id, nil), do: :ok

  def check(env, user_id, expected) do
    check(env, user_id, expected, false)
  rescue
    error in Postgrex.Error ->
      case error.postgres do
        %{code: code} when code in [:undefined_table, :undefined_column, :invalid_schema_name] -> {:error, :stale_review}
        _ -> reraise error, __STACKTRACE__
      end
  end

  defp check(env, user_id, expected, lock?) do
    with true <- is_integer(user_id),
         %User{} = user <- reviewer(user_id, env.site_id, lock?),
         {:ok, %{fingerprint: ^expected}} <- review(env.site_id, env.id, user, lock?) do
      :ok
    else
      _ -> {:error, :stale_review}
    end
  end

  defp reviewer(id, _site_id, false), do: Repo.get(User, id, prefix: "public")

  # Hold the account and the source of its authority from the final check
  # through commit. Never wait for a writer while holding the environment rows.
  defp reviewer(id, site_id, true) do
    groups? = Brando.Authorization.enabled?()
    if groups? and not Groups.try_lock_shared(), do: Repo.rollback(:review_busy)

    user = Repo.one(from(u in User, where: u.id == ^id, lock: "FOR SHARE NOWAIT"), prefix: "public")

    if not groups? and Tenant.mode() == :multi and not match?(%User{role: :superuser}, user) do
      assignment =
        from a in UserSite, where: a.user_id == ^id and a.site_id == ^site_id, select: a.id, lock: "FOR SHARE NOWAIT"

      if is_nil(Repo.one(assignment, prefix: "public")), do: Repo.rollback(:stale_review)
    end

    user
  end

  def compare(report, path, user, origin, target \\ nil) do
    with {:ok, current} <- review(report.site_id, report.proposed.id, user),
         true <- current.fingerprint == report.fingerprint,
         %{} = row <- Enum.find(current.rows, &(&1.path == path)),
         %{} = site <- Registry.get_site(report.site_id),
         photos = Photos.new(origin, user),
         {:ok, {before, photos}} <- frame(site, current.before, row.before, user, photos, target),
         {:ok, {proposed, _}} <- frame(site, current.proposed, row.proposed, user, photos, target) do
      {:ok, %{before: before, proposed: proposed}}
    else
      _ -> {:error, :stale_review}
    end
  end

  defp frame(_, _, nil, _, photos, _), do: {:ok, {nil, photos}}

  defp frame(site, env, row, user, photos, target) do
    within(site, env, user, fn ->
      with {:ok, entry} <- Dynamic.load(row.schema, row.id, user),
           true <- Brando.SEO.Markdown.published?(entry) do
        render_frame(SiteAssets.effective_set(asset_scope(site), env), entry, target, photos)
      end
    end)
  end

  defp render_frame(set, entry, target, photos) do
    SiteAssets.with_set(set, fn -> Dynamic.frame(entry, target, photos) end)
  end
end
