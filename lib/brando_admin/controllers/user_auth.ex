defmodule BrandoAdmin.UserAuth do
  @moduledoc false
  use Gettext, backend: Brando.Gettext

  import Phoenix.Controller
  import Phoenix.LiveView, only: [connected?: 1]
  import Plug.Conn

  alias Brando.Users
  alias Brando.Users.SecurityLog
  alias Brando.Users.Throttle
  alias Brando.Users.TwoFactor

  # Make the remember me cookie valid for 60 days.
  # If you want bump or reduce this value, also change
  # the token expiry itself in UserToken.
  @max_age 60 * 60 * 24 * 60
  @remember_me_cookie "_brando_user_remember_me"
  @remember_me_options [sign: true, max_age: @max_age, same_site: "Lax"]

  @doc """
  Logs the user in.

  It renews the session ID and clears the whole session
  to avoid fixation attacks. See the renew_session
  function to customize this behaviour.

  It also sets a `:live_socket_id` key in the session,
  so LiveView sessions are identified and automatically
  disconnected on log out. The line can be safely removed
  if you are not using LiveView.
  """
  def log_in_user(conn, user, params \\ %{}, method \\ :password) do
    meta = SecurityLog.meta(conn)
    token = Users.generate_user_session_token(user, Map.put(meta, :method, method))
    user_return_to = get_session(conn, :user_return_to)

    Throttle.clear(user)
    SecurityLog.record(:login, user, meta: meta, details: %{"method" => to_string(method)})

    conn
    |> renew_session()
    |> put_token_in_session(token)
    |> maybe_write_remember_me_cookie(token, params)
    |> write_last_login(user)
    |> check_content_language(user)
    |> redirect(to: set_initial_password(conn, user) || user_return_to || signed_in_path(conn))
  end

  @doc """
  The password of `user` was right: log them in, or, when they use
  two-factor authentication or the sign-in policy requires it, start a
  sign-in that waits for its second step.

  Nothing in the waiting sign-in is a session. Its token only opens the
  code screen (or, for a user who must set two-factor authentication up,
  the setup screen), and the remember-me choice waits with it: the cookie is
  only written by `log_in_user/4`, after the second step.
  """
  def after_password(conn, user, params \\ %{}) do
    cond do
      TwoFactor.enabled?(user) -> start_pending_login(conn, user, params, "/admin/login/two-factor")
      TwoFactor.required?(user) -> start_pending_login(conn, user, params, "/admin/login/two-factor/setup")
      true -> log_in_user(conn, user, params)
    end
  end

  defp start_pending_login(conn, user, params, path) do
    token = Users.generate_pending_token(user)
    user_return_to = get_session(conn, :user_return_to)

    conn
    |> renew_session()
    |> put_session(:pending_login_token, token)
    |> put_session(:pending_login_remember_me, params["remember_me"] == "true")
    |> then(&if(user_return_to, do: put_session(&1, :user_return_to, user_return_to), else: &1))
    |> redirect(to: path)
  end

  @doc """
  The user of the sign-in in `conn`'s session that waits for its second
  step: `{user, state}` (see `Brando.Users.get_pending_login/1`), or nil.
  """
  def pending_login(conn), do: Users.get_pending_login(get_session(conn, :pending_login_token))

  @doc "Completes the waiting sign-in in `conn`'s session for `user`, after its second step."
  def complete_pending_login(conn, user, method) do
    remember_me = get_session(conn, :pending_login_remember_me)
    Users.delete_pending_token(get_session(conn, :pending_login_token))
    log_in_user(conn, user, %{"remember_me" => to_string(remember_me == true)}, method)
  end

  @doc "Ends the waiting sign-in in `conn`'s session, and sends the user back to log in with `message`."
  def abandon_pending_login(conn, message) do
    Users.delete_pending_token(get_session(conn, :pending_login_token))

    conn
    |> renew_session()
    |> put_flash(:error, message)
    |> redirect(to: "/admin/login")
  end

  defp set_initial_password(conn, %{config: %{reset_password_on_first_login: true}}),
    do: Path.join(signed_in_path(conn), "users/password")

  defp set_initial_password(_conn, _user), do: nil

  defp write_last_login(conn, user) do
    Brando.Users.set_last_login(user)
    conn
  end

  # The cookie carries the session token: over https it is never sent in
  # the clear. Plain http (a dev server) keeps it working without.
  defp maybe_write_remember_me_cookie(conn, token, %{"remember_me" => "true"}) do
    put_resp_cookie(conn, @remember_me_cookie, token, [secure: secure_cookie?(conn)] ++ @remember_me_options)
  end

  defp maybe_write_remember_me_cookie(conn, _token, _params) do
    conn
  end

  @doc false
  # Behind a proxy that ends TLS the request arrives over http, but the
  # endpoint's url says what visitors use.
  def secure_cookie?(%Plug.Conn{scheme: :https}), do: true

  def secure_cookie?(conn) do
    case conn.private[:phoenix_endpoint] do
      nil -> false
      endpoint -> endpoint.struct_url().scheme == "https"
    end
  end

  # This function renews the session ID and erases the whole
  # session to avoid fixation attacks. If there is any data
  # in the session you may want to preserve after log in/log out,
  # you must explicitly fetch the session data before clearing
  # and then immediately set it after clearing, for example:
  #
  #     defp renew_session(conn) do
  #       preferred_locale = get_session(conn, :preferred_locale)
  #
  #       conn
  #       |> configure_session(renew: true)
  #       |> clear_session()
  #       |> put_session(:preferred_locale, preferred_locale)
  #     end
  #
  defp renew_session(conn) do
    delete_csrf_token()

    conn
    |> configure_session(renew: true)
    |> clear_session()
  end

  @doc """
  Logs the user out.

  It clears all session data for safety. See renew_session.
  """
  def log_out_user(conn) do
    if user_token = get_session(conn, :user_token) do
      Users.delete_session_token(user_token)
      # The session's LiveViews and admin socket
      Users.disconnect_session(user_token)
    end

    Users.delete_pending_token(get_session(conn, :pending_login_token))

    conn
    |> renew_session()
    |> delete_resp_cookie(@remember_me_cookie)
    |> redirect(to: "/admin/login")
  end

  @doc """
  Authenticates the user by looking into the session
  and remember me token.
  """
  def fetch_current_user(conn, _opts) do
    {user_token, conn} = ensure_user_token(conn)
    user = user_token && Users.get_user_by_session_token(user_token)

    if user do
      Users.touch_session(user_token)

      conn
      |> put_live_socket_id(user_token)
      |> assign(:current_user, user)
    else
      assign(conn, :current_user, user)
    end
  end

  # A session from before the id was hashed holds the raw one: the next
  # request rewrites it. TODO: remove in 0.56, with
  # Brando.Users.legacy_live_socket_id/1.
  defp put_live_socket_id(conn, token) do
    live_socket_id = Users.live_socket_id(token)

    if get_session(conn, :live_socket_id) == live_socket_id,
      do: conn,
      else: put_session(conn, :live_socket_id, live_socket_id)
  end

  @doc """
  The admin socket token (`Brando.Users.build_socket_token/2`) of the
  session in `conn`, for the page's `user_token` meta tag, or nil without a
  logged-in user. Call it after `fetch_current_user/2`.
  """
  @spec socket_token(Plug.Conn.t()) :: String.t() | nil
  def socket_token(conn) do
    with %{id: _} = user <- conn.assigns[:current_user],
         session_id when is_integer(session_id) <- Users.token_id(get_session(conn, :user_token)) do
      Users.build_socket_token(user, session_id)
    else
      _ -> nil
    end
  end

  defp ensure_user_token(conn) do
    if token = get_session(conn, :user_token) do
      {token, conn}
    else
      conn = fetch_cookies(conn, signed: [@remember_me_cookie])

      if token = conn.cookies[@remember_me_cookie] do
        {token, put_token_in_session(conn, token)}
      else
        {nil, conn}
      end
    end
  end

  @doc """
  Used for routes that require the user to not be authenticated.
  """
  def redirect_if_user_is_authenticated(conn, _opts) do
    if conn.assigns[:current_user] do
      conn
      |> redirect(to: signed_in_path(conn))
      |> halt()
    else
      conn
    end
  end

  @doc """
  Used for routes that require the user to be authenticated.

  If you want to enforce the user email is confirmed before
  they use the application at all, here would be a good place.
  """
  def require_authenticated_user(conn, _opts) do
    if conn.assigns[:current_user] do
      conn
    else
      conn
      |> put_flash(:error, gettext("You must log in to access this page."))
      |> maybe_store_return_to()
      |> redirect(to: "/admin/login")
      |> halt()
    end
  end

  def check_content_language(conn, user) do
    content_language = user.config.content_language

    case Enum.find(Brando.Languages.languages(), &(&1[:value] == content_language)) do
      nil ->
        # set content_language to the default language
        updated_data = %{config: %{content_language: to_string(Brando.Languages.default_language())}}

        {:ok, _updated_current_user} =
          Brando.Users.update_user(
            user,
            updated_data,
            :system,
            show_notification: false
          )

        conn

      _ ->
        conn
    end
  end

  defp put_token_in_session(conn, token) do
    conn
    |> put_session(:user_token, token)
    |> put_session(:live_socket_id, Users.live_socket_id(token))
  end

  defp maybe_store_return_to(%{method: "GET"} = conn) do
    put_session(conn, :user_return_to, current_path(conn))
  end

  defp maybe_store_return_to(conn), do: conn

  defp signed_in_path(%Plug.Conn{private: %{phoenix_router: router}}), do: router.__brando_admin_path__()
  defp signed_in_path(_), do: "/admin"

  @doc """
  Handles mounting and authenticating the current_user in LiveViews.

  ## `on_mount` arguments

    * `:mount_current_user` - Assigns current_user
      to socket assigns based on user_token, or nil if
      there's no user_token or no matching user.

    * `:ensure_authenticated` - Authenticates the user from the session,
      and assigns the current_user to socket assigns based
      on user_token.
      Redirects to login page if there's no logged user.

    * `:redirect_if_user_is_authenticated` - Authenticates the user from the session.
      Redirects to signed_in_path if there's a logged user.

  Each redirects a connected mount to the login page when the socket's `:uri`
  connect info names a host the admin does not answer on
  (`BrandoAdmin.AdminHost.serves_admin_on?/1`). Without that connect info,
  the mount goes on.

  ## Examples

  Use the `on_mount` lifecycle macro in LiveViews to mount or authenticate
  the current_user:

      defmodule PhxAuthWeb.PageLive do
        use PhxAuthWeb, :live_view

        on_mount {PhxAuthWeb.UserAuth, :mount_current_user}
        ...
      end

  Or use the `live_session` of your router to invoke the on_mount callback:

      live_session :authenticated, on_mount: [{PhxAuthWeb.UserAuth, :ensure_authenticated}] do
        live "/profile", ProfileLive, :index
      end
  """
  def on_mount(name, params, session, socket) do
    if serves_admin?(socket),
      do: mount(name, params, session, socket),
      else: {:halt, Phoenix.LiveView.redirect(socket, to: "/admin/login")}
  end

  defp mount(:mount_current_user, _params, session, socket) do
    {:cont, mount_current_user(socket, session)}
  end

  defp mount(:ensure_authenticated, _params, session, socket) do
    socket = mount_current_user(socket, session)

    if socket.assigns.current_user do
      if connected?(socket), do: Users.touch_session(session["user_token"])
      {:cont, socket}
    else
      socket =
        socket
        |> Phoenix.LiveView.put_flash(:error, gettext("You must log in to access this page."))
        |> Phoenix.LiveView.redirect(to: "/admin/login")

      {:halt, socket}
    end
  end

  defp mount(:redirect_if_user_is_authenticated, _params, session, socket) do
    socket = mount_current_user(socket, session)

    if socket.assigns.current_user do
      {:halt, Phoenix.LiveView.redirect(socket, to: signed_in_path(socket))}
    else
      {:cont, socket}
    end
  end

  # A LiveView's join finds its route by the host in the URL the client sends.
  # The socket's own URI, when the endpoint's `/live` socket gives it
  # (`connect_info: [:uri]`), is the host the client really connected to.
  defp serves_admin?(socket) do
    case connected?(socket) && connect_uri(socket) do
      %URI{host: host} -> BrandoAdmin.AdminHost.serves_admin_on?(host)
      _ -> true
    end
  end

  defp connect_uri(socket) do
    Phoenix.LiveView.get_connect_info(socket, :uri)
  rescue
    _ -> nil
  end

  defp mount_current_user(socket, session) do
    socket =
      Phoenix.Component.assign_new(socket, :current_user, fn ->
        if user_token = session["user_token"] do
          Users.get_user_by_session_token(user_token)
        end
      end)

    # Gettext locales are process-local: the HTTP locale plug does not set the
    # locale of connected LiveViews, including sticky children and upload UI.
    if user = socket.assigns.current_user do
      locale = to_string(user.language)
      Gettext.put_locale(locale)
      Gettext.put_locale(Brando.Gettext, locale)
      Gettext.put_locale(Brando.gettext_admin(), locale)
    end

    socket
  end
end
