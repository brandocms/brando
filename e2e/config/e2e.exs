import Config

config :brando, lockdown_password: "fixture-visitor"

import_config "test.exs"

e2e_port =
  System.get_env("BRANDO_E2E_PORT", System.get_env("PORT", "4444"))
  |> String.to_integer()

default_pool_size = if System.get_env("CI"), do: "50", else: "20"
e2e_pool_size = String.to_integer(System.get_env("BRANDO_E2E_POOL_SIZE", default_pool_size))

# Use :warning to reduce log noise, change to :debug for troubleshooting
config :logger, level: :warning

# In the sandboxed e2e server, Ecto's parallel preload Tasks would escape the
# per-test sandbox transaction (see application.ex) — run preloads serially.
config :brando, :sql_sandbox_serial_preloads, true
config :e2e_project, sql_sandbox: true

# Each test runs in its own rolled-back sandbox, but entry ids repeat across
# tests (the seeded pages). An edit session that outlived its test would hand
# its unsaved state to the next test that opens the same entry, so sessions
# stop as soon as their last editor leaves.
config :brando, Brando.EditSession, grace_period: 0

# Recorded 404s wait in a buffer (the `:four_oh_four` cache) until they are
# written to `sites_not_found_hits`. The periodic flusher runs outside every
# test's sandbox, so a flush between a test's request and its read would
# take the hits into a transaction nobody sees. Without it, the reader
# flushes into its own test's sandbox (`Brando.Sites.FourOhFour.list/0`), and
# the endpoint empties the buffer when a test checks out its sandbox.
config :brando, Brando.Sites.FourOhFour, flush_interval: false

# Override pool settings for e2e tests - need more connections for
# browser tests with LiveView (HTTP + WebSocket + sandbox per test)
# CI keeps the historical pool size. Local runs default lower so multiple
# worktrees fit within PostgreSQL's usual 100-connection limit.
config :e2e_project, E2eProject.Repo,
  pool_size: e2e_pool_size,
  queue_target: 5000,
  queue_interval: 10000

config :e2e_project, E2eProjectWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: e2e_port],
  server: true

config :brando, Oban,
  repo: E2eProject.Repo,
  queues: false,
  plugins: false,
  testing: :inline

config :e2e_project, hmr: false

# Webhooks call the E2E server's own test receiver (`/e2e/webhook-receiver`)
# over http on localhost. Development and E2E only: never in production.
config :brando, Brando.Webhooks, allow_localhost: true

# IndexNow submits to the same receiver, under the `indexnow` inbox, instead
# of api.indexnow.org.
config :brando, Brando.IndexNow,
  endpoint: "http://localhost:#{e2e_port}/e2e/webhook-receiver/indexnow",
  req_options: []

# Figma's API is never called from the E2E server: the MCP settings page
# checks a stored token with Figma as it loads, and gets no answer here
# (closed local port), which it shows as "could not reach Figma".
config :brando, Brando.Figma, api_url: "http://127.0.0.1:9"

# The E2E MCP client's metadata document comes from the test suite, not the
# internet (Brando.MCP.ClientMetadata).
config :brando, Brando.MCP, client_metadata_fetcher: {E2eProject.MCPClient, :fetch}

# Email sent while the tests run (form notifications, password reset links)
# is kept in Swoosh's in-memory mailbox.
config :e2e_project, E2eProject.Mailer, adapter: Swoosh.Adapters.Local

# Minimal image sizes for faster uploads in e2e tests.
# Core code now uses :largest (resolved dynamically) so we can safely
# drop medium/large/xlarge. 3 sizes × 1 format vs the default 6 × 2.
config :brando, Brando.Images,
  processor_module: Brando.Images.Processor.Vix,
  default_config: %{
    allowed_mimetypes: [
      "image/jpeg",
      "image/png",
      "image/gif",
      "image/avif",
      "image/webp",
      "image/svg+xml"
    ],
    upload_path: Path.join(["images", "site", "default"]),
    default_size: :largest,
    random_filename: true,
    size_limit: 10_240_000,
    sizes: %{
      "micro" => %{"size" => "25", "quality" => 20, "crop" => false},
      "thumb" => %{"size" => "400x400>", "quality" => 75, "crop" => true},
      "small" => %{"size" => "700", "quality" => 75}
    },
    srcset: %{
      default: [
        {"small", "700w"}
      ]
    }
  },
  default_srcset: %{
    default: [
      {"small", "700w"}
    ]
  }

config :phoenix, :stacktrace_depth, 60

# Show breakpoint debug in frontend
config :e2e_project, show_breakpoint_debug: false

config :brando,
  authorization_mode:
    if(System.get_env("BRANDO_AUTHORIZATION_MODE") == "groups", do: :groups, else: :legacy)

config :brando,
  tenancy_mode:
    (case System.get_env("BRANDO_TENANCY_MODE") do
       "multi" -> :multi
       "single" -> :single
       _ -> :none
     end),
  site_key: "auth-alpha"

# Block modules → Release changes reads the release's module definitions
# here: the `release-review` fixture writes them for each test, one worker per
# instance (test_e2e_parallel.sh). ReleaseStatus doesn't run on the sandbox.
release_instance =
  String.replace(System.get_env("BRANDO_E2E_INSTANCE", "default"), ~r/[^a-zA-Z0-9_]/, "_")

config :brando, Brando.Content.Definitions,
  release_path: "/tmp/brando_e2e_#{release_instance}/release_modules"

# Screenshots of multi-site screens: `BRANDO_E2E_MULTI_SITE=1 scripts/server.sh
# start` serves two sites (with the `multi-site-hosts` fixture) and keeps a
# served hosts file whose lookups `E2E.MultiSiteHosts` answers, so no DNS
# query leaves the machine. Never set for the E2E suite, which is single-site;
# the specs under `playwright/tests/multi-site/` run only on such a server.
if System.get_env("BRANDO_E2E_MULTI_SITE") == "1" do
  instance =
    String.replace(System.get_env("BRANDO_E2E_INSTANCE", "default"), ~r/[^a-zA-Z0-9_]/, "_")

  # Outside the checkout, so the file's path in an error on screen names no
  # home folder; `scripts/server.sh stop` removes the folder
  served_hosts_file = "/tmp/brando_e2e_#{instance}/served_hosts/hosts"
  # The file's directory has to exist for the check at boot
  File.mkdir_p!(Path.dirname(served_hosts_file))

  config :brando, tenancy_mode: :multi

  config :brando, Brando.Tenant.ServedHosts,
    file: served_hosts_file,
    addresses: ["203.0.113.10"],
    resolver: E2E.MultiSiteHosts,
    # The fixture checks when it runs; no timer changes a state mid-shot
    retry_interval: :timer.hours(24),
    recheck_interval: :timer.hours(24)

  # A static site's build writes one page: the project renders none
  config :brando, :ssg_builder, E2E.StaticBuilder
end

# Test-only public GitHub provider; requests still traverse the real signed endpoint.
# Every spec signs in from 127.0.0.1, so the per-address limits would add up
# over a run; the per-account limits and the lockout stay as in production.
config :brando, Brando.Users.Throttle,
  login_per_ip: 10_000,
  two_factor_per_ip: 10_000,
  reset_per_ip: 10_000

# No fetch of GitHub's webhook addresses from its API
config :brando, :markdown_sources,
  github_hook_ranges: [],
  connections: %{
    "e2e-docs" => %{
      repository: "brando-e2e/docs",
      repository_id: 2582,
      secret: "e2e-markdown-webhook-secret-do-not-use-in-production",
      destinations: [nil]
    }
  }

config :brando, :markdown_sources_provider, E2E.MarkdownProvider

# YouTube's and Vimeo's oEmbed, answered by `E2EFakeOEmbed`: a video added
# from a URL gets its title, and the lookup queued after it, without the
# network.
config :brando, Brando.OEmbed, req_options: [plug: E2EFakeOEmbed]
config :brando, Brando.Videos.Metadata, req_options: [plug: E2EFakeOEmbed]

# Bunny Stream with fake credentials, answered by the E2E app itself: its API
# by `E2EFakeBunny` and its tus endpoint under `/e2e/bunny/tus`, which reports
# each upload's encode finished. Only fields that ask for `upload_strategy:
# :bunny` use it; the default strategy stays `:local`. The CDN hostname is not
# a real one: the specs answer its thumbnails in the browser.
config :brando, Brando.Videos.Uploaders.Bunny,
  api_key: "e2e-bunny-api-key",
  webhook_secret: "e2e-bunny-webhook-secret",
  library_id: "4242",
  cdn_hostname: "bunny-cdn.e2e.test",
  tus_endpoint: "/e2e/bunny/tus",
  req_options: [plug: E2EFakeBunny]
