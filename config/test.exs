import Config

config :bcrypt_elixir, log_rounds: 1

config :brando, Brando.Files, cdn: [enabled: false]

# `head_object` and `delete_object` go through `Brando.CDN.Client`; in test that
# is a Mox mock, so an un-stubbed call fails loudly instead of reaching a bucket.
# Those two are what the direct-upload path (presign → verify → finalize → reap)
# needs, which is why they are the ones behind the seam.
#
# It is NOT every S3 call. `cdn.ex:311,354,362` — `s3_upload/7`,
# `ensure_bucket_exists/1` — still reach `ExAws.request` directly, deliberately:
# they move real bytes and create real buckets, so a stub proves nothing about
# them and would hide exactly the integration failures worth catching
# (`client.ex:11-22`). Presigning is outside the seam for a different reason —
# it is an HMAC over local credentials, not a network call at all.
config :brando, :cdn_client, Brando.CDN.Client.Mock

config :brando, Brando.Images,
  cdn: %{enabled: false},
  processor_module: Brando.Images.Processor.Dummy,
  default_config: %{
    allowed_mimetypes: ["image/jpeg", "image/png", "image/gif"],
    upload_path: Path.join(["images", "site", "default"]),
    default_size: :xlarge,
    random_filename: true,
    size_limit: 10_240_000,
    # micro, thumb, small, medium, large and xlarge; see `Brando.Images.Size`
    sizes: :standard,
    srcset: %{
      default: [
        {"small", "700w"},
        {"medium", "1100w"},
        {"large", "1700w"},
        {"xlarge", "2100w"}
      ]
    }
  },
  default_srcset: %{
    default: [
      {"small", "700w"},
      {"medium", "1100w"},
      {"large", "1700w"},
      {"xlarge", "2100w"}
    ]
  }

config :brando, Brando.EditSession, grace_period: 0, flush_interval: 0
# `put_test_env(:tenancy_mode | :authorization_mode, …)` sets the key for one
# test and what it starts, not for the tests running beside it
# (`Brando.Test.ScopedEnv`). Compiled in: a site never builds the lookup.
config :brando, scoped_test_env: true
# Lets tests hold an entry form's load back (`:form_load_gate`), and shorten
# the form's own waits that are not what a test is about. The block map wait
# must still outlast the client's round trip that removes the old block
# fields, or they are not mounted again.
config :brando, :form_load_gate?, true
config :brando, form_block_map_ms: 200
config :brando, remote_refresh_ms: 20
config :brando, active_field_write_ms: 100
# One node: an environment delete need not wait for others to refresh
config :brando, cache_sync_settle_ms: 0
# A site settings change refused while the site is busy is told sooner
config :brando, site_settings_lock_wait_ms: 200
config :brando, Brando.Static, cdn: [enabled: false]
config :brando, Brando.Type.Role, roles: %{staff: 1, admin: 2, superuser: 4}
config :brando, Brando.Villain, extra_blocks: []
config :brando, Brando.Villain, parser: Brando.Villain.ParserTest.Parser

# A linked Git worktree (its `.git` is a file) gets its own database, named
# after its directory, so worktrees on different branches never share a schema.
# The main checkout, which is what CI runs, keeps `brando_test`.
# `BRANDO_TEST_DATABASE_URL` overrides both. scripts/worktree-setup derives the
# same name when it creates, migrates and seeds the database.
#
# `mix test --partitions` runs set MIX_TEST_PARTITION (scripts/test-partitions):
# each partition gets its own database, the number appended to its name.
partition = System.get_env("MIX_TEST_PARTITION", "")

test_database =
  if File.regular?(Path.expand("../.git", __DIR__)) do
    slug =
      Path.expand("..", __DIR__)
      |> Path.basename()
      |> String.downcase(:ascii)
      |> String.replace(~r/[^a-z0-9_]/, "_")

    String.slice("brando_test_" <> slug, 0, 63 - String.length(partition)) <> partition
  else
    "brando_test" <> partition
  end

test_database_url =
  case System.get_env("BRANDO_TEST_DATABASE_URL") do
    nil ->
      "ecto://postgres:postgres@localhost/#{test_database}"

    url ->
      %URI{path: "/" <> name} = uri = URI.parse(url)
      URI.to_string(%{uri | path: "/" <> String.slice(name, 0, 63 - String.length(partition)) <> partition})
  end

config :brando, BrandoIntegration.Repo,
  url: test_database_url,
  pool: Ecto.Adapters.SQL.Sandbox,
  ownership_pool: DBConnection.Poolboy,
  # In a shared sandbox every process takes turns on the owner's one
  # connection, and DBConnection drops a checkout that waited past twice the
  # queue target (100 ms by default). A live view reloading its permissions
  # while the test held the connection in a transaction then crashed, and took
  # the test down with it, on loaded CI runners. A wait here is not overload.
  # The cost: a real deadlock on the sandbox connection fails after 10-15 s
  # (dropped from the queue, or a caller's own call timeout first) instead
  # of after about 100 ms.
  queue_target: 5_000,
  queue_interval: 5_000,
  # We don't run a server during test. If one is required,
  # you can enable the server option below.
  pool_overflow: 0

config :brando, BrandoIntegrationWeb.Endpoint,
  http: [port: 80],
  debug_errors: true,
  server: false,
  # Must be >= 64 bytes: the cookie session store rejects anything shorter, and
  # `Brando.LiveCase` dispatches real requests through this endpoint.
  secret_key_base: String.duplicate("verysecret", 8),
  live_view: [signing_salt: "testsigningsalt"],
  pubsub_server: BrandoIntegration.PubSub

# One encryption secret for the site, apart from secret_key_base, as an
# installed application has (Doctor's encryption secret check)
config :brando, Brando.Crypto, secret: String.duplicate("test-encryption", 4)

config :brando, Oban,
  crontab: false,
  queues: false,
  plugins: false,
  repo: BrandoIntegration.Repo,
  get_dynamic_repo: &Brando.Test.Committed.oban_repo/0,
  testing: :inline

# Webhook URLs, deploy hosts and served hosts are looked up in a stub, not real DNS
# (test/support): a made-up host took seconds to fail on some resolvers.
config :brando, Brando.Webhooks, resolver: {Brando.WebhookTestResolver, :resolve}
# Figma's API is a Req.Test stub: a test that reaches Figma without stubbing
# it fails rather than calling the real API (the MCP settings page checks a
# stored token as it loads).
config :brando, Brando.Figma, req_options: [plug: {Req.Test, Brando.Figma}]
config :brando, Brando.Sites.DeployConfig, resolver: &Brando.WebhookTestResolver.resolve/2
config :brando, Brando.Tenant.ServedHosts, resolver: Brando.ServedHostsTestResolver

# Jobs that tests give up on are not notified as failed jobs, unless a
# notification test turns it on.
config :brando, Brando.Notifications, failed_jobs: false

# IndexNow submissions go to a stub.
config :brando, Brando.IndexNow, req_options: [plug: {Req.Test, Brando.IndexNow}]

# 404 counts stay in the buffer until a test flushes them: a periodic flush
# would write from a process outside the test's sandbox.
config :brando, Brando.Sites.FourOhFour, flush_interval: false

# Videos added in tests are not looked up at their source unless a test asks
# for it, and lookups go to a stub.
config :brando, Brando.Videos.Metadata,
  fetch_on_create: false,
  req_options: [plug: {Req.Test, Brando.Videos.Metadata}]

config :brando, :admin_languages, [
  [value: "no", text: "Norsk"],
  [value: "en", text: "English"]
]

config :brando, :admin_module, BrandoIntegrationAdmin
config :brando, :app_module, BrandoIntegration
config :brando, :app_name, "MyApp"
config :brando, :auth_sleep_duration, 0
config :brando, :default_admin_language, "en"
config :brando, :default_language, "en"
config :brando, :ecto_repos, [BrandoIntegration.Repo]
config :brando, :env, :test

# Email is delivered to Swoosh's test adapter; see `Swoosh.TestAssertions`
config :brando, mailer: BrandoIntegration.Mailer
config :brando, BrandoIntegration.Mailer, adapter: Swoosh.Adapters.Test
config :brando, Brando.Mailer, from: {"Brando", "noreply@example.com"}
config :swoosh, :api_client, false

config :brando, :languages, [
  [value: "no", text: "Norsk"],
  [value: "en", text: "English"]
]

config :brando, :log_dir, Path.expand("./tmp/logs#{partition}")
config :brando, :logging, disable_logging: true
config :brando, :login_url, "/login"
# A Mix subprocess spawned by a test inherits the running suite's media.
config :brando,
       :media_path,
       System.get_env("BRANDO_TEST_MEDIA_PATH") || Path.join([Mix.Project.app_path(), "tmp", "media#{partition}"])

config :brando, :media_url, "/media"
config :brando, :otp_app, :brando
config :brando, :repo_module, BrandoIntegration.Repo
config :brando, :warn_on_http_auth, true
config :brando, :web_module, BrandoIntegrationWeb
config :brando, scope_default_language_routes: true

# Print only warnings and errors during test
config :logger, level: :error

config :phoenix, :stacktrace_depth, 30

# A form without an id cannot recover after a reconnect: fail the test that
# renders one, as LiveViewTest already does for duplicate ids and components
config :phoenix_live_view, :test_warnings,
  duplicate_id: :raise,
  duplicate_live_component: :raise,
  missing_form_id: :raise

# Spans are recorded but go nowhere, except where a test sends them to itself
# (Brando.TracingTest).
config :opentelemetry, traces_exporter: :none, processors: [{:otel_simple_processor, %{}}]
