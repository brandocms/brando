defmodule Brando.Sites.Lockdown do
  @moduledoc """
  A public site's admin lock. The row exists only while the switch is on.
  Its id identifies this lock for visitors' sessions. Nothing is copied with
  an environment, and the visitor password stays in runtime configuration.

  The earlier application-wide lock remains independent. Its expiry never
  releases a lock an administrator set.
  """
  use Ecto.Schema

  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization.{Engine, Scope}
  alias Brando.Repo
  alias Brando.Sites.Site
  alias Brando.Tenant
  alias Brando.Tenant.Access
  alias Brando.Users.User

  @schema_prefix "public"
  schema "site_lockdowns" do
    belongs_to :site, Site
  end

  @doc "The current lock id, or nil. A standalone site has no registry id."
  def id(site_id), do: Repo.one(from lock in locks(site_id), select: lock.id)

  defp locks(nil), do: from(lock in __MODULE__, where: is_nil(lock.site_id))
  defp locks(site_id), do: from(lock in __MODULE__, where: lock.site_id == ^site_id)

  def password do
    case Brando.config(:lockdown_password) do
      password when is_binary(password) -> if String.trim(password) != "", do: password
      _ -> nil
    end
  end

  def configured? do
    Brando.config(:lockdown) not in [nil, false] and
      case Brando.config(:lockdown_until) do
        nil -> true
        until -> DateTime.after?(until, DateTime.utc_now())
      end
  end

  @doc "What the administrator can control, with no password in the result."
  def settings(scope) do
    case authorize(scope) do
      {:ok, site} ->
        %{
          enabled?: id(scope.site_id) != nil,
          static?: match?(%Site{delivery_mode: :static}, site),
          wired?: wired?(),
          password?: password() != nil,
          configured?: configured?()
        }

      {:error, :forbidden} ->
        nil
    end
  end

  @doc "Set the switch in the server-resolved workspace, checking authority and delivery again."
  def set_enabled(%Scope{} = scope, enabled?) when is_boolean(enabled?) do
    with {:ok, site} <- authorize(scope) do
      cond do
        not enabled? ->
          Repo.delete_all(locks(scope.site_id))
          :ok

        match?(%Site{delivery_mode: :static}, site) ->
          {:error, :static}

        not wired?() ->
          {:error, :not_wired}

        is_nil(password()) ->
          {:error, :no_password}

        true ->
          Repo.insert!(%__MODULE__{site_id: scope.site_id}, on_conflict: :nothing)
          :ok
      end
    end
  end

  defp wired? do
    router = Brando.router()

    Code.ensure_loaded?(router) and function_exported?(router, :__brando_lockdown__?, 0) and
      router.__brando_lockdown__?() and Code.ensure_loaded?(Brando.helpers()) and
      function_exported?(Brando.helpers(), :lockdown_path, 2)
  end

  # A missing site in a tenant installation is never the standalone site.
  defp authorize(%Scope{user_id: user_id} = scope) when is_integer(user_id) do
    with {:ok, site} <- workspace(Tenant.mode(), scope),
         true <- administrator?(scope, site) do
      {:ok, site}
    else
      _ -> {:error, :forbidden}
    end
  end

  defp authorize(_scope), do: {:error, :forbidden}

  defp workspace(:none, %Scope{kind: :standalone, site_id: nil}), do: {:ok, nil}

  defp workspace(mode, %Scope{kind: :site, site_id: id}) when mode in [:single, :multi] and is_integer(id) do
    with %Site{status: :active} = site <- Repo.get(Site, id),
         true <- mode == :multi or site.key == Brando.config(:site_key) do
      {:ok, site}
    end
  end

  defp workspace(_mode, _scope), do: :error

  defp administrator?(scope, site) do
    if Engine.enabled?() do
      permissions = Engine.snapshot(scope)

      Engine.can?(permissions, :update, :utilities) and
        (is_nil(site) or Engine.can?(permissions, :update, :environments))
    else
      case Access.legacy_standing(scope.user_id, nil) do
        {role, true} -> legacy_admin?(%User{id: scope.user_id, role: role}, site)
        _ -> false
      end
    end
  end

  # The menu has the current account. A save passes the freshly read role above.
  @doc false
  def legacy_admin?(%{role: role} = user, site) when role in [:admin, :superuser, :editor] do
    if Tenant.mode() == :multi,
      do: not is_nil(site) and Access.can_manage?(user, site),
      else: role in [:admin, :superuser]
  end

  def legacy_admin?(_user, _site), do: false
end
