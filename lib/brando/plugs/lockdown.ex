defmodule Brando.Plug.Lockdown do
  @attempts_per_window 10
  @attempt_window :timer.minutes(15)

  @moduledoc """
  Protects the public site while a site administrator has switched on
  password protection in Configuration → Utilities.

  While locked, visitors are redirected to `lockdown_path(conn, :index)`,
  which `mix brando.gen.site` routes to `YourWeb.CMS.LockdownController` at
  `/coming-soon`. Users with access to the admin, the admin's live preview,
  shared preview links (`/__p__/…`), build previews on a static site's
  preview host (`Brando.SSG.PreviewHost`) and visitors who have entered the
  password are let through.

  ## Example

  ```elixir
      plug Brando.Plug.Lockdown
  ```

  The plug needs the session fetched, so it goes in a pipeline after
  `:browser`. `mix brando.gen.site` puts it in the `:brando_site` pipeline.

  ## Configure

      config :brando,
        lockdown_password: System.get_env("LOCKDOWN_PASSWORD")

  An administrator needs a configured password to enable the switch.
  Existing `lockdown: true` configuration protects every site independently
  until `lockdown_until` (indefinitely when omitted). Signed build requests
  render the actual pages. Files served before the router are outside the plug.

  You can also add the password as a query string to set a cookie that allows browsing.

  `https://website/?key=<pass>`

  Wrong password attempts are limited to #{@attempts_per_window} per client address in
  #{div(@attempt_window, 60_000)} minutes (`password?/2`, which the lockdown
  page's controller calls), so the password cannot be guessed by trying
  many. The address is the client's, also behind a trusted reverse proxy
  (`Brando.ClientIP`).
  """
  @behaviour Plug

  import Phoenix.Controller, only: [redirect: 2]
  import Plug.Conn, only: [halt: 1]

  alias Brando.Authorization.Engine
  alias Brando.Authorization.Scope
  alias Brando.Sites.Lockdown, as: SiteLock
  alias Brando.SSG.Context
  alias Brando.Tenant
  alias Brando.Users

  def init(options), do: options

  def call(conn, _) do
    # The generated router runs this plug before CMS.SiteContext.
    conn = if Tenant.enabled?(), do: Brando.Plug.Tenant.call(conn, []), else: conn

    cond do
      conn.halted or Context.build_request?(conn) -> conn
      preview?(conn) -> conn
      Tenant.enabled?() and is_nil(site(conn)) -> conn |> Plug.Conn.send_resp(404, "Not found") |> halt()
      true -> check_access(conn, site(conn))
    end
  end

  defp preview?(conn) do
    conn.private[:brando_live_preview] == true or
      conn.private[:brando_preview_host] == true or
      match?(["__p__", _key], conn.path_info)
  end

  defp site(conn), do: conn.assigns[:current_site]

  defp check_access(conn, site) do
    case SiteLock.id(site && site.id) do
      nil -> if SiteLock.configured?(), do: allowed?(conn, site, configured_grant(site)), else: conn
      lock_id -> allowed?(conn, site, lock_id)
    end
  end

  @doc """
  Remembers a successful password check on the lockdown page. A visitor's
  grant is local to this site and ends when its administrator lifts the lock.
  """
  def authorize_session(conn) do
    site = site(conn)
    grant = SiteLock.id(site && site.id) || configured_grant(site)
    remember(conn, grant)
  end

  # Keep the standalone session value issued by earlier controllers.
  defp configured_grant(nil), do: true
  defp configured_grant(site), do: "site:#{site.id}"

  defp remember(conn, grant) do
    conn
    |> Plug.Conn.configure_session(renew: true)
    |> Plug.Conn.put_session(:lockdown_authorized, grant)
  end

  @doc """
  The configured `lockdown_password`, or nil when there is none: an unset or
  empty password lets no visitor in by password.
  """
  @spec password() :: String.t() | nil
  defdelegate password(), to: SiteLock

  @doc """
  Whether `given` is the configured `lockdown_password`, with no limit on
  attempts. Use `password?/2` for what a visitor sent.
  """
  @deprecated "Use password?/2, which limits a visitor's attempts"
  @spec password?(term()) :: boolean()
  def password?(given) do
    case password() do
      nil -> false
      password -> is_binary(given) and Plug.Crypto.secure_compare(given, password)
    end
  end

  @doc """
  Whether `given`, sent by the visitor at `conn`, is the configured
  `lockdown_password`. A wrong one counts against the visitor's address (an
  IPv6 one by its /64); after #{@attempts_per_window} in #{div(@attempt_window, 60_000)} minutes, even
  the right password is refused there until the window ends. The right
  password costs nothing, so people sharing an address and a key link are
  not locked out.
  """
  @spec password?(Plug.Conn.t(), term()) :: boolean()
  def password?(%Plug.Conn{} = conn, given) do
    bucket = {__MODULE__, conn |> Brando.ClientIP.from_conn() |> Brando.ClientIP.rate_key()}

    # Counted before the comparison, so a burst of guesses cannot all pass
    # one check; the right password takes its count back.
    with true <- password() != nil,
         :ok <- Brando.RateLimit.hit(bucket, @attempts_per_window, @attempt_window),
         true <- password?(given) do
      Brando.RateLimit.undo(bucket, @attempt_window)
      true
    else
      _ -> false
    end
  end

  defp allowed?(conn, site, grant) do
    # A custom pipeline can run before the browser's :fetch_session.
    conn = if conn.private[:plug_session_fetch], do: Plug.Conn.fetch_session(conn), else: conn
    session = conn.private[:plug_session] || %{}

    cond do
      admin?(session["user_token"], site) ->
        conn

      session["lockdown_authorized"] == grant ->
        conn

      key(conn) != nil and password?(conn, key(conn)) ->
        remember(conn, grant)

      true ->
        conn
        # The static builder must never follow this redirect into the visitor form.
        |> Plug.Conn.put_resp_header("x-brando-lockdown", "1")
        |> redirect(to: Brando.helpers().lockdown_path(conn, :index))
        |> halt()
    end
  end

  defp key(%{query_params: %{"key" => key}}), do: key
  defp key(_conn), do: nil

  # A session on another site does not grant access to this one.
  defp admin?(token, site) when is_binary(token) do
    case Users.get_user_by_session_token(token) do
      nil -> false
      user -> backend_access?(user, site)
    end
  end

  defp admin?(_token, _site), do: false

  defp backend_access?(user, nil), do: not Engine.enabled?() or Engine.can?(Scope.standalone(user), :access, :backend)

  defp backend_access?(user, site) do
    if Tenant.mode() == :multi or Engine.enabled?(), do: Tenant.Access.can_access?(user, site), else: true
  end
end
