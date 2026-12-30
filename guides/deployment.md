# Deployment

Brando projects are deployed using [Florist](https://github.com/brandocms/florist),
a zero-downtime deployment tool for Elixir applications. Florist handles the full
lifecycle: building Docker releases, uploading to servers, managing systemd services,
configuring web servers, database operations, and blue/green deployments.

This guide's `deploy` and `rollback` commands refer to the running Phoenix/OTP
application. A site whose `delivery_mode` is `:static` also has an independent
artifact lifecycle in Brando's **Publishing** screen: SSG build, preview, static
deploy, and static rollback. Rolling back one does not roll back the other.

## Prerequisites

- **Florist** installed locally (`mix escript.install github brandocms/florist`)
- **Docker** for building releases
- **SSH access** to your server with key-based authentication
- **Passwordless sudo** for the SSH user on the server. Florist runs `sudo` over
  SSH exec channels without a TTY, so it cannot answer a password prompt and
  will fail on its first command without this.
- A server running Linux with PostgreSQL and either Traefik or nginx

<!-- usage-rules:start topic="deployment" -->

### Health endpoint

Blue/green deployments require a health endpoint. Florist starts the new colour,
polls `/health` until it answers, and only then switches traffic over. Add the
plug to your endpoint, above the router:

```elixir
# lib/my_app_web/endpoint.ex
plug Brando.Plug.Media, at: "/media"
plug Brando.Plug.Health
```

`Brando.Plug.Health` answers `GET`/`HEAD /health` before the request reaches the
router, returning `200` when healthy and `503` otherwise. Without it, the health
check never passes and the deploy stalls on the new colour.

<!-- usage-rules:end -->

### Formatting florist.config.exs

Florist's DSL relies on `locals_without_parens`, but florist is installed as an
escript rather than a dependency, so `import_deps` cannot pick that up and
`mix format` will add parens throughout your config. Mirror the DSL in your
project's `.formatter.exs`:

```elixir
florist_locals_without_parens = [
  set: 2,
  target: 2,
  project_module: 1,
  project_name: 1,
  ssh: 1,
  rclone: 1,
  database: 1,
  docker: 1,
  remote: 1,
  deployment: 1,
  webserver: 1
]

[
  # ... your existing config
  locals_without_parens: florist_locals_without_parens
]
```

## Quick start

```bash
florist init
florist local config:generate
florist prod traefik:setup
florist prod bootstrap
florist prod release:deploy
```

The order matters. `config:generate` writes the systemd, Traefik and logrotate
configs into `etc/`, which `bootstrap` uploads and symlinks. `traefik:setup`
both reads `etc/traefik/traefik.yml` and installs the Traefik binary, which
`bootstrap` checks for before it will configure the web server.

### Release helpers

<!-- usage-rules:start topic="deployment" -->

Florist builds a standard Mix release in Docker, from the project's files
only, so Brando and its npm packages cannot come from a path outside the
project: `mix brando.doctor --strict` fails on one (see
[Dependency sources](doctor.md#what-is-checked)). It copies
`/opt/app/_build/prod/<app>-<version>.tar.gz` out of the image and migrates
with `bin/<app> eval "MyApp.ReleaseTasks.migrate"`. `mix brando.install`
creates `MyApp.ReleaseTasks` (`migrate/0`, `rollback/2`, `migrate_tenants/0`,
`resave_entries/1`) and adds a release for the app to `mix.exs` with
`steps: [:assemble, :tar]`, which writes that tarball. Its migration tasks
lift the console logger's burst limit, so migrating an empty database logs every
migration rather than stopping partway through. An existing
ReleaseTasks module and release definition are kept, with a notice when the
module has no `migrate/0` or the release does not write the tarball.

To add them to an existing application, run:

```bash
mix brando.gen.release
```

It leaves existing release settings, runtime configuration, secrets and
deployment files alone, and a ReleaseTasks file that differs from its
template stops it with an issue. When `mix.exs` already defines releases but
none named after the application, it adds none, since a second release makes
the unnamed `mix release` fail, and a notice says what Florist needs: the
release named like Florist's `project_name`, `steps: [:assemble, :tar]`, and
the only release or `default_release`. The task requires Igniter.

Florist names the release after the version in the `VERSION` file, falling
back to a literal `@version "..."` in `mix.exs`. `mix brando.install` moves
phx.new's inline `version: "0.1.0"` to `VERSION` and makes `mix.exs` read it,
so bump the version in `VERSION`. Florist writes `current/VERSION` on the
server itself when it unpacks a release, so the release needs no copy, but the
Docker build evaluates `mix.exs` and needs `COPY VERSION` next to `mix.exs`.
Brando's Dockerfile template has it, and the installer adds it after each
`COPY` of `mix.exs` in an existing Dockerfile (such as
`mix phx.gen.release --docker`'s), with a notice when it cannot.

<!-- usage-rules:end -->

### Media and log paths

<!-- usage-rules:start topic="deployment" -->

A release evaluates `config/config.exs` and `config/prod.exs` when it is
built, in the Docker image. The installer's `config/brando.exs` sets
`media_path: Path.expand("./media")` and `log_dir: Path.expand("./log")` for
development; in a release those would name the image's `/opt/app`. So the
installer also writes relative paths to `config/prod.exs`:

```elixir
config :brando, media_path: "./media", log_dir: "./log"
```

They resolve at runtime in the release's working directory, the `current`
directory the systemd unit starts in, where Florist links the persistent
`media/` (see [Server directory structure](#server-directory-structure)). A
literal path in the base configuration, a value in `config/prod.exs` or one
set in `config/runtime.exs` is the application's own and is kept.

Uploaded and captured frontend asset sets (`site_assets/`) and each site's
storage and static-site builds (`sites/`) are kept beside the media
directory unless `:site_assets_path` or `:sites_path` is configured. When the
application runs as a release (`RELEASE_ROOT` is set), a media directory that
is a symlink is followed, so on a Florist server they are
`<base>/site_assets` and `<base>/sites`, beside the shared `media/`, not in
the release directory the next deploy replaces. Outside a release, in
development for instance, the link is not followed. On another server where
`media` links to a mounted volume, a release keeps them in the volume's parent
directory; configure both paths to keep them elsewhere.

Media reaches visitors through `Brando.Plug.Media`, which sends
`X-Content-Type-Options: nosniff` and a `sandbox` Content Security Policy so
an uploaded SVG or HTML file cannot run as a page of the site. A web server
set up to serve `/media` itself must send them too: see
[How media is served](media.md#how-media-is-served).

<!-- usage-rules:end -->

### Ignored files

The installer adds to `.gitignore` what a Brando application builds,
uploads or downloads in its working folder and phx.new does not ignore: the
asset projects' `node_modules`, Yalc copies (`.yalc/`, `yalc.lock`), all of
`/priv/static/`, `/media/` (uploads), `/log/`, and Florist's
`/release-archives/` and `/sql/` (database dumps), and `/config/dev.secret.exs`
([Encryption secret](#encryption-secret)). Uploaded and captured asset
sets live in `/site_assets/` with `none` or `single` tenancy, which it adds
then, and in each site's folder under `/sites/` with `multi`. With `single` or
`multi` it adds `/sites/`, which site provisioning creates, and with `multi`
also each site's frontend project's `/assets/sites/*/node_modules/` and
`/assets/sites/*/dist/`. `mix brando.setup.tenancy` adds the lines for the
mode it switches to, and `mix brando.gen.site --site KEY` adds the `multi`
lines when it creates a site's project. `priv/static` holds only
build output: the admin and site builds, the files Vite copies from the asset
projects' `public/` folders (so keep a site's images in
`assets/frontend/public/images`), and what `mix brando.digest` adds. Lines an
existing rule already covers are not added again. A directory line is not
added when the `.gitignore` has an exception (`!` line) anchored inside that
directory, which it would cancel, as Git cannot re-include a file in an
ignored directory; a notice names it instead.

### Migrating from Fabric

Projects still deployed with the legacy Fabric setup (`deployment.cfg` +
`fabfile.py`) get a starting `florist.config.exs` from `mix brando.migrate55`
(part of the 0.54 → 0.55 upgrade). The conversion runs only when both legacy
files exist and there is no `florist.config.exs` yet. It reads literal settings
without evaluating Python and carries over the project/module, production and
staging targets, SSH endpoint, remote paths, database names/users, Docker
host/file, domains and pgbackup intent. It keeps the legacy
`deployment type: :single` / nginx topology, and never touches or removes the
Fabric files.

Check by hand before the first Florist command:

- Passwords are not copied — export `FLORIST_DB_PASSWORD_PROD` (and
  `FLORIST_DB_PASSWORD_STAGING` when a staging target was generated). Florist
  uses the SSH agent by default; do not copy `SSH_PASS` into source control.
- Anything the task warned about; unconvertible Python expressions fall back
  to documented defaults.
- Domains, SSL modes and ports. A target's domain comes from `<TARGET>_URL`,
  or, when that is missing or still the install template's
  `http://somesite.com` (which the task reports), from `BRANDO_URL_HOST` in
  `.envrc.<flavor>`, then from the `server_name` of the
  `etc/nginx/<flavor>.conf` server that proxies to the application (the HTTPS
  one first). The port comes from `PORT=` in `etc/supervisord/<flavor>.conf`
  or `etc/systemd/<flavor>.service`, checked against the nginx upstream, and
  otherwise falls back to `8055` (production) and `8060` (staging). The
  warnings say which source each came from, and name the process manager
  found: supervisord or systemd.
- `plug Brando.Plug.Health` in the endpoint, before the router. The task adds
  it; see [Health endpoint](#health-endpoint).
- The persistent media directory, the legacy `etc/` systemd units or
  supervisord programs, and rclone setup (not migrated).

The full checklist is
[Review a generated Florist configuration](migrating_from_053.md#review-a-generated-florist-configuration)
in the 0.53 migration guide.

## Configuration

Create `florist.config.exs` in your project root. Run `florist init` to generate
a starter config, then customize it:

```elixir
use Florist.DSL

project_name "myapp"
project_module MyApp

target :prod do
  set :flavor, :prod
  set :mix_env, :prod
  set :base_dir, "/sites/${FLAVOR}"
  set :process_name, "${PROJECT_NAME}_${FLAVOR}"
  set :release_builder, :docker

  ssh do
    set :host, "prod.example.com"
    set :port, 22
    set :user, "deploy"
  end

  remote do
    set :user, "${PROJECT_NAME}"
    set :group, "web"
  end

  database do
    set :name, "${PROJECT_NAME}_${FLAVOR}"
    set :user, "${PROJECT_NAME}"
  end

  docker do
    set :host, "unix:///var/run/docker.sock"
    set :dockerfile, "Dockerfile"
  end

  deployment do
    set :type, :blue_green
    set :blue_port, 8055
    set :green_port, 8056
    set :health_endpoint, "/health"
    set :health_timeout, 5000
  end

  webserver do
    set :type, :traefik
    set :domain, "example.com"
    set :ssl, :auto
  end
end
```

You can define multiple targets (`:prod`, `:staging`, etc.) in the same config file.

A staging target builds the prod release: keep `set :mix_env, :prod` in it,
not the `:staging` in `florist init`'s commented example. A Phoenix application
has no `config/staging.exs`, so `import_config "#{config_env()}.exs"` fails in
a `:staging` build, and the staging host is trusted through the prod
`check_origin`. What differs between the targets is the environment file.

Give each target its own database user, as above. Florist takes one password
per target and leaves an existing user unchanged, so prod and staging sharing
one user on a server would leave the second target's password unused.

### Template variables

These are automatically interpolated in config values:

| Variable | Source |
|----------|--------|
| `${PROJECT_NAME}` | `project_name "myapp"` |
| `${PROJECT_MODULE}` | `project_module MyApp` |
| `${FLAVOR}` | `set :flavor, :prod` |

### Environment variables

Set these before running Florist commands:

```bash
# Required: database password per target
export FLORIST_DB_PASSWORD_PROD="your_database_password"

# Optional: Slack notifications on deploy
export FLORIST_SLACK_WEBHOOK_URL="https://hooks.slack.com/services/..."
```

### Runtime environment (.envrc.&lt;flavor&gt;)

Create one env file per target, named after the target's flavor — `.envrc.prod`
for a `:prod` flavor, `.envrc.staging` for `:staging` — in your project root
(add them to `.gitignore`). Florist reads `.envrc.<flavor>` locally, uploads
it to the server as `.envrc.runtime` and copies it into each release. The
`.runtime` name only ever exists on the server.

The systemd service runs `bin/<app> start`, which does not read the file by
itself: the release's `rel/env.sh.eex` sources it. Without that script, none
of the variables reach the application.

```sh
# rel/env.sh.eex
if [ -f "$RELEASE_ROOT/.envrc.runtime" ]; then
  . "$RELEASE_ROOT/.envrc.runtime"
fi

export RELEASE_DISTRIBUTION=name
export RELEASE_NODE=${RELEASE_NODE:-<%= @release.name %>@127.0.0.1}

export RELEASE_MODE=${RELEASE_MODE:-interactive}
```

Florist's blue/green services set `RELEASE_NODE` per colour
(`<app>_<target>_<colour>@127.0.0.1`) and only patch an existing `env.sh` to
respect it, so keep the `${RELEASE_NODE:-...}` form. For `:single`
deployments, set a per-target default in the env file, also in that form, so
prod and staging on one server don't share a node name:
`export RELEASE_NODE="${RELEASE_NODE:-myapp_staging@127.0.0.1}"`.

The last line starts the release in interactive mode: the VM loads a module
the first time it is called. Elixir's own default for releases is embedded
mode, which loads every module of every application at boot. Most of a Brando
release's memory is loaded code, and a site that serves pages and is edited
now and then never calls most of it. On a newly installed site with two
schedulers, an idle release measured about 125 MB resident in interactive mode
and 550 MB in embedded mode. Code an editor's work loads stays loaded until
the release restarts. The first request that needs a module waits for it to
load, some tens of milliseconds once. A module missing from the release fails
at that call, where embedded mode fails at boot. Brando still loads its
libraries with native code (bcrypt, libvips, MDEx) at boot, so a server that
cannot run them fails to start in either mode. Put
`export RELEASE_MODE=embedded` in the environment file to load everything at
boot. The line comes after the environment file is sourced so that setting
wins.

`mix brando.install` generates both files and `rel/env.sh.eex` for a new
application (see [Deployment hosts](installation.md#deployment-hosts)), with the
variables a Phoenix `config/runtime.exs` reads: `PHX_HOST`, `PHX_SERVER`,
`DATABASE_URL` and `SECRET_KEY_BASE`, plus that `RELEASE_NODE` default and
the site's `BRANDO_ENCRYPTION_SECRET` ([Encryption secret](#encryption-secret)). Their
`DATABASE_URL` uses the user `<app>` for prod (Florist's default) and
`<app>_staging` for staging, whose target sets
`set :user, "${PROJECT_NAME}_staging"`. Use whichever
names your own `config/runtime.exs` reads; the example below is for one that
reads Brando's `BRANDO_*` variables.

```bash
export BRANDO_SECRET_KEY_BASE="generate-with-mix-phx-gen-secret"
export BRANDO_DB_URL="postgresql://myapp:password@localhost/myapp_prod"
export BRANDO_URL_SCHEME="https"
export BRANDO_URL_HOST="example.com"
export BRANDO_URL_PORT="443"
export POOL_SIZE="15"
```

<!-- usage-rules:start topic="deployment" -->

> #### Do not set PORT for blue/green {: .warning}
>
> With `deployment type: :blue_green`, systemd sets `PORT` per environment —
> blue and green each get their own. Since `rel/env.sh.eex` sources
> `.envrc.runtime` *after* systemd has set the environment, a `PORT=` line in
> your env file overrides it and puts both colours on the same port.
>
> Florist guards against this: `florist prod bootstrap` and `env:upload` halt
> with an explicit error if they find `PORT=` in the env file. For a `:single`
> deployment, setting `PORT` is fine and expected.

The database user and password in the env file's database URL must match the
target's database user and `FLORIST_DB_PASSWORD_<TARGET>` (for example
`FLORIST_DB_PASSWORD_PROD`), since florist uses those to create the database
user that your app then authenticates as.

<!-- usage-rules:end -->

Upload it with:

```bash
florist prod env:upload
```

### LiveView WebSocket compression

If the endpoint compresses `/live`, include the
[WebSocket limits](installation.md#liveview-websocket-compression) in each
HTTP or HTTPS listener that `config/runtime.exs` replaces. In particular,
`http: [:inet6, port: port]` discards the listener's compile-time limits.
For TLS terminated at a proxy, configure the HTTP listener it forwards to.
Check the deployed limits in the admin's Utilities → System check.

### Encryption secret

Brando encrypts some of what it keeps in the database with `Brando.Crypto`:
users' two-factor secrets, webhook and notification route secrets, MCP and
Figma credentials, and translation work tokens. It also keys the hashes of
recovery codes and passkey user handles with it. A site has one secret for
this, the same in every environment, so a database copied from one
environment to another (production to development to debug a problem,
development to production at launch, staging to production) still reads
them: users keep signing in with their authenticator app and recovery codes,
and webhooks keep their signing secrets.

`mix brando.install` generates the value once, after you accept its changes,
and writes the same value to three places:

| Environment | The value | Read by |
| --- | --- | --- |
| Production and staging | `BRANDO_ENCRYPTION_SECRET` in `.envrc.prod` and `.envrc.staging` | `config :brando, Brando.Crypto, secret: System.fetch_env!("BRANDO_ENCRYPTION_SECRET")` in the prod block of `config/runtime.exs` |
| Development | `config :brando, Brando.Crypto, secret: "…"` in `config/dev.secret.exs` | `config/dev.exs`, which imports the file when it exists |

The installer's diff and `--dry-run` show a marker in place of the value. A
run that stopped before all three files were filled in fills in the rest
when it is run again, with the value the others already hold; files holding
two different values, or a value under 32 bytes, stop it, naming them. `config/dev.secret.exs` is
readable by its owner only, ignored by Git and kept out of the Docker build
by `.dockerignore`: the Dockerfile copies `config/` into the build. Give it
to another developer the way you give them the `.envrc` files. A checkout
without it still runs, encrypting with the endpoint's `secret_key_base`
instead, and then reads nothing that production encrypted.

Without `config :brando, Brando.Crypto, secret:`, Brando uses the endpoint's
`secret_key_base`, which differs per environment; to set up a site that runs
this way, see [The encryption secret](migrating_from_053.md#fix-what-the-tasks-list)
in the migration guide. `mix brando.doctor` warns then, and while the secret
is the same value as `secret_key_base`. With several sites in one
installation (`tenancy_mode: :multi`), the sites share the one secret, as
they share the users table.

Since the secret is not `secret_key_base`, `SECRET_KEY_BASE` can be replaced
whenever it needs to be: everyone is signed out once, and what Brando
encrypted stays readable. The encryption secret itself stays: values
encrypted with it do not decrypt with another, and users would set
two-factor authentication up again.

### Background jobs

Brando runs its background jobs in Oban, with queues and nightly jobs of its
own (`Brando.Supervisor.default_oban_config/0`): the sitemap, the purgers of
soft-deleted entries, old revisions, drafts, activity, form submissions, 404
log rows and webhook deliveries, the clean-up of abandoned uploads and of
media no environment uses, and the scheduled-publishing sweep every ten
minutes. An application's `config :brando, Oban` is laid over that default:

- **Queues** join Brando's by name, and a queue Brando also has takes the
  application's value. `queues: [default: 10, mailers: 5]` raises the
  `default` queue's limit, adds `mailers` and keeps every other queue of
  Brando's. `queues: false` runs no queue at all, say on a web node beside a
  worker node.
- **Cron jobs**, from the Oban configuration (`cron: [crontab: …]`, a
  top-level `crontab:` or the Cron plugin in `plugins:`) and from
  `config :my_app, :cron_jobs`, join Brando's. An entry for a worker Brando
  schedules replaces Brando's entry for it, so
  `{"0 6 * * *", Brando.Worker.SitemapGenerator}` moves the sitemap to 06:00,
  and it runs once. Written with a schedule only, the entry keeps the
  options of Brando's (`Brando.Worker.SiteUsage` its `args`). An entry
  written in both places runs once. `cron: false` or `crontab: false` runs
  no cron job, Brando's included. There is one timezone for all cron jobs:
  Brando's entries are in UTC, and a `timezone:` the application sets for
  its own applies to Brando's as well.
- **Every other key** (`repo`, `testing`, `prefix`, `pruner`, `lifeline`,
  `plugins`, `shutdown_grace_period`, …) replaces Brando's, whichever way
  Oban lets it be written (`pruner: [max_age: 60]` or
  `plugins: [{Oban.Plugins.Pruner, max_age: 60}]`). Oban Pro's
  `DynamicPruner` and `DynamicLifeline` in `plugins:` run in place of Brando's
  pruner and lifeline. `plugins: false` runs no plugin: no cron, pruner or
  lifeline.

```elixir
config :brando, Oban,
  repo: MyApp.Repo,
  queues: [default: 10, mailers: 5],
  cron: [crontab: [{"0 * * * *", MyApp.Worker.Feed}]]
```

To leave out one of Brando's queues or jobs, take the whole configuration
over:

```elixir
config :brando, :oban_defaults, false
```

Brando then starts Oban with the application's `config :brando, Oban` as it
is written, and does not read `:cron_jobs`. Brando's queues and jobs that
the application still wants go in it; `mix brando.doctor` names the queues
content events, webhooks, the search index and notifications need, the
scheduled-publishing sweep and, with `tenancy_mode: :multi`, the site usage
job. Tests run Oban in a testing mode, which starts no queue, cron job or
plugin ([Testing](testing.md#setting-up)).

### Copying a database between environments

With the [encryption secret](#encryption-secret) shared, a database copied
between a site's environments reads as it did where it came from: users sign
in with their authenticator app, recovery codes and passkeys, webhooks and
notification routes keep their secrets and URLs.

Brando keeps a marker in the database (`public.crypto_marker`, one row): a
value encrypted with the installation's secret, and the host of the
endpoint's URL (`url: [host: …]`) that wrote it. A node that serves the
endpoint checks it as it starts, before Oban works a queue. The node waits
up to 30 seconds. If the check times out, the node stops it, logs an error
and continues booting. A shorter PostgreSQL `lock_timeout` or
`statement_timeout` can interrupt the check sooner. In either case, webhooks
and notification routes in a copied database can remain active until a later
start completes the check.
`mix brando.doctor`, `bin/my_app eval`, other Mix tasks and the tests skip
the check. Nothing is forgotten automatically.

**Another host wrote it.** The database is a copy: production's on a
developer's machine, staging's on production, development's on production at
launch. So that the copy calls no real endpoint, every active webhook and
notification route, email routes included, in `public` and every site
environment, is paused by hand, with its secret or URL kept; so is every one
paused for an environment copy, which would otherwise resume when that
environment goes live. The dashboard
says where the database came from and which were paused, with links, to
those who manage webhooks or notification routes, until one of them
dismisses it. Resume the ones this environment should send, on Webhooks and
Notifications under Configuration. This happens once per move: the marker
then takes this host. Jobs that were queued in the copied database (scheduled
publishing, emails, deliveries) run in the copy, and an MCP client connected
to the other environment may have to connect again.

**Another secret wrote it.** The node logs a warning, and `mix
brando.doctor`, Utilities → System check and the dashboard (for superusers)
report an error that counts what this secret cannot read: users' two-factor
secrets, webhooks' secrets, notification routes' URLs, and Figma tokens,
apps, connections and connections being made. Recovery codes and passkeys
are keyed hashes and cannot be tested, so they are not counted. The message
tells the two causes apart, because the fix differs:

- The marker's host is this host: this installation's secret has changed, or
  is mistyped. Put the right one back in `BRANDO_ENCRYPTION_SECRET` (or
  `config/dev.secret.exs`) and restart. Nothing is lost.
- The database came from another host: give this environment that
  installation's secret, and restart. Only when that secret cannot be had,
  forget what this one cannot read, below.

A database without a marker (one older than the marker, or never started by
a serving node) gets one at the next start when everything in it reads with
this secret; otherwise the warning above, with no record of where it came
from, so nothing is paused.

**Forgetting what cannot be read.** Configuration → Encrypted data (for
superusers, reached from the dashboard's notice and the System check),
behind a confirmation and the password, or on the server:

```bash
bin/my_app eval "Brando.Release.forget_unreadable()"
# in development
mix run -e "Brando.Release.forget_unreadable()"
```

It forgets only what does not decrypt, and prints what it did:

- each user whose two-factor secret cannot be read has two-factor
  authentication reset, as an administrator's reset does (recovery codes,
  lockout, sessions and MCP connections end), but keeps their passkeys,
  which do not depend on the secret. They sign in with their password and,
  where the sign-in policy requires it, set two-factor authentication up
  again. A superuser who runs it from the admin keeps the session they run it
  in;
- webhooks and notification routes whose secret or URL cannot be read, among
  those that send or would resume when their environment goes live, are
  paused by hand, their secrets kept. Rotate the secret or replace the URL,
  then resume them;
- Figma credentials that cannot be read are removed, each group as the admin
  removes it: a pasted token; the OAuth app (with the connection made with
  it); the OAuth connection; a connection being made. A readable group stays.

Then it writes the marker with this secret. A marker from another host keeps
that host, so a clean-up run before the copy's first start does not hide the
move: that start still pauses and records it. Something written
meanwhile (a user who sets two-factor authentication up again, a webhook
given a new secret, a Figma connection that lands) stays. It is safe to run
twice or to interrupt: a part that fails is logged, the marker stays as it
was, and running it again finishes the rest.

**One user who cannot sign in.** Someone whose passkey was made for another
domain, or who lost their phone, when there is no second administrator to
reset it:

```bash
bin/my_app eval 'Brando.Release.reset_two_factor("admin@example.com")'
# in development
mix run -e 'Brando.Release.reset_two_factor("admin@example.com")'
```

It does what an administrator's reset does, passkeys included, recorded in
the user's security log as done by the system. `eval` starts a new VM with
the repo and nothing else: no endpoint, so neither function sends the
security emails, and admin tabs open on the server are not told (their
sessions end all the same).

## Bootstrapping a server

Bootstrap sets up everything on a fresh server. Run it once per target:

```bash
florist prod bootstrap
```

This runs through the following steps, in this order:

1. Creates the remote system user and group
2. Creates the directory structure on the server, including the blue and green
   environments
3. Uploads your local `media/` directory
4. Uploads your local `etc/` directory
5. Creates the PostgreSQL database and user
6. Configures systemd services (one per blue/green environment)
7. Configures the web server (Traefik or nginx)
8. Sets up log rotation
9. **Dumps your local database and loads it onto the server**
10. Uploads `.envrc.<flavor>` as `.envrc.runtime`
11. Sets file permissions and ownership
12. Sets up automated database backups (pgbackup and rclone)

> #### Step 9 loads your local database {: .warning}
>
> `bootstrap` seeds the server with a dump of whatever is in your **local**
> development database. Make sure that is the data you want on the server.
>
> When migrating an existing site, the clean way is to prepare locally first:
> pull the old server's dump down, restore it locally, run `mix brando.migrate`
> (and `mix brando.migrate --tenants` with named environments) so the schema
> matches the release you are about to deploy, and only then bootstrap. Step 9 then ships the migrated production data for you.
>
> If you bootstrap with dev data by mistake, replace it afterwards:
>
> ```bash
> florist prod db:drop
> florist prod db:create
> florist prod db:load:local
> ```
>
> Either way, take a final dump during the cutover freeze so you do not lose
> edits made on the old server in the meantime.

Note that step 7 requires the web server to already be installed. With Traefik,
`bootstrap` halts with `Traefik is not installed` unless you have run
`florist prod traefik:setup` beforehand — see the ordering in
[Quick start](#quick-start).

Verify the bootstrap completed successfully:

```bash
florist prod bootstrap:verify
```

### Traefik setup

If using Traefik (recommended for blue/green), install it separately:

```bash
florist prod traefik:setup
```

SSL certificates are issued automatically via Let's Encrypt on the first HTTPS request.

On a multi-site installation, the hosts superusers bind to sites in the admin
need routes too. Brando can keep a file of them, with each host added once its
DNS points at this server, for the proxy's configuration to be built from:
set `file` under `config :brando, Brando.Tenant.ServedHosts` in
`config/runtime.exs`, on a path that survives a deploy (such as one beside
`media/`). The file's format and when a host enters it are in
[Hosts and the reverse proxy](tenancy_and_environments.md#hosts-and-the-reverse-proxy).

## Server directory structure

### Single deployment

```
/sites/prod/myapp/
├── current → releases/1.2.0/    # symlink to active release
├── releases/
│   ├── 1.1.0/
│   └── 1.2.0/
│       ├── bin/myapp            # release binary
│       ├── lib/                 # compiled code
│       ├── priv/static/         # built CSS/JS (baked into release)
│       └── .envrc.runtime       # environment variables
├── media/                       # persistent media uploads
├── site_assets/                 # uploaded frontend asset sets (beside media/)
├── sites/                       # site storage and static-site builds (beside media/)
├── log/                         # application logs
├── sql/                         # database backups
└── etc/                         # configuration files
```

### Blue/green deployment

```
/sites/prod/myapp/
├── blue/
│   ├── current → releases/1.2.0/
│   └── releases/
│       └── 1.2.0/
│           └── media → ../../../media   # symlink to shared media
├── green/
│   ├── current → releases/1.1.0/
│   └── releases/
│       └── 1.1.0/
│           └── media → ../../../media   # symlink to shared media
├── active-environment           # contains "blue" or "green"
├── media/                       # shared between blue and green
├── site_assets/                 # beside media/, so shared too
├── sites/                       # beside media/, so shared too
├── log/
├── sql/
└── etc/
```

<!-- usage-rules:start topic="deployment" -->

Key points:

- Blue and green each run their own systemd service on separate ports
- Media is shared via symlinks (Florist creates these automatically); Brando
  keeps `site_assets/` and `sites/` beside the directory the link leads to
- Only the `active-environment` file and web server config determine which
  environment receives traffic
- Florist keeps the last 5 releases per environment and cleans up older ones

<!-- usage-rules:end -->

## The Docker build

Brando projects use a multi-stage Dockerfile that builds the OTP release:

```
Stage 1: deps          → mix deps.get
Stage 2: compile_deps  → mix deps.compile
Stage 3: compile_app   → mix compile
Stage 4: assets_backend  → pnpm build (admin Svelte app)
Stage 5: assets_frontend → pnpm build (site CSS/JS via Vite + EuropaCSS)
Stage 6: digest        → mix brando.digest (fingerprint static assets)
Stage 7: release       → mix release (create OTP release tarball)
```

<!-- usage-rules:start topic="deployment" -->

Assets (CSS, JS) are built inside the Docker container and baked into the release
at `priv/static/`, so everything ships as one tarball.

`mix brando.install` writes Brando's
[Dockerfile](https://github.com/brandocms/brando/blob/main/priv/templates/brando.install/Dockerfile)
and `.dockerignore` when the application has none. An existing Dockerfile,
such as `mix phx.gen.release --docker`'s, is kept, with a notice naming what
Brando's build needs that it lacks: the `assets_backend` and
`assets_frontend` stages, `mix brando.digest`, and the release built in
`/opt/app`. phx.gen.release's Dockerfile builds a runtime image instead,
which Florist does not use. To switch to Brando's, move yours aside and rerun
the installer.

Brando's Dockerfile builds on `twined/fehn:4.2`: Elixir 1.20.4 on OTP
28.5.0.8, on Ubuntu 24.04, the versions Brando's CI tests with and a new
install's `.tool-versions` pins. Brando requires Elixir 1.18 or newer, so a
Dockerfile from an earlier install that builds on an older tag (`4.0` has
Elixir 1.17, the `3.x` tags older ones) cannot compile it: change its
`FROM … twined/fehn:<tag>` line to the 4.2 variant for the server's Ubuntu
release (below). `mix brando.gen.backend --upgrade` rewrites other parts of
the Dockerfile but not `FROM`; it names an older tag in a notice.

The release runs on the server outside Docker, with the ERTS and NIFs such as
`:crypto` built in the image, so the image's Ubuntu release decides which
servers it starts on: a server with an older glibc, or without the OpenSSL
the `:crypto` NIF links, cannot start it, which shows as
`GLIBC_2.3x not found` or a `:crypto` that fails to load. Pick the fehn 4.2
variant that matches the server's Ubuntu release:

| Server       | `FROM` image                                      | Elixir, OTP      | glibc, OpenSSL |
| ------------ | ------------------------------------------------- | ---------------- | -------------- |
| Ubuntu 24.04 | `twined/fehn:4.2` (the same image as `4.2-noble`) | 1.20.4, 28.5.0.8 | 2.39, 3.0      |
| Ubuntu 22.04 | `twined/fehn:4.2-jammy`                           | 1.20.4, 28.5.0.8 | 2.35, 3.0.2    |
| Ubuntu 20.04 | `twined/fehn:4.2-focal`                           | 1.19.5, 28.4.3   | 2.31, 1.1.1f   |

hexpm no longer publishes current Elixir and OTP for Ubuntu 20.04, so
`4.2-focal` has Elixir 1.19.5 on OTP 28.4.3, behind the other variants.
Brando's CI runs its tests on Elixir 1.20.4 and OTP 28.5.0.8, and compiles
Brando on Elixir 1.18.1 and OTP 27.2, the oldest it supports; it does not run
the tests on 1.19.5. A site that builds on it pins Erlang 28.4.3
and Elixir 1.19.5-otp-28 in its `.tool-versions` or `.mise.toml`, to develop on
what its releases are built with. Moving a 20.04 server to Ubuntu 22.04 or
24.04, or to a new server, is the better path.

Check the server before its first deploy from a new image:

```bash
lsb_release -a    # the Ubuntu release
ldd --version     # glibc: no older than the image's
openssl version   # OpenSSL: the image's major version
```

The fehn 4.0 and 4.1 images are Ubuntu 24.04, so a site moving from them to
`4.2` needs nothing new on a server that already runs their releases. The
fehn 3.x images are Ubuntu 20.04: a site moving from 3.x keeps its server on
`4.2-focal`, or on `4.2-jammy` or `4.2` once the server is upgraded to 22.04
or 24.04 (or the site moves to a new server).

Florist sends the build context, the project directory, to the Docker daemon
on every build, and that daemon may be remote. The `.dockerignore` keeps out
dependencies and build output, `node_modules`, `media/`, Florist's
`release-archives/` and `sql/` dumps, the `.envrc*` files with secrets and
`config/dev.secret.exs`, the development copy of the
[encryption secret](#encryption-secret).
With `multi` it also keeps out each site project's `assets/sites/*/node_modules`
and `assets/sites/*/dist`: the release does not serve a site's build, which
is uploaded as the site's asset set. `mix brando.gen.site --site KEY` adds
those two to an existing `.dockerignore` when it creates a site's project.
An existing `.dockerignore` gets the exclusions it misses appended, with
`.envrc*` unless one pattern already covers every `.envrc*` name (exact names
such as `.envrc.prod` leave a `.envrc.prod.bak` in the context). An appended
line comes last, so it would override a `!` exception that re-includes part
of what it covers: such exclusions are named in a notice instead. Exceptions
that cannot touch them, such as phx.gen.release's `!.git/HEAD`, do not stop
the rest being appended. `priv/static` is excluded too: the build makes it from the two
asset projects, so keep static files such as images and fonts in
`assets/frontend/public`, which Vite copies there. A file left in
`priv/static` works in development and is missing from the release, so the
installer takes out the ones `mix phx.new` writes: its `favicon.ico` goes
(Brando writes its own to `assets/frontend/public`), and `images/logo.svg`
moves to `assets/frontend/public/images/logo.svg`. With the CMS public site,
which a new install adds unless given `--no-public-site`, its `robots.txt` goes too, with `robots.txt` in `static_paths/0` of the web module,
so `BrandoWeb.SEOController` answers `/robots.txt` in development as in the
release. Without the public site, `robots.txt` moves to
`assets/frontend/public/robots.txt`, and `Plug.Static` serves the frontend
build's copy. Only files still as phx.new wrote them are touched; a changed one is
kept, with a notice saying where it belongs.

Both asset stages install with the pnpm version pinned in the Dockerfile and
`pnpm install --frozen-lockfile`, so commit `assets/backend/pnpm-lock.yaml` and
`assets/frontend/pnpm-lock.yaml`. `mix brando.assets.setup` writes them. Each
stage copies its `pnpm-workspace.yaml` with them: it holds pnpm's settings,
the install scripts pnpm may run among them, and without it the install fails
on the first package with one. After
updating BrandoJS, from npm or through Yalc, run `pnpm install` in
`assets/backend` and commit the lockfile it changes; the build stops on a stale
one rather than resolving different packages. The admin stage installs
BrandoJS from npm, or copies `assets/backend/.yalc` when the admin takes it
from a checkout (`mix brando.assets.setup --local`); a deploy then ships
whatever that copy holds.

<!-- usage-rules:end -->

### Source maps

Source maps are kept out of the release. Vite builds them with
`sourcemap: 'hidden'`, so the scripts carry no `sourceMappingURL` comment, and
`mix brando.digest` deletes every `*.map` file under `priv/static` before the
release is assembled. Pass `--keep-source-maps` to the digest task if a site
should publish them after all.

To keep readable stack traces in Sentry, upload the maps in the
`assets_frontend` stage, before the digest deletes them. The generated
Dockerfile does this when it gets a `sentry_auth_token` build secret:

1. Commit `assets/frontend/.sentryclirc` with the organisation and project
   (add `url` for a self-hosted Sentry). It holds no secret:

   ```ini
   [defaults]
   org = my-org
   project = my-site
   ```

2. Create an auth token with the `project:releases` scope and pass it to the
   build as a secret. It never lands in an image layer:

   ```bash
   export SENTRY_AUTH_TOKEN=sntrys_...
   docker build --secret id=sentry_auth_token,env=SENTRY_AUTH_TOKEN .
   ```

The step injects debug IDs into the built scripts and uploads the maps with
`sentry-cli`, so Sentry pairs them with an event without a matching release
name. Your frontend still has to report errors with `@sentry/browser`. Without
the secret the step does nothing. `sentry-cli` is installed in an earlier step
that has no secret mounted, at an exact version (`ARG SENTRY_CLI_VERSION`), so
nothing fetched from npm runs while the token is in the environment. Raise the
version after reading the release notes, or pass
`--build-arg SENTRY_CLI_VERSION=…`.

Projects generated before 0.55 move their frontend maps to
`priv/static/assets/__srcmaps/`, which `Plug.Static` serves. The digest
deletes them there too. To upload them, replace those `mkdir`/`mv` lines
with the `RUN --mount=type=secret,id=sentry_auth_token` step from the
[Dockerfile template](https://github.com/brandocms/brando/blob/main/priv/templates/brando.install/Dockerfile).

## Deploying

### Full deploy (build + upload + activate)

```bash
florist prod release:deploy
```

This single command:

1. Builds the Docker image and creates the release tarball
2. Copies the tarball from the Docker image
3. Uploads it to the server via SSH
4. Unpacks and activates it

For blue/green deployments specifically:

1. Identifies the inactive environment (blue or green)
2. Unpacks the release to the inactive environment
3. Creates the media symlink
4. Starts the inactive environment's systemd service
5. Polls the health endpoint until it responds 200
6. Updates the web server config to route traffic to the new environment
7. Stops the old environment

Skip the pre-deploy database backup with `--skip-backup`.

### Step-by-step deploy

If you prefer more control, run each step individually:

```bash
# Build
florist prod release:build

# Extract from Docker
florist prod release:copy_from_docker

# Upload to server
florist prod release:upload

# Unpack and activate
florist prod release:unpack
```

### Running migrations

Public migrations run before the new release starts. Its code expects them,
and with tenancy it reads the site registry (`public.sites` and
`public.environments`) at boot: a release deployed before a migration that
changes those tables stops there, with
`ERROR 42703 (undefined_column) column e0.redirect_hosts does not exist` and
`application_start_failure`, and starts once the migration has run. Brando
refuses to serve with half a registry rather than guess.

With a release, run the new release's migrator before starting it.
`eval` does not start the application, so it works while the release cannot
boot:

```bash
bin/my_app eval "MyApp.ReleaseTasks.migrate()"
# With named environments, after the public migrations:
bin/my_app eval "MyApp.ReleaseTasks.migrate_tenants()"
```

`ReleaseTasks.migrate/0` runs what `mix brando.migrate` runs locally (the
same as `mix ecto.migrate`), and `migrate_tenants/0` what
`mix brando.migrate --tenants` runs.

With Florist, a deploy that brings a public migration runs it as part of the
deploy:

```bash
florist prod release:deploy --migrate
```

`--migrate` (or `--run-migrations`) runs `ReleaseTasks.migrate()` from the
release the deploy just installed, after starting it: neither layout migrates
before the new release starts (tracked in
[brandocms/florist#5](https://github.com/brandocms/florist/issues/5)). A
migration that fails is reported, and the deploy goes on. Do not assemble a
deploy from `release:unpack` and the other steps to migrate in between:
`release:deploy` also links the release's shared media folder, takes the
pre-deploy database backup and records the deploy that `rollback` reads.

- On a single deployment, the deploy points `current` at the new release,
  restarts the service, and then migrates. From the restart until the
  migration has run, the new release runs against the old schema; when the
  migration changes a table it reads at boot, it stops at boot, and the site
  is down until the migration has run. Florist's service restarts on failure,
  but whether it is running again when the migration ends depends on whether
  systemd's start limit stopped the restarts meanwhile. Check, and restart it
  if it is not:

  ```bash
  florist prod status
  florist prod service:restart
  ```

- With blue/green, the new release goes to the inactive environment, which
  is started and then migrated from its own release, before its health
  check, while the active environment keeps serving. From the migration
  until the traffic switch, and through the drain before it is stopped (for
  as long as it runs, with `--keep-old-env`), the old release runs against
  the new schema. Whether a new environment that
  stopped at boot before the migration passes the health check after it (ten
  tries, three seconds apart) is uncertain: it depends on systemd having
  restarted it. When the health check fails, the deploy is aborted and the
  old environment keeps serving, on the migrated schema.

`florist prod db:migrate` on its own runs `ReleaseTasks.migrate()` from the
release that is current: `current` on a single deployment, the active
environment's release with blue/green. After a blue/green deploy that was
aborted, that is still the old release, which does not have the new
migration files, so it migrates nothing; deploy again with `--migrate`.
After a deploy whose migrations change nothing the release reads at boot,
it can run on its own:

```bash
florist prod release:deploy
florist prod db:migrate
```

Neither runs `migrate_tenants/0`: with named environments, run it with
`bin/my_app eval` on the server after the public migrations.

### Data tasks in a release

A release has no Mix, so an upgrade step that names a Mix task to run against
the database (such as `mix brando.entries.resave`) runs differently on a
server. These have a release form:

| In development | In a release |
| --- | --- |
| `mix brando.migrate` | `bin/my_app eval "MyApp.ReleaseTasks.migrate()"` ([Running migrations](#running-migrations)) |
| `mix brando.migrate --tenants` | `bin/my_app eval "MyApp.ReleaseTasks.migrate_tenants()"` |
| `mix brando.entries.resave` | `bin/my_app rpc "Brando.Content.Resave.run()"` |
| `mix brando.modules plan --release` / `apply --release` | `bin/my_app rpc "Brando.Content.Definitions.Release.status()"` / `"Brando.Content.Definitions.Release.apply!([\"uid\"], user: 1)"` ([Applying a release's definitions](module_definitions.md#applying-a-release-s-definitions)) |
| `mix brando.identifiers.sync` | Configuration → Utilities → Sync identifiers, in each environment with tenancy |
| `mix brando.translations.split_galleries` | `bin/my_app rpc "Brando.Translations.SharedGalleries.repair()"` |
| `mix brando.translations.resync` | `bin/my_app rpc "Brando.Translations.queue_syncs()"` |
| `mix brando.doctor` | Configuration → Utilities, the System check card |
| `mix run -e "Brando.Release.forget_unreadable()"` | `bin/my_app eval "Brando.Release.forget_unreadable()"` ([Copying a database between environments](#copying-a-database-between-environments)) |
| `mix run -e 'Brando.Release.reset_two_factor("…")'` | `bin/my_app eval 'Brando.Release.reset_two_factor("…")'` |
| `mix run -e "Brando.Release.refresh_bunny_videos()"` | `bin/my_app rpc "Brando.Release.refresh_bunny_videos()"` ([Playback quality](videos.md#playback-quality)) |
| `mix brando.seeds.remove_defaults` (`--yes`) | `bin/my_app rpc "Brando.Setup.Seeds.remove_defaults()"` (`remove_defaults(yes: true)`; [Removing the demo](installation.md#removing-the-demo)) |

`Brando.Content.Resave.run/1` re-renders and stores every entry's blocks, as
the Mix task does, with the task's options as keywords:
`Brando.Content.Resave.run(blueprint: "MyApp.Projects.Project")`, and with
tenancy `site: "acme"` and `environment: "production"`. It prints the same
report. An option it does not take, or a site or environment that does not
exist, stops it before it re-saves anything, and it says why. Any running
release can run it, whatever its `ReleaseTasks` holds. `MyApp.ReleaseTasks`
generated by `mix brando.install` today also has `resave_entries/1`, which
passes its options on: `bin/my_app rpc "MyApp.ReleaseTasks.resave_entries()"`.

Run it with `rpc` on the running release: it re-saves on the node that
serves the site, and says what it reloads. Each pass (with tenancy, one per
environment) begins by refreshing its render inputs on that node (the
identity, globals and menus, and the cached modules, containers, palettes and
fragments), and fragments are re-saved first, so pages render the fragments'
new HTML. Fragments whose module code embeds another fragment with
`{% fragment … %}` or `<.fragment …>` are re-saved again after the rest, until
their HTML stops changing (at most five rounds; the report names any that
still changed). When done it empties the node's whole query cache (every site's
and environment's pages and fragments) and rebuilds the site caches of the
context it runs in, which with tenancy is none: each environment's identity,
globals and menus were rebuilt as its pass began, and its SEO and palettes
are left as they were. Other nodes keep their caches: clear them under
Configuration → Utilities → Clear caches, or restart them. With blue/green, run it from the active environment's
release. A closed `rpc` session does not stop it: lines it can no longer
print are dropped, and it reloads the caches when done.

With the release stopped, `bin/my_app eval "MyApp.ReleaseTasks.resave_entries()"`
starts the application in a VM of its own, re-saves, and stops. That VM
serves nothing (the endpoint's `server: false`), runs no Oban queues or cron
(Oban in `testing: :manual`, Brando's and one configured under the
application's name), writes no served hosts file (`Brando.Tenant.ServedHosts`
without its `file`) and, without distribution, joins no cluster. The rest of
the application's supervision tree starts as at boot, so a process of its own
that acts by itself once started (scheduled work outside Oban, say) runs in it
too. A server started meanwhile keeps what it cached, so empty its caches
afterwards with `florist prod cache:clear` or in its admin.

An application whose `ReleaseTasks` was generated before `resave_entries/1`
existed can add it next to `migrate/0`; the upgrade hook's notice
(`mix igniter.upgrade brando`) gives it:

```elixir
def resave_entries(opts \\ []) do
  Brando.Content.Resave.run(opts)
end
```

A site with static delivery (`:static`) keeps serving its published build,
whether the installation serves it (strategy `:local`) or a static host does
(`rsync`, `s3`): re-saving changes what the next build renders, so build and
deploy the site again for the change to show.

The other data tasks (`mix brando.images.adopt`,
`mix brando.repair.legacy_media`, `mix brando.check.legacy_conversion`,
`mix brando.check.image_texts`) have no release form. Run them from a
checkout against the server's database, or against a copy that is then
restored to the server; `images.adopt` also needs the server's media.

## Rollback

> #### Application rollback versus static-site rollback {: .info}
>
> `florist prod rollback` switches the running OTP release (and optionally its
> database). In `/admin/config/publishing`, **Roll back** republishes an older
> `sites/{site_key}/ssg/builds/{version}` artifact to that site's rsync or S3
> target. Static artifacts live outside release `priv/static`, so they survive
> blue/green switches and Florist release pruning.

### Blue/green rollback (instant, zero-downtime)

```bash
florist prod rollback
```

This switches traffic back to the previous environment. Since both environments
remain on disk with their releases, the switch is instant.

### Rollback to a specific version

```bash
# List available versions
florist prod rollback --list

# Rollback to a specific version
florist prod rollback --to=1.1.0
```

### Rollback with database restore

```bash
florist prod rollback --restore-db
```

Restores the database backup that was taken before the deployment you're rolling
back from.

### Stored versions of entries

With `config :brando, store_entry_documents: true`, revisions, pending translations and applied proposals
are stored in a format that older Brando releases can't read. Turn it on in a deploy of its own, once every
node, job worker and rollback target runs a release that reads it. [The stored
format](revisions.md#the-stored-format) says what a rollback past that costs.

### Pinning releases

Prevent a release from being cleaned up (Florist keeps the last 5 by default):

```bash
florist prod release:pin --id=1.1.0
florist prod release:unpin --id=1.1.0
```

## Blue/green environment management

```bash
# Check which environment is active and their status
florist prod env:status

# Manually switch traffic to the other environment
florist prod env:switch

# Force switch to a specific environment
florist prod env:switch:blue
florist prod env:switch:green

# Check health of the active environment
florist prod env:health
```

## Database operations

```bash
# Create database and user (done during bootstrap)
florist prod db:create

# Run migrations from the current release (see Running migrations)
florist prod db:migrate

# Backup remote database
florist prod db:dump

# Download latest backup to local sql/ directory
florist prod db:download

# Replace remote database with local data
# WARNING: destroys all remote data
florist prod db:load:local

# Dump local database to sql/
florist local db:dump
```

### Automated backups

Set up daily PostgreSQL backups:

```bash
florist prod pgbackup:setup
```

With `set :pgbackup_enabled, true` in the target's database settings,
Florist uploads the project's `etc/pgbkup.sh` and runs it from the postgres
user's crontab. The installer does not write it; copy Brando's before the
first `bootstrap` or `pgbackup:setup`:

```bash
mkdir -p etc
cp deps/brando/priv/templates/brando.install/etc/pgbkup.sh etc/pgbkup.sh
chmod +x etc/pgbkup.sh
```

It backs up every database on the server to `/backups/postgres`; its
settings are at the top of the file.

Optionally sync backups to cloud storage (DigitalOcean Spaces, S3, etc.):

```bash
florist prod rclone:setup
```

## Media files

```bash
# Download media from server to local
florist prod media:download

# Upload local media to server (requires confirmation)
florist prod media:upload
```

Both commands use rsync with compression and progress reporting.

## Service management

```bash
florist prod service:start
florist prod service:stop      # requires confirmation
florist prod service:restart
florist prod service:status
```

### Debugging startup issues

If the application won't start, run it in the foreground to see errors directly:

```bash
florist prod service:debug
```

This stops the systemd service and runs the release binary in foreground mode,
showing all output in your terminal.

## Logs

```bash
# Tail application logs in real-time
florist prod logs:tail

# Show last 100 lines
florist prod logs:show

# Search logs for a pattern
florist prod logs:grep

# Show systemd service logs
florist prod logs:systemd

# Display current environment variables on server
florist prod logs:env
```

## Web server management

### Traefik

```bash
florist prod traefik:setup          # install and configure
florist prod traefik:status         # check service status
florist prod traefik:restart        # restart service
florist prod traefik:upload_config  # upload config files
florist prod traefik:certs          # check SSL certificate status
florist prod traefik:dashboard      # open SSH tunnel to dashboard
```

### nginx

```bash
florist prod nginx:test     # test config for errors
florist prod nginx:reload   # reload config (zero-downtime)
florist prod nginx:restart  # restart service
florist prod nginx:status   # check status
```

## Other commands

```bash
# Block/allow search engine indexing
florist prod noindex:enable
florist prod noindex:disable
florist prod noindex:status

# Clear Brando application cache
florist prod cache:clear

# Show overall status
florist prod status

# Upload configuration files
florist prod bootstrap:upload_etc

# Upload/reload environment variables
florist prod env:upload
florist prod env:reload    # upload + restart service
```

## Typical deployment workflow

### First time setup

```bash
# 1. Configure
florist init
# Edit florist.config.exs with your server details
florist local config:generate

# 2. Create .envrc.<flavor> (e.g. .envrc.prod) — uploaded as .envrc.runtime
# Add to .gitignore

# 3. Bootstrap server (Traefik first: bootstrap checks it is installed)
florist prod traefik:setup    # if using Traefik
florist prod bootstrap

# 4. First deploy, migrating from the new release
florist prod release:deploy --migrate

# 5. Verify
florist prod status
florist prod logs:tail
```

### Regular deployments

```bash
# Make your changes, commit, then:
florist prod release:deploy
# Or, when the release brings migrations:
florist prod release:deploy --migrate
```

When the deploy brings a public migration, deploy with
`florist prod release:deploy --migrate`. On a single deployment the site is
down from the restart until a migration of a table the release reads at boot
has run; [Running migrations](#running-migrations) has what each layout does.

### Emergency rollback

```bash
# Instant rollback (blue/green)
florist prod rollback

# Check it worked
florist prod env:status
florist prod logs:tail
```

## Troubleshooting

### Health check fails during deploy

```bash
# Check what's happening
florist prod logs:tail

# Run manually to see startup errors
florist prod service:debug

# Common causes:
# - Missing environment variables in .envrc.runtime
# - Database connection issues
# - Port conflict
```

### Can't connect via SSH

```bash
# Test connection manually
ssh deploy@prod.example.com

# Ensure SSH key is loaded
ssh-add -l

# Add server to known_hosts
ssh-keyscan prod.example.com >> ~/.ssh/known_hosts
```

### Application starts but pages don't load

```bash
# Check web server
florist prod traefik:status    # or nginx:status

# Check active environment
florist prod env:status

# Check environment variables
florist prod logs:env
```
