import Config

e2e_database =
  System.get_env("BRANDO_E2E_DATABASE") ||
    "e2e_project_test#{System.get_env("MIX_TEST_PARTITION") || ""}"

e2e_port =
  System.get_env("BRANDO_E2E_PORT", System.get_env("PORT", "4444"))
  |> String.to_integer()

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :e2e_project, E2eProject.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  database: e2e_database,
  ownership_timeout: 1_000_000,
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2,
  # A test database holds nothing worth keeping after a crash: commits return
  # without waiting for the disk. Sent on every connection the repo opens,
  # the server's and those of ecto.create, ecto.migrate and the seed runs.
  parameters: [synchronous_commit: "off"]

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :e2e_project, E2eProjectWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: e2e_port],
  secret_key_base: "ngv3Man7Y6Z2hZhsjWuEoVmZNnVIdoaHFtTzeKNCiIdvs/7vavFhxK1LnmRZ+Nko",
  server: true

# One encryption secret for the site, apart from secret_key_base, as an
# installed application has (Doctor's encryption secret check)
config :brando, Brando.Crypto, secret: "e2e-encryption-secret-of-the-e2e-project-site"

config :e2e_project, hmr: false

# In test we don't send emails
config :e2e_project, E2eProject.Mailer, adapter: Swoosh.Adapters.Test

# Disable swoosh api client as it is only required for production adapters
config :swoosh, :api_client, false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  debug_heex_annotations: true,
  debug_tags_location: true,
  enable_expensive_runtime_checks: true

# A form without an id cannot recover after a reconnect: fail the test that
# renders one, as LiveViewTest already does for duplicate ids and components
config :phoenix_live_view, :test_warnings,
  duplicate_id: :raise,
  duplicate_live_component: :raise,
  missing_form_id: :raise

# The content assistant runs against a scripted model (E2eProject.AssistantModel)
# that drives the real tools. Only the agent is configured; other AI features
# stay unconfigured, as the rest of the suite expects.
config :brando, Brando.AI.Agent,
  model: "anthropic:claude-opus-5-5",
  api_key: "e2e-scripted",
  client: E2eProject.AssistantModel,
  prices: [input: 5.0, output: 25.0]

# Model calls in tests are answered by recorded cassettes (test/cassettes);
# a call outside one fails instead of reaching a provider.
config :brando, Brando.AI, client: Brando.AI.Cassette
