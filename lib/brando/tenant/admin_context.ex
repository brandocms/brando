defmodule Brando.Tenant.AdminContext do
  @moduledoc false

  alias Brando.Tenant
  alias Brando.Tenant.Access
  alias Brando.Tenant.Cache
  alias Brando.Tenant.Registry
  alias Brando.Users.User

  @site_session_key "brando_site_key"
  @environment_session_key "brando_environment_key"

  def pinned?(params),
    do: is_map(params) and (is_map_key(params, "brando_site_id") or is_map_key(params, "brando_environment_id"))

  @spec resolve(map() | :not_mounted_at_router, map(), User.t() | nil) ::
          {Brando.Sites.Site.t(), Brando.Environments.Environment.t()} | nil
  def resolve(params, session, current_user \\ nil) do
    cond do
      not Tenant.enabled?() -> nil
      pinned?(params) -> pinned_context(params, current_user)
      true -> selected_context(if(is_map(params), do: params, else: %{}), session, current_user)
    end
  end

  defp selected_context(params, session, current_user) do
    site = selected_site(params, session, current_user)
    environment_key = params[@environment_session_key] || session[@environment_session_key]

    with %{} <- site,
         %{} = environment <- selected_environment(site.key, environment_key) do
      {site, environment}
    end
  end

  # Copies share entry ids and block uids. A saved link must still name the
  # same rows in the registry, even if a key was reused or the cache is stale.
  defp pinned_context(params, user) do
    with key when is_binary(key) <- params[@site_session_key],
         %{status: :active} = site <- Registry.get_site_by_key(key),
         true <- params["brando_site_id"] == to_string(site.id),
         true <- allowed?(site, user),
         %{} = env <- Enum.find(site.environments, &(&1.key == params[@environment_session_key])),
         true <- params["brando_environment_id"] == to_string(env.id) do
      {site, env}
    else
      _ -> nil
    end
  end

  @doc "Whether this user can enter a pinned site under the installation's tenancy mode."
  def allowed?(site, user) do
    case Tenant.mode() do
      :single ->
        site.key == Brando.config(:site_key) and (not Brando.Authorization.enabled?() or Access.can_access?(user, site))

      :multi ->
        Access.can_access?(user, site)
    end
  end

  defp selected_site(params, session, current_user) do
    case Tenant.mode() do
      :single ->
        site = Cache.get_site(Brando.config(:site_key))
        if site && allowed?(site, current_user), do: site

      :multi ->
        selected_multi_site(params, session, current_user)
    end
  end

  defp selected_multi_site(params, session, %User{} = current_user) do
    requested_site =
      case params[@site_session_key] || session[@site_session_key] do
        nil -> nil
        site_key -> Cache.get_site(site_key)
      end

    case requested_site do
      site when not is_nil(site) ->
        if Access.can_access?(current_user, site), do: site, else: default_multi_site(current_user)

      nil ->
        default_multi_site(current_user)
    end
  end

  defp selected_multi_site(_params, _session, nil), do: nil

  defp default_multi_site(current_user) do
    current_user
    |> Access.list_sites()
    |> List.first()
    |> case do
      nil -> nil
      site -> Cache.get_site(site.key)
    end
  end

  defp selected_environment(site_key, nil), do: Cache.get_live_env(site_key)

  defp selected_environment(site_key, environment_key) do
    Cache.get_env(site_key, environment_key) || Cache.get_live_env(site_key)
  end
end
