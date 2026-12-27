import Config

# Manual UI reviews keep production motion after refresh; browser tests retain
# their usual fast CSS unless explicitly opting in.
config :brando, :e2e_real_motion, System.get_env("BRANDO_E2E_REAL_MOTION") == "1"

# Tracing records and exports only when an OTLP endpoint is set; see
# bench/otel/README.md. Otherwise every span is non-recording, so tests and
# bench runs don't pay for spans nobody reads.
config :opentelemetry_exporter, otlp_protocol: :http_protobuf

config :opentelemetry,
  resource: [service: [name: "e2e_project", namespace: "E2eProject"]],
  span_processor: :batch

if System.get_env("OTEL_EXPORTER_OTLP_ENDPOINT") do
  config :opentelemetry, traces_exporter: :otlp
else
  config :opentelemetry, traces_exporter: :none, sampler: :always_off
end

runtime_port =
  System.get_env("BRANDO_E2E_PORT", System.get_env("PORT", "4444"))
  |> String.to_integer()

url_port =
  System.get_env("BRANDO_URL_PORT", Integer.to_string(runtime_port))
  |> String.to_integer()

# A value that is not a plain keyword list replaces the compile-time one instead
# of merging with it. The fixture routes in the e2e build sign in without a
# credential, so the test environments name loopback here too.
http_options =
  if config_env() in [:test, :e2e],
    do: [ip: {127, 0, 0, 1}, port: runtime_port],
    else: [:inet6, port: runtime_port]

config :e2e_project, E2eProjectWeb.Endpoint,
  secret_key_base: System.get_env("BRANDO_SECRET_KEY_BASE"),
  http: http_options ++ [
    websocket_options: [max_fragmented_message_size: 1_000_000, max_inflate_ratio: 200]
  ],
  url: [
    scheme: System.get_env("BRANDO_URL_SCHEME", "http"),
    host: System.get_env("BRANDO_URL_HOST", "localhost"),
    port: url_port
  ]

if config_env() not in [:test, :e2e] do

  require Logger
  Logger.error "==> Starting E2E Project in #{config_env()} environment"

  config :e2e_project, E2eProject.Repo,
    url: System.get_env("BRANDO_DB_URL"),
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "15")
end

config :brando, default_language: System.get_env("BRANDO_DEFAULT_LANGUAGE", "no")
config :brando, default_admin_language: "no"

config :brando, Brando.Images, cdn: [
  enabled: false,
  bucket: "e2e_project"
]

config :brando, Brando.Files, cdn: [
  enabled: false,
  bucket: "e2e_project"
]

config :brando, Brando.Static, cdn: [
  enabled: false,
  bucket: "e2e_project"
]
