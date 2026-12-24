defmodule Brando.Users.Google do
  @moduledoc """
  Google Workspace sign-in for an existing Brando account. Only the
  verified email and hosted domain from the signed ID token are used.
  No Google tokens are kept.

      config :brando, Brando.Users.Google,
        client_id: System.get_env("GOOGLE_CLIENT_ID"),
        client_secret: System.get_env("GOOGLE_CLIENT_SECRET"),
        domains: ["example.com"]
  """

  import Ecto.Query, only: [from: 2]

  alias Assent.Strategy.OIDC
  alias Brando.Repo
  alias Brando.Users
  alias Brando.Users.Throttle
  alias Brando.Users.User
  alias Phoenix.Token

  @timeout 300
  @salt "brando_google_login"

  # Google's published OpenID configuration. Starting a sign-in needs no
  # network request. Assent fetches the current signing keys at verification.
  @provider %{
    "issuer" => "https://accounts.google.com",
    "authorization_endpoint" => "https://accounts.google.com/o/oauth2/v2/auth",
    "token_endpoint" => "https://oauth2.googleapis.com/token",
    "jwks_uri" => "https://www.googleapis.com/oauth2/v3/certs"
  }

  @doc "Whether Google sign-in is off, ready, or missing required settings. Never returns credentials."
  @spec status() :: :off | :ready | {:incomplete, [atom()]}
  def status do
    case settings() do
      {:ok, _config} -> :ready
      status -> status
    end
  end

  defp settings do
    case Brando.config(__MODULE__) do
      empty when empty in [nil, []] -> :off
      config when is_list(config) -> validate(config)
      _ -> {:incomplete, [:client_id, :client_secret, :domains]}
    end
  end

  defp validate(config) do
    missing = for key <- [:client_id, :client_secret], not present?(config[key]), do: key
    domains = config[:domains]
    valid? = is_list(domains) and domains != [] and Enum.all?(domains, &domain?/1)

    cond do
      not valid? -> {:incomplete, missing ++ [:domains]}
      missing != [] -> {:incomplete, missing}
      true -> {:ok, Keyword.put(config, :domains, Enum.map(domains, &String.downcase/1))}
    end
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  defp domain?(value) do
    is_binary(value) and byte_size(value) <= 253 and String.contains?(value, ".") and
      Enum.all?(String.split(value, "."), &Regex.match?(~r/\A[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\z/, &1))
  end

  @doc "Starts the code flow. Keep the encrypted, short-lived verifier in the browser's session."
  @spec authorize(Plug.Conn.t()) :: {:ok, String.t(), String.t()} | :error
  def authorize(conn) do
    with {:ok, config} <- settings(),
         uri = callback_uri(conn),
         {:ok, %{url: url, session_params: session}} <- OIDC.authorize_url(options(config, uri)) do
      {:ok, url, Token.encrypt(conn, @salt, {uri, session})}
    else
      _ -> :error
    end
  end

  @doc "Exchanges a code from the same browser and host and returns the one eligible account."
  @spec authenticate(Plug.Conn.t(), String.t() | nil, map()) :: {:ok, User.t()} | :state_mismatch | :error
  def authenticate(conn, pending, %{"state" => state} = params) when is_binary(pending) and is_binary(state) do
    uri = callback_uri(conn)

    # Assent checks state before handling either a code or a cancellation.
    with true <- is_map_key(params, "error") or present?(params["code"]),
         {:ok, config} <- settings(),
         {:ok, {^uri, session}} <- Token.decrypt(conn, @salt, pending, max_age: @timeout),
         {:ok, claims} <- exchange(config, uri, session, params),
         {:ok, user} <- account(claims, config[:domains]),
         :ok <- Users.consume_challenge(user.id, "google_challenge", session.state, @timeout) do
      {:ok, user}
    else
      {:error, %Assent.Strategy.CallbackCSRFError{key: "state"}} -> :state_mismatch
      _ -> :error
    end
  end

  def authenticate(_conn, _pending, _params), do: :error

  # The admin router already restricts :multi to the endpoint host. On a
  # single site the admin can also answer on another host. Behind a TLS
  # terminator use the endpoint's public scheme and port.
  defp callback_uri(conn) do
    endpoint = Phoenix.Controller.endpoint_module(conn).struct_url()
    path = Path.join(conn.private.phoenix_router.__brando_admin_path__(), "login/google/callback")

    origin =
      if conn.scheme == :http and endpoint.scheme == "https",
        do: endpoint,
        else: %URI{scheme: Atom.to_string(conn.scheme), port: conn.port}

    URI.to_string(%{origin | host: conn.host, path: path})
  end

  defp options(config, uri) do
    http = [retry: false, receive_timeout: 5_000, connect_options: [timeout: 5_000]]
    http = Keyword.merge(http, Keyword.take(config[:req_options] || [], [:plug]))

    [
      base_url: @provider["issuer"],
      openid_configuration: @provider,
      trusted_issuers: ["accounts.google.com"],
      client_authentication_method: :client_secret_post,
      client_id: config[:client_id],
      client_secret: config[:client_secret],
      authorization_params: [scope: "email"],
      redirect_uri: uri,
      nonce: true,
      code_verifier: true,
      http_adapter: {Assent.HTTPAdapter.Req, http}
    ]
  end

  defp exchange(config, uri, %{state: state, nonce: nonce, code_verifier: verifier} = session, params)
       when is_binary(state) and is_binary(nonce) and is_binary(verifier) do
    opts = Keyword.put(options(config, uri), :session_params, session)
    with {:ok, %{user: claims}} <- OIDC.callback(opts, params, __MODULE__), do: {:ok, claims}
  rescue
    # Malformed provider responses (for example, a non-string nonce)
    # can fail a library function's guard. Never log the token or code.
    _ in [ArgumentError, FunctionClauseError, BadMapError, Protocol.UndefinedError] -> :error
  end

  defp exchange(_config, _uri, _session, _params), do: :error

  @doc false
  # Assent's callback calls this after the code exchange. Keep the raw
  # verified claims so we can require numeric dates and a boolean email
  # verification before any provider-specific user normalization.
  def fetch_user(config, %{"id_token" => token}) when is_binary(token) do
    with {:ok, %{claims: claims}} <- OIDC.validate_id_token(config, token),
         %{"exp" => exp, "iat" => iat, "sub" => sub}
         when is_integer(exp) and is_integer(iat) and is_binary(sub) and sub != "" <- claims do
      {:ok, claims}
    else
      _ -> {:error, :invalid_token}
    end
  end

  def fetch_user(_config, _token), do: {:error, :invalid_token}

  # Count even a verified address outside our Workspace domains. A case
  # collision must never pick a different account based on database order.
  defp account(%{"email_verified" => true, "email" => email} = claims, domains) when is_binary(email) do
    with :ok <- Throttle.check_login_account(email),
         hd when is_binary(hd) <- claims["hd"],
         true <- String.downcase(hd) in domains,
         [%User{active: true, deleted_at: nil} = user] <- matching_users(email) do
      {:ok, user}
    else
      _ -> :error
    end
  end

  defp account(_claims, _domains), do: :error

  defp matching_users(email) do
    Repo.all(from u in User, where: fragment("lower(?) = lower(?)", u.email, ^email), limit: 2)
  end
end
