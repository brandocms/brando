defmodule BrandoAdmin.UserLoginLive do
  @moduledoc false
  use BrandoAdmin, :live_view
  use Gettext, backend: Brando.Gettext

  alias BrandoAdmin.Components.Auth
  alias Phoenix.Flash

  def render(assigns) do
    ~H"""
    <Auth.shell>
      <Auth.title />
      <Auth.notice kind={:error} message={@error_message} />
      <Auth.notice message={@info_message} />

      <.form :if={@google?} for={%{}} id="google_login_form" action={@create_action <> "/google"}>
        <button type="submit" class="btn btn--lg login-google" data-testid="login-google">
          {gettext("Sign in with Google")}
        </button>
      </.form>

      <.form for={@form} id="login_form" action={@create_action} phx-update="ignore" as={:user}>
        <div class="field-wrapper">
          <Auth.input
            field={@form[:email]}
            type="email"
            label={gettext("Email")}
            autocomplete="username"
            data-testid="email"
            autofocus
          />
        </div>

        <div class="field-wrapper">
          <Auth.input
            field={@form[:password]}
            label={gettext("Password")}
            type="password"
            autocomplete="current-password"
            data-testid="password"
          />
        </div>

        <div class="field-wrapper">
          <div class="check-wrapper small">
            <Auth.input field={@form[:remember_me]} type="checkbox" label={gettext("Keep me logged in for 60 days")} />
          </div>
        </div>
        <div class="login-actions">
          <button class="btn btn--lg btn--primary" phx-disable-with={gettext("Logging in...")} data-testid="login-button">
            {gettext("Log in")}
          </button>
          <.link navigate="/admin/reset-password" class="login-link" data-testid="forgot-password">
            {gettext("Forgot password?")}
          </.link>
        </div>
      </.form>

      <%!-- With a passkey, no password is needed: the device asks for its PIN, fingerprint or face --%>
      <.form
        for={%{}}
        id="passkey_login_form"
        action="/admin/login/passkey"
        class="login-passkey-alternative"
        phx-update="ignore"
      >
        <input
          :for={field <- ~w(id authenticator_data signature client_data_json user_handle)}
          type="hidden"
          name={"passkey[#{field}]"}
        />
        <input type="hidden" name="remember_me" value="false" />
        <p class="login-passkey-error" data-passkey-error hidden>
          {gettext("No passkey was used. Try again, or log in with your password.")}
        </p>
        <button
          type="button"
          id="login-passkey"
          class="login-passkey-button"
          phx-hook="Brando.Passkey"
          data-passkey="login"
          data-mode="passwordless"
          data-options-url="/admin/login/passkey/options"
          data-form="#passkey_login_form"
          data-remember="#user_remember_me"
          data-testid="login-passkey"
        >
          <.icon name="fingerprint-pattern" />{gettext("Log in with a passkey")}
        </button>
      </.form>
    </Auth.shell>
    """
  end

  def mount(_params, _session, socket) do
    Auth.put_locale()
    email = Flash.get(socket.assigns.flash, :email)
    form = to_form(%{"email" => email}, as: "user")

    {:ok,
     assign(socket,
       form: form,
       create_action: Path.join(socket.router.__brando_admin_path__(), "login"),
       google?: Brando.Users.Google.status() == :ready,
       error_message: Flash.get(socket.assigns.flash, :error),
       info_message: Flash.get(socket.assigns.flash, :info)
     ), temporary_assigns: [form: form]}
  end
end
