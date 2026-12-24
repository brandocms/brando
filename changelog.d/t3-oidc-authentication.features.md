- Existing users can sign in with Google Workspace when the installation lists their domain, satisfying two-factor authentication for that session.
  Register each admin host's callback URL (by default `/admin/login/google/callback`) with a Google web client and set `client_id`, `client_secret` and `domains` under `config :brando, Brando.Users.Google` in `config/runtime.exs`.
