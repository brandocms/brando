# Installation

Install Brando into a Phoenix application through Igniter, review the source
diff, then run `mix brando.setup` to build the assets, create the database and
the first account, and seed a homepage. Existing Phoenix routes, templates,
tests, configuration, secrets and dependency choices are preserved.
Conflicting generated files stop the plan, including with `--yes`.

## Prerequisites

- Elixir 1.18 or newer, and PostgreSQL.
- Node.js 24 and pnpm 12, for the admin's and the site's Vite builds.
- A build environment Image and Vix support, for image processing with
  libvips.
- Yalc, while Brando is a development version (`-dev`, such as 0.55.0-dev).
  The admin's JavaScript and CSS, BrandoJS (`@brandocms/brandojs`), is
  published to npm with every Brando release at the same version; a
  development version has no npm release, and the admin takes BrandoJS from
  Brando's source through Yalc (see [Build assets](#build-assets)).
- The Phoenix and Igniter project generators:

  ```sh
  mix archive.install hex phx_new
  mix archive.install hex igniter_new
  ```

  Use `phx_new` 1.8.13 or newer: an older generator selects LiveView
  `~> 1.1.0`, which cannot resolve with Brando's LiveView 1.2 (see
  [Installing into an existing application](#installing-into-an-existing-application)).

[Toolchain pins](#toolchain-pins) lists the exact versions Brando is tested
with.

## Choose install options

The installer writes these choices into the application's source, so decide
them before installing. Without options, a new install has one site (tenancy
mode `none`), placeholder deployment hosts and the CMS public site at `/`.

| Option | Use it for | Details |
| --- | --- | --- |
| `--tenancy-mode single --site-key my-site` or `--tenancy-mode multi` | One named site, or several sites in one installation | [Install options](#install-options) |
| `--domain example.com`, with `--staging-domain` and `--origin` | The production and staging hosts and other trusted origins, for `check_origin` and the Florist environment files | [Deployment hosts](#deployment-hosts) |
| `--no-public-site` | Keeping Phoenix's homepage and installing the admin alone | [Add CMS public pages](#add-cms-public-pages) |
| `--ai` | AI actions on fields, alt text drafts and the content assistant | [AI](#ai) |
| `--interactive` | Being asked for the choices left out | [Install options](#install-options) |
| `--dry-run` | Previewing the changes without writing them | [Install options](#install-options) |
| `--yes` | Accepting the changes without the prompt; a conflicting file still stops the install | [Install options](#install-options) |

Add them at the end of the install command in the next step.

## Install Brando

> #### Brando 0.55 is not on Hex yet {: .warning}
>
> Until it is, write `brando@github:brandocms/brando` where the commands below
> say `brando`. [Where Brando comes from](#where-brando-comes-from) has the
> other forms.

For a new application, run this from a folder outside any Mix project (from
inside one, `mix igniter.new` fails on Elixir 1.20.4):

```sh
mix igniter.new my_app --with phx.new \
  --with-args="--no-install --no-assets --no-dashboard --no-mailer" \
  --install brando
cd my_app
```

`mix igniter.new` creates the application with `mix phx.new`, adds Igniter,
and runs Brando's installer with the options it does not use itself.
`--with-args` goes to `mix phx.new`, not to Brando. `--no-install` leaves
fetching dependencies to Igniter, which fetches them once Brando is added.
`--no-assets` leaves out esbuild and Tailwind, since Brando installs its own
Vite builds. `--no-dashboard` leaves out Phoenix LiveDashboard, which Brando
does not use. `--no-mailer` leaves out phx.new's Swoosh mailer, because
`mix brando.gen.mail` creates one in [Run setup](#run-setup).

For an existing application, commit it first, so `git diff` shows the install
afterwards. Then, from its root:

```sh
mix igniter.install brando
```

Once Brando is a dependency, `mix brando.install` runs the same installer with
the same options. [Installing into an existing application](#installing-into-an-existing-application)
covers adding the dependency by hand, applications from an older Phoenix
generator and existing `/admin` routes.

### Where Brando comes from

Igniter reads the package's source from its name:

- `brando`: the Hex package.
- `brando@github:brandocms/brando`: GitHub's default branch.
  `brando@github:brandocms/brando@<ref>` takes a tag, branch or commit.
- `brando@path:/absolute/path/to/brando`: a local checkout, for working on
  Brando itself. See [Installing from a Brando checkout](#installing-from-a-brando-checkout).

Brando's installer keeps the dependency as you declared it. A release's Docker
build fetches dependencies from `mix.exs` and cannot see a checkout outside
the project, so deploy a site that takes Brando from Hex or GitHub.

## Review the changes

Igniter prints the changes and asks before writing them. A generated file that
conflicts with one of the application's own stops the plan, and ambiguous
modules or unsupported layouts produce instructions before anything is
written. After the diff come the installer's notices: what it kept, and what
is left to do by hand, such as a changed homepage it did not replace or
placeholder hosts. [What the installer writes](#what-the-installer-writes)
describes the changes.

To read the install as a Git diff in a new application, create it with
`mix phx.new my_app --no-install --no-assets --no-dashboard --no-mailer`
instead, commit it, and install from inside it as an existing application.
Read `git diff`, with `git status` for the new files.

Once the changes are written, review `config/brando.exs` and the application's
database and endpoint settings, which setup uses to create the database. The
default language is English: add other languages to `config/brando.exs`
before setup, which seeds content for each configured language (with `single`
tenancy, the site setup creates takes them as its languages; see
[Languages and translations](i18n.md#configure-content-and-interface-languages)).

<!-- usage-rules:start topic="generators" -->

## Run setup

```sh
mix brando.gen.mail
mix compile --warnings-as-errors
mix brando.setup
```

`brando.gen.mail` reuses the application's Swoosh mailer or creates
`MyApp.Mailer`, and points Brando at it for password resets and form
notifications; [Auxiliary generators](generators.md#auxiliary-generators) has
the details. An application that already had a mailer before installing can
skip it.

`brando.setup` composes the operational steps an installed application needs:
asset builds, `ecto.create`/`ecto.migrate`, a superuser account, and default
content seeds. Each step is skipped when its result already exists, so a rerun
after a failure resumes instead of duplicating. Skip steps with `--no-assets`,
`--no-db`, `--no-account` and `--no-seeds`. The seeded homepage and footer
are a demo built from seven modules; `--no-demo` seeds the same content
without it: identity, SEO, the `main` menu, an empty `index` page and an empty
footer fragment, with no modules (see [Seeded content](#seeded-content)).
Setup prompts for anything it needs;
for an unattended run, supply `--email`, `--name` and `--password` for the
account and `--base-url` and `--description` for the seeded site identity. The
account logs in with the password given here; it is not asked to change it on
first login. With `single` or `multi` tenancy, content belongs to a site's
environment, and setup asks for no base URL or description. With `single`,
setup provisions the site after the account: the configured `site_key`, named
after `:app_name`, in the configured languages, with Production and Staging
environments and the account as its creator. Provisioning gives it the content
setup seeds without tenancy. A site with that key that exists is left alone,
and a site that cannot be created stops setup with the reason. With `multi`,
setup seeds nothing: sites are created at `/admin/sites`, and each gets that
content then. Setup says which in its output, and that `--base-url` and
`--description` (and, with `multi`, `--no-demo`) are unused when they are
given; `--no-seeds` skips the site too. With `single`, `--no-demo` gives the
site its content without the demo; with `multi`, untick **Start with demo
content** when creating a site at `/admin/sites`.
`--source PATH` hands a Brando JavaScript source to asset setup. Setup ends
with `Setup complete.`; [Running the steps separately](#running-the-steps-separately)
describes each step as its own task.

<!-- usage-rules:end -->

With `multi`, create sites after setup, at `/admin/sites` or with
`Brando.Tenant.Setup.create_site/3`, as
[Sites and environments](tenancy_and_environments.md#provision-sites-and-initial-environments)
describes. Provisioning gives each site the content setup seeds without
tenancy (see [Seeded content](#seeded-content)).

## Sign in

```sh
mix phx.server
```

Open `http://localhost:4000/admin/login` and sign in with the account setup
created. In development, `mix phx.server` also starts the admin's and the
site's Vite dev servers (see [Vite dev servers](#vite-dev-servers)). Group
authorization is set up separately, in [Authorization](authorization.md).

## Open the homepage

Open `http://localhost:4000/`. Setup seeded a published page with URI `index`,
marked as the homepage and rendered with the `index.html` template, built from
the [seeded modules](#seeded-content) (with `--no-demo`, the page has no
blocks yet). Edit it in `/admin/pages`, or replace it
with your own. With `single` tenancy the page is in the site setup created,
in Production and Staging, and `http://localhost:4000/` shows Production's: in
`single`, a host that no environment has as its domain answers from the live
environment. With `multi`, provisioning seeds the page in each site, which
answers on its environments' hosts.

Without the seeds, `/` responds 404 until a homepage exists: in
`/admin/pages`, create a page with URI `index`, mark it as the homepage,
choose `index.html` and publish it. Other pages can use `default.html`. An
application installed with `--no-public-site` keeps Phoenix's homepage, and
its Brando pages have no public routes until
[Add CMS public pages](#add-cms-public-pages).

## Install options

```sh
mix brando.install --tenancy-mode single --site-key my-site
mix brando.install --tenancy-mode multi
mix brando.install --interactive
```

A new install defaults to `none` without a prompt. Omitted flags on a rerun keep
the existing mode and site key. Follow
[Sites and environments](tenancy_and_environments.md) when using `single` or
`multi`; changing the source setting does not migrate existing data.

`--interactive --tenancy-mode single` asks only for the missing site key.
`--yes` accepts the diff; it neither enables guided questions nor permits replacing
conflicting files. `--dry-run` previews source without applying it. In a
terminal, `--dry-run` asks how to show the diff, and option 1 prints all of it.
Without a terminal, `--dry-run --yes` prints only the moves and removals of an
install-sized diff. To review the whole change, commit the application before
installing, install, and read `git diff` (with `git status` for the new files).
`--no-tenancy-prompt` turns the questions off, even with `--interactive`.

The installer discovers custom namespaces and allows `--module`, `--web-module`,
`--admin-module`, `--repo`, `--router` and `--endpoint` selection. Ambiguous modules
and unsupported application layouts produce instructions before files are written.
Umbrella roots are not supported.

### AI

```sh
mix brando.install --ai
```

Brando's AI features (AI actions on fields, Write with AI, alt text and meta
description drafts, the content assistant) call models through the optional
`req_llm` dependency. `--ai` adds `{:req_llm, "~> 1.29"}` to `mix.exs`; a
rerun with `--ai` adds it to an installed application. Without it, Brando
runs with AI unavailable and the admin shows no AI actions. With it, set a
model and an API key as [Content assistant](content_assistant.md#configure-a-model)
describes.

## Deployment hosts

```sh
mix brando.install --domain example.com
mix brando.install --domain example.com --staging-domain preview.example.net \
  --origin '//*.agency.example' --origin 'https://cms.example.org:8443'
```

`--domain` is the production domain and `--staging-domain` the staging host,
by default `staging.<domain>`. `--origin` adds a trusted origin and can be
repeated: `//host`, `//*.host` or `http(s)://host`, each with an optional port;
a wildcard needs at least two labels after it (`//*.example.com`, not
`//*.com`). A domain is a bare host name, without a scheme, port or path, and
not an IP address. Invalid values stop the install with an issue.

The installer writes:

- With `--domain`, `check_origin` for the endpoint in `config/prod.exs`:
  `//<domain>`, `//www.<domain>` (for a `www.` domain, the name without
  `www.`), `//<staging host>`, each `--origin`, and the
  `PHX_HOST` of any `.envrc.prod` or `.envrc.staging` already there. Staging
  runs the prod release with its own environment file, so its host is listed
  here too. The list replaces Phoenix's default check against the endpoint's
  URL host. It names hosts, not every subdomain: a page on a subdomain
  someone else controls (a forgotten DNS record, a hosted service) could
  otherwise open the admin's socket with an editor's cookies. Add every other
  host that serves LiveView pages or the admin, or Phoenix refuses their
  sockets: each site domain of a multi-site installation
  (`<site>.example.com`), and an admin moved to another host through
  `PHX_HOST` (`cms.example.com`). When every subdomain is yours, trust them
  all with `--origin '//*.example.com'`.
- `.envrc.prod` and `.envrc.staging` for Florist, with `PHX_HOST` set to the
  domain and the staging host, `PHX_SERVER`, a `SECRET_KEY_BASE`, a
  `DATABASE_URL`, a `RELEASE_NODE` default and the site's
  `BRANDO_ENCRYPTION_SECRET`. They use the names a Phoenix
  `config/runtime.exs` reads and are added to `.gitignore` because they hold
  secrets. The diff and `--dry-run` show markers in place of the secrets,
  which the installer fills in after you accept the changes.
- `config/dev.secret.exs`, with the same encryption secret for development,
  which `config/dev.exs` imports, and the line in `config/runtime.exs` that
  reads `BRANDO_ENCRYPTION_SECRET` in production. Each environment file gets
  its own `SECRET_KEY_BASE`, but the encryption secret is one value for the
  whole site, so a database copied between its environments stays readable
  (see [Encryption secret](deployment.md#encryption-secret)). An application
  that configures `Brando.Crypto` itself keeps its configuration, for each
  environment it reaches: production's in `config/config.exs`,
  `config/prod.exs` or `config/runtime.exs`, development's in
  `config/config.exs`, `config/dev.exs` or `config/dev.secret.exs`, each with
  the files it imports by a literal path. A secret in `config/test.exs`
  decides nothing. A rerun over an installed application, such as a clone
  whose environment files Git left out, generates no value: it writes what
  `mix brando.upgrade` writes, and new environment files get no
  `BRANDO_ENCRYPTION_SECRET`; copy production's into them.
- `rel/env.sh.eex`, which makes the release source the environment file
  Florist copies into it (`.envrc.runtime`), sets long node names and starts
  the release in interactive mode (see
  [Runtime environment](deployment.md#runtime-environment-envrc-flavor)).

Prod connects as `<app>`, Florist's default database user, and staging as
its own `<app>_staging`. Set up the Florist targets to match: in the staging target,
`set :user, "${PROJECT_NAME}_staging"` and `set :mix_env, :prod` (see
[Runtime environment](deployment.md#runtime-environment-envrc-flavor) in the deployment
guide), and `FLORIST_DB_PASSWORD_PROD` or `FLORIST_DB_PASSWORD_STAGING` to
the password in the `DATABASE_URL`.

Without `--domain`, no `check_origin` is written, so Phoenix keeps checking
origins against the endpoint's URL host, which `PHX_HOST` sets. The
environment files get placeholder hosts built from the application name
(`my-app.com`, `staging.my-app.com`) and the installer says so;
`mix brando.doctor` warns while they are there. With
`--interactive` and no `--domain`, it asks for the domain, then the staging
host and, when `check_origin` is still to be written, the extra origins
(comma-separated), skipping any an option answers, and asks again after an
invalid answer; an empty domain answer keeps the placeholder. `--yes` and a
plain run never ask.

An existing `check_origin` in `config/config.exs`, `config/prod.exs`,
`config/runtime.exs` or a file they import with a literal path, an existing
`.envrc.prod` or `.envrc.staging`, and an existing `rel/env.sh.eex` are kept:
reruns change none of them, and asking for different hosts adds a notice with
the values to set by hand. A kept `rel/env.sh.eex` that does not source
`.envrc.runtime` gets a notice too.

## Add CMS public pages

A new `mix brando.install` adds the public site; `--no-public-site` leaves it
out. A rerun never adds it. To add it to an application installed without it:

```sh
mix brando.gen.site --replace-phoenix-home
# or, with guided homepage ownership:
mix brando.gen.site --interactive
```

The site is `YourWeb.CMS.PageController`, `PageHTML`, `Layouts`,
`SiteContext`, the [lockdown](#lockdown) page, the site's
[error pages](#error-pages) and a [live preview](live_preview.md) of pages.
Its pipeline resolves the tenant before locale and identity;
published pages use the built frontend assets, Brando metadata and named page
routes. Explicit application routes take precedence over CMS catch-all routing.
phx.new's `priv/static/robots.txt` is removed while it is unchanged, with
`robots.txt` in the web module's `static_paths/0`, so `/robots.txt` is the SEO
settings' text in development as in the release; a changed one is kept, with a
notice.

On a new install, phx.new's `PageController.home` route at `/` is replaced while
`PageController` and its `home.html.heex` are still as `mix phx.new` wrote them.
A homepage the application has changed is kept, and the site is not generated,
with a notice naming the `mix brando.gen.site` commands above; `--interactive`
asks instead. `mix brando.gen.site` removes the route only with
`--replace-phoenix-home` or an affirmative interactive answer. The controller and
templates remain available. Other homepages (a LiveView at `/`, or Phoenix
1.6's `PageController, :index`), catch-alls, routes whose first segment is a
parameter (`scope "/:locale"`, `get "/:slug"`), support-path collisions and a
router without a `:browser` pipeline, which the site's routes pipe through,
need manual integration: a new install leaves the site out and installs the
admin, with a notice naming the routes and the `mix brando.gen.site` command to
run once they are resolved, and `mix brando.gen.site` stops. `--yes` never takes
ownership of a changed homepage. Update
existing homepage request-test expectations when replacing the homepage
behavior; phx.new's own test of it is removed with the route.

The site needs a published homepage page, which setup seeds, or with tenancy
site provisioning (see [Open the homepage](#open-the-homepage)). The scaffold configures
`:page_html_module` to select its own CMS templates while preserving your
Phoenix PageHTML and layouts. Templates under `priv/templates/brando.gen.site`
override packaged defaults. No page or account is created by this source
generator.

### Error pages

The site's 404 and 500 pages render in its layout: the root layout of the
site's [frontend](tenancy_and_environments.md#per-site-layouts-and-templates),
or `YourWeb.CMS.Layouts` when none is configured, with the frontend's
`layout_assigns/1`. A site without a frontend gets the page without a layout.
phx.new's `YourWeb.ErrorHTML`, which `render_errors` in `config/config.exs`
names, is replaced while it is unchanged from what phx.new generated, and the
404 and 500 templates go in `controllers/error_html/` next to it. Other
statuses still render their status message as plain text. phx.new's
`error_html_test.exs`, which asserts the plain-text pages, is replaced too.
Both are recognized as phx.new 1.7 and 1.8 generate them. A customized
`ErrorHTML` or test is kept, with a notice.

A missing CMS page (with `use_default_errors: true`, the installer's default)
renders the 404 inside the layout the page already has. An error the endpoint
renders, such as a 500, gets the whole layout, built from the request as it was
when the error was raised. Both get the `partials` fragments, the footer
included, when the failing controller had not assigned them yet; if those
cannot be read, the page renders without them and the error is logged. If the layout itself raises, for example while the
database is down and the caches are cold, the page renders without it and the
layout's error is logged.

### Live preview

The generator gives `YourWeb.LivePreview` a `preview_target` for
`Brando.Pages.Page` that renders the edited page as `CMS.PageController`
does: the page's template in its site's `PageHTML` inside the site's root
layout, both from the site's
[frontend](tenancy_and_environments.md#per-site-layouts-and-templates)
(`CMS.PageHTML` and `CMS.Layouts` when none is configured), with the
identity, the `main` navigation, the `partials` fragments and the frontend's
assigns (`site_assigns true`). Changing the page's language recomputes those and
re-renders the page's body, header and footer included; `<html lang>` and
`<head>` update when the preview reloads. The module `brando.install`
writes, which has no targets, is replaced; a missing one is created. A
LivePreview that already previews pages is kept, and any other customized one
gets a notice with the target to add. See [Live preview](live_preview.md) for more views and assigns.

### Lockdown

A site administrator can turn on **Password protection** under
**Configuration → Utilities → Maintenance**. Set the visitor password on
every server first. In `config/runtime.exs`, read the value from the environment.

```elixir
config :brando, lockdown_password: System.get_env("LOCKDOWN_PASSWORD")
```

The password comes from the application's runtime configuration and is
shared by the sites in that installation. The admin never displays it.
The switch belongs to one site, across languages and environments,
including after a change of live environment. A standalone installation
has its own switch. Removing the password leaves a locked site locked.
An administrator can still turn protection off. With groups, an account
with backend access needs Read on Utilities to open the page, Update on
Utilities to change the switch and, for a named site, Update on Environments
in that site. The Admin preset includes these permissions.

The generator puts `Brando.Plug.Lockdown` first in the `:brando_site`
pipeline, after `:browser` fetches the session. It resolves the tenant
before checking the switch. An unknown host in multi-site mode gets a 404.
The admin and the visitor form stay outside that pipeline. The form has
GET and POST routes named `lockdown` at `/coming-soon`, served by
`YourWeb.CMS.LockdownController` and `LockdownHTML`. Add the plug to
other pipelines serving public pages you want to protect. If your application
already serves `/coming-soon` with a different controller, the generator leaves
that route in place. Add the plug and update your visitor controller as described
[below](#upgrading-a-site-with-lockdown).

Utilities checks the compiled router for the plug on the public root and
catch-all routes and for a separate visitor form. If it cannot verify the
setup, it shows a warning and only offers to remove an existing lock. Put
the plug directly in a Phoenix pipeline, keep the visitor GET and POST at
the same path outside that pipeline, and name the GET so that
`lockdown_path(conn, :index)` reaches it. Both routes must cover every host
serving the public pages. A function that conditionally calls the plug
cannot be verified. Recompile the router after upgrading.
Check any additional public routes separately.

Visitors who enter the password can browse that site for the rest of the
session or until the administrator removes the lock. The existing
`?key=` shortcut also works, but URLs can appear in logs and browser
history. Prefer the form. Signed-in users with backend access to the site,
live preview, shared preview links and build previews stay available.
Signed static builds render the actual pages while protection is on.

**Static files are public.** The switch protects only requests that reach
the plug. A static host, a CDN, a reverse proxy cache and Brando's local
static delivery can all answer first. Protect those files at the host,
including standalone exports. The switch is unavailable for sites set
to static delivery. Before switching delivery to static, arrange access
control there. A saved lock still applies to dynamic requests.

#### Upgrading a site with lockdown

1. Generate migrations with `mix brando.gen.migrations` and run
   `mix brando.migrate` through `brando_259_add_site_lockdowns` before
   starting the new release. This public table starts empty.
2. Keep the plug in the public pipeline unconditionally. Update existing
   visitor controllers before deploying, including on named sites using
   only `lockdown: true`. A controller that stores `true` sends visitors
   back to the form on a named site or under an administrator lock.
   Resolve the tenant with `plug Brando.Plug.Tenant`.
   After `Lockdown.password?(conn, password)` succeeds, replace
   `put_session(:lockdown_authorized, true)` and the session renewal with
   `Lockdown.authorize_session()` in the pipeline before redirecting to
   `"/"`. This binds the session to the site and renews it.
3. Keep any existing `lockdown: true` during rollout. It protects all
   sites independently, even without a password, until the optional
   `lockdown_until` UTC date or until you remove that setting. To move
   protection to the admin, configure a password, enable the switch on
   each site you want to keep private, then remove `lockdown: true` on
   all servers. An expired date never opens a site locked in the admin.
   Confirm access in a fresh browser session.

An application that already owns `/coming-soon` keeps its page and must
wire the plug and controller itself. Rerunning `mix brando.gen.site`
on a generated site missing that page adds both if its generated files
are unchanged. A customized site needs manual integration.

## Installing into an existing application

`mix igniter.install brando` adds the dependency and runs the installer. To
add the dependency by hand instead, put these in `mix.exs`, with Brando's
source as in [Where Brando comes from](#where-brando-comes-from):

```elixir
{:brando, github: "brandocms/brando"},
{:igniter, "~> 0.9.0", only: [:dev, :test]}
```

Then run:

```sh
mix deps.get
mix deps.compile
mix brando.install
```

Brando's optional modules automatically recompile if Igniter is added to an
already compiled application.

Brando parses HTML with `lazy_html`, which it lists as an optional
dependency, as Phoenix LiveView does. The installer makes the application's
`lazy_html` a dependency for every environment: it drops the `only: :test`
that `mix phx.new` writes, or adds `{:lazy_html, "~> 0.1.13"}`. Without it,
Brando stops the application at boot with a message naming that line.

An application generated by an older `phx.new` reports this when fetching:

    Because "your app" depends on "brando" which depends on
    "phoenix_live_view 1.2.18", "phoenix_live_view 1.2.18" is required.
    So, because "your app" depends on "phoenix_live_view ~> 1.1.0",
    version solving failed.

No installer can repair this: resolution fails while fetching, before Brando is
compiled and before any of its tasks can run. Widen the constraints your
application declares, then fetch again:

```elixir
{:phoenix, "~> 1.8.18"},
{:phoenix_live_view, "~> 1.2.18"},
{:ecto_sql, "~> 3.14"},
```

A lock built for the previous constraints also blocks resolution; run
`mix deps.unlock --all` before `mix deps.get` when the reported conflict names
`the lock`.

Existing `/admin` routes, dynamic route paths and conflicting authentication
migrations require explicit integration. Brando owns the shared public `users`
and `users_tokens` tables; the installer does not rename an existing account
schema. Preflight examines source declarations, without inspecting a live database.

## What the installer writes

The generated changes configure Brando, extend supervision/endpoint/router,
create the admin support modules and Vite projects, and add missing migrations.
A new install adds the [CMS public pages](#add-cms-public-pages) unless given
`--no-public-site`; a homepage the application has made its own is kept, and
a router the site can't be added to keeps its routes and gets the admin alone.

For a [Florist deploy](deployment.md), the installer writes:

- the production endpoint's `check_origin`, the Florist environment files and
  the release script that sources them (see [Deployment hosts](#deployment-hosts));
- Brando's Dockerfile and `.dockerignore` when there are none (see
  [The Docker build](deployment.md#the-docker-build));
- `MyApp.ReleaseTasks` and a release that writes the tarball Florist deploys
  (see [Release helpers](deployment.md#release-helpers));
- relative `media_path` and `log_dir` in `config/prod.exs` (see
  [Media and log paths](deployment.md#media-and-log-paths));
- the `.gitignore` lines a Brando application needs (see
  [Ignored files](deployment.md#ignored-files));
- in `config/runtime.exs`, phx.new's endpoint port from `PORT` applies in
  development only when `PORT` is set, so a port in `config/dev.exs` holds;
  in other environments `PORT` sets it, with phx.new's default of 4000.

Those sections also say what an existing file keeps. The release does not copy
`priv/static`, so phx.new's `favicon.ico` there is removed and its
`images/logo.svg` moves to `assets/frontend/public/images`; with the public
site, its `robots.txt` is removed too, so Brando answers `/robots.txt`, and
without it `robots.txt` moves to `assets/frontend/public`. The site's icon,
`favicon.ico`, goes to `assets/frontend/public/` and `public/ico/`, and `ico`
goes into the web module's `static_paths/0`, so `/ico/favicon.ico`, which the
CMS root layout links, is served (see
[Site icons](pages.md#site-icons)). Florist's own configuration, like sample
content, remains separate.

The installer adds `use Brando.SoftDelete.Repo` to the application's Repo,
after its `use Ecto.Repo`: every delete and restore calls the functions it
adds, and the application refuses to boot without them. A Repo that has the
line is left as it is. A versioned upgrade (`mix igniter.upgrade brando`) adds
it to an application installed earlier.

The installer also adds `:brando` to `import_deps` in `.formatter.exs`, so
`mix format` keeps Blueprint DSL calls without parentheses, and moves the
application's version to a `VERSION` file that `mix.exs` reads
(`@version "VERSION" |> File.read!() |> String.trim()`), where Florist looks
for it. A literal version, inline or in `@version`, moves; an existing
`VERSION` is kept, and `mix.exs` reads it when the two agree, with a notice when
they don't. A `mix.exs` that computes its version another way is left as it is.

### LiveView WebSocket compression

Brando's editor shares the endpoint's `/live` socket with the site's own
public LiveViews. On a new installation with Bandit 1.x from 1.15,
`mix brando.install` enables `permessage-deflate` there. It checks
`mix.lock`, the endpoint, its startup options and the listener configuration
first. Phoenix's standard live-reload socket is supported. The installer
leaves compression unchanged and prints instructions if it finds a custom
WebSocket, a listener in the endpoint child, conflicting settings or settings
it cannot verify. This includes changes to the endpoint configuration or
the list of supervised children in the application's `start/2`. Rerunning
the installer keeps the site's current compression settings.

The installer checks socket declarations and direct calls to
`WebSockAdapter.upgrade/4` and `Plug.Conn.upgrade_adapter/3` in the endpoint.
Check other plugs, macros and startup helpers yourself before deploying.
They can add WebSockets or change listeners outside the code the installer
inspects.

Budget for every open compressed connection, including public LiveViews.
In a [test with 400 open sockets](https://github.com/brandocms/brando/pull/4386),
compression added about 209–232 KiB of server memory per socket across
active and idle measurements. This measured the transport alone, without
mounted editors. Memory use varies with traffic and the server's allocator.

For an existing Bandit site, **deploy the socket and listener changes
together**. Repeated submissions of the same form can exceed Bandit's
default inflate ratio of 25 and disconnect the editor during a save.

1. Add `compress` and `max_frame_size` to the existing `websocket` options in
   the endpoint. Keep all other options, including the session, `:uri` on a
   multi-site installation, any [visitor information](forms.md) and any
   `longpoll` transport. WebSockAdapter supplies a frame limit of its own
   when the socket omits it, overriding the listener.

   ```elixir
   socket "/live", Phoenix.LiveView.Socket,
     websocket: [
       connect_info: [session: @session_options],
       compress: true,
       max_frame_size: 1_000_000
     ]
   ```

2. Merge both limits below into the [Bandit WebSocket options](https://hexdocs.pm/bandit/Bandit.html#t:websocket_options/0)
   of **each** HTTP and HTTPS listener serving the endpoint. Keep the
   site's port, binding, TLS options and other settings. Only configure
   listeners the site already uses. The example below shows two
   listeners in `config/runtime.exs` with the site’s existing port and TLS
   file paths.

   ```elixir
   config :my_app, MyAppWeb.Endpoint,
     http: [
       :inet6,
       port: port,
       websocket_options: [max_fragmented_message_size: 1_000_000, max_inflate_ratio: 200]
     ],
     https: [
       port: 443,
       keyfile: keyfile,
       certfile: certfile,
       websocket_options: [max_fragmented_message_size: 1_000_000, max_inflate_ratio: 200]
     ]
   ```

   Check the final settings in each environment, including any HTTP or
   HTTPS defaults passed to the endpoint in the application's supervision
   tree. A list with a bare `:inet6` replaces the whole compile-time
   listener list at runtime.
   A listener with `compress: false` disables negotiation. The ratio applies
   to every compressed socket on the listener, so check their frame limits
   too. The fragmented message limit applies to **all** WebSockets on the
   listener, including uncompressed ones. Phoenix 1.8.18 rejects
   `max_fragmented_message_size` as a socket option. If another socket
   needs larger fragmented messages, keep compression off until you can
   accommodate both workloads.

The two sizes bound incoming frames and messages split over several frames
before inflation. Keep **each size × the ratio at or below 200,000,000**
bytes. Clients that do not negotiate compression send the full message
under the same size limits. Allow room for the frame header and test the
site's largest forms in both modes. A reconnecting page sends the entry's form,
without its blocks, and what was typed since the connection dropped. If that
message is too large, the editor is disconnected again each time the browser
tries.

Before enabling compression, test local LiveView uploads in real browsers,
including those on the site's public pages. Try both the largest and the
most repetitive files the site accepts, with and without compression.
A text attachment with one zero per line can exceed the inflate ratio
in a single 64,000-byte upload chunk and disconnect the socket.

Run `mix brando.doctor --verbose` in the configured application or open
[System check](doctor.md) in the running admin. In the browser's Network
panel, look for `permessage-deflate` in the `Sec-WebSocket-Extensions`
response header of `/live/websocket`. Save twice and check that the
connection stays open and both edits stick.

### Toolchain pins

Brando is tested with phx_new 1.8.13, igniter_new 0.5.28, Phoenix 1.8.18,
LiveView 1.2.18, Elixir 1.20.4, OTP 28.5.0.8 and PostgreSQL 16.1.

A new install pins that toolchain in a `.tool-versions`, which asdf and
mise both read: Erlang 28.5.0.8, Elixir 1.20.4, Node.js 24 and pnpm 12.15.0 (the
Node.js major and pnpm the Dockerfile's asset stages use). With asdf or mise,
`mix` and `pnpm` in the application then run those versions whatever the
machine's defaults are; run `mise install nodejs pnpm`, or `asdf install nodejs`
and `asdf install pnpm`, for the Node.js and pnpm it names. Naming them keeps
mise from also installing every tool your global mise configuration lists. An
asdf pnpm plugin older than September 2026 (mise uses one once it is installed)
cannot install pnpm 12 and stops at "Could not find pnpm binary in any expected
location"; `mise plugins update pnpm` or `asdf plugin update pnpm` updates it.
The file is written only when the install itself runs the
Erlang and Elixir that asdf or mise installed under those names (an Elixir
from Homebrew, or one asdf built from source as `1.20.4`, doesn't count),
since the install's follow-up `mix` tasks run in the application and a shim
stops at a pinned version it has not installed under that name, and only
when neither the application nor a folder above it (below your home folder)
pins a toolchain already: a `.tool-versions`, a mise configuration
(`mise.toml`, `.mise.toml`, `mise.local.toml`, `.mise/config.toml`,
`.config/mise.toml`, `.config/mise/config.toml`), `.nvmrc` or `.node-version`.
Otherwise a notice shows the file's contents to add yourself.

## Files for coding agents

<!-- usage-rules:start topic="generators" -->

`mix brando.install` gives coding agents Brando's rules and skills:

* `AGENTS.md` gets a `brando` section linking Brando's `usage-rules.md`,
  inside the `<!-- usage-rules-start -->` block Phoenix writes, or in a new
  file. Its links lead to where the application has the package:
  `deps/brando/` for a Hex or Git dependency, the checkout for a `path:` one,
  relative to the application when the two share a directory below the
  filesystem root and absolute otherwise. The skills below name the
  package's files the same way, and the rules files link relative to
  themselves. `mix usage_rules.sync` from the `usage_rules` package can take
  that section over; it loads the topic files in the package's
  `usage-rules/` as `brando:<topic>`. Have it link to Brando's rules rather
  than copy them into `AGENTS.md`, where their relative links would resolve
  from the application's root.
* `AGENTS.md` also gets a short site section, between
  `<!-- brando-site-start -->` and `<!-- brando-site-end -->` and before the
  usage-rules block, so a sync never rewrites it. It has a placeholder for
  the client and the site's purpose, how to run the site and its two Vite
  bundles, and when to load the frontend skills. Fill it in: agents read it
  on every turn.
* `CLAUDE.md` contains `@AGENTS.md`, so Claude Code reads the same file as
  other agents. An existing `CLAUDE.md` is kept, with a notice when it does
  not import `AGENTS.md`.
* `.claude/skills/` gets Brando's skills for building a site: Blueprints,
  blocks and modules, the public frontend (CSS file map, module styling,
  palettes, Moonwalk, fonts), EuropaCSS, live preview, media fields and
  deploys.

A versioned `mix brando.upgrade` adds the ones that are missing, and
`mix brando.gen.agents` adds them on its own, for a site installed before
they existed. None of these replaces the site section or `CLAUDE.md` once it
exists, or a skill file or `brando` section you edited, so edit them freely.
A skill or `brando` section as Brando wrote it follows the dependency: rerun
`mix brando.gen.agents` after moving Brando between a Hex and a `path:`
dependency.

To take the skills Brando ships now over the copies in `.claude/skills/`,
run `mix brando.gen.agents --refresh` and review the diff before accepting
it: it replaces every shipped skill file the application has, edited or not.
Skills the application added itself are left alone, and `AGENTS.md` and
`CLAUDE.md` are still kept.

<!-- usage-rules:end -->

## Running the steps separately

These are the equivalent steps as individual tasks, to control each one.
`mix brando.setup` creates the account itself, in place of `brando.gen.admin`,
and does not run `brando.gen.languages`:

```sh
mix brando.assets.setup
mix ecto.create
mix ecto.migrate
mix brando.gen.languages
mix brando.gen.admin
mix brando.gen.seeds
mix phx.server
```

[Build assets](#build-assets) describes `brando.assets.setup`. Review the
migrations and point the application at its intended development database
before `ecto.create`.

`brando.gen.languages`, which setup does not run, creates identity/SEO
defaults and prints language configuration; choose English (`en`) for the
initial defaults. The admin task prompts for account details. Open
`/admin/login` and sign in with that password; like `brando.setup`'s account,
it is not asked to change it on first login. Account creation and database
operations are separate from the Igniter source plan.

### Seeded content

`brando.gen.seeds` creates the content a new site needs before its first request
succeeds: identity and SEO per configured language when missing, seven modules,
a published `index` page built from six of them, a `main` navigation menu and a
`partials/footer` fragment. With `--no-demo` it creates no modules, and the
`index` page and the footer fragment have no blocks; the identity, SEO and
menu are the same. It owns an account with `--user ID`, defaulting to
the oldest active superuser. `--base-url URL` and `--description TEXT` fill in
a newly created SEO record's base URL and fallback meta description; without a
base URL, canonical links, sharing previews and the sitemap cannot build full
addresses. Existing content of each kind is left untouched, so a rerun adds
only what is missing; the content is a starting point for editing in the
admin, not a migration path. Without it, `/` has no published page and
responds 404. A failed run leaves nothing behind. Your application's own
`priv/repo/seeds.exs` is preserved and never run for you.

With `single` or `multi` tenancy, `brando.gen.seeds` seeds nothing: content
belongs to a site's environment. The default `Brando.Tenant.Seeder` creates
the same content in each new site's Production environment, in the site's
languages, when the site is provisioned: by `mix brando.setup` with `single`,
at `/admin/sites` with `multi` (see
[Sites and environments](tenancy_and_environments.md#provision-sites-and-initial-environments)).
`mix brando.setup --no-demo` with `single`, and unticking **Start with demo
content** in the create form at `/admin/sites` with `multi`, give the site
this content without the demo.

The seeded modules (Hero, Steps, Cards, Tips, Toolbox, Closing and Footer)
double as worked examples of the ref conventions: mono micro-labels and links
live in the module markup, while every piece of copy is a ref an editor can
change. The Toolbox module keeps its task table in markup on purpose, since it
documents the framework rather than the site.

### Removing the demo

Once the site has its own content, take the demo away with:

```sh
mix brando.seeds.remove_defaults
mix brando.seeds.remove_defaults --yes
```

Without `--yes` it is a dry run, which changes nothing. It lists each of the
seeded modules (their uids start with `brando-default-`) and every page,
fragment or other entry whose blocks still use it, with its language and
admin link, and the seeded homepage and footer of each language:

```text
==> The homepage and footer from the seeds

    * Fragment "Footer" (en): as seeded, would be moved to the trash — /admin/pages/fragments/update/2
    * Page "Index" (en): changed since it was seeded, kept — /admin/pages/update/1

==> Modules from the seeds

    Hero (brando-default-hero): still used, kept
        - Page "Index" (en), 1 block — /admin/pages/update/1
        - Page "About" (en), 1 block — /admin/pages/update/7
      Take its blocks out of these, or delete them, then run this again.
    Footer (brando-default-footer): used only by the homepage and footer as seeded, would be moved to the trash
```

With `--yes` it moves to the trash the homepage and footer of each language
that are exactly as the seeds created them, and then each module nothing uses
any more. Everything else stays: content anyone has edited, and every module
still in use, which it lists with what to change first. Edits count however
they were made: a word in a ref, the title, the status, a block added, hidden,
moved or taken out. A homepage with other fragments or pages under it stays
too, until those are moved, and so does a homepage or footer with a revision
waiting to be published. An entry in the trash still uses its modules. It
compares each homepage and footer with what the seeds create from the seeded
modules, field by field, leaving out only what saving sets by itself (ids,
timestamps, the rendered HTML) and the Brando version in the hero's eyebrow;
content an earlier Brando seeded with other text counts as changed.

Run it again after changing what it listed. The seeds never bring back what
it removed: a rerun of setup leaves modules in the trash there, and a language
seeded later gets a homepage without their blocks. With tenancy it works in
every environment of every site, each on its own; narrow it with `--site KEY`
and `--environment KEY`. A server that is already running keeps what it
cached: use Configuration → Utilities → Clear content caches, or restart it. In a
release, run it on the running node, which updates its own caches:
`bin/my_app rpc "Brando.Setup.Seeds.remove_defaults(yes: true)"`.

Two conventions the seeds rely on, worth knowing when you write your own:

- A header ref holds plain text: markup in it shows as text. Newlines in a
  header ref become `<br>`, which is how the hero headline gets its second
  line. Formatting in a heading belongs in the module template, as a
  plain-text convention it turns into markup, not as HTML in the heading.
- Ref content is parsed for Liquid on its way into the module markup. Copy that
  shows a `{% ref %}` tag, like the Quick start step that explains them, has
  to escape its braces as `&#123;` / `&#125;`, or the renderer consumes it as a
  tag of its own.

## Build assets

```sh
mix brando.assets.setup
```

Asset setup runs `pnpm install` and `pnpm build` in both consumer asset
directories. Where the admin takes BrandoJS from is set in
`assets/backend/package.json`, and the task keeps it:

* **npm**: `"@brandocms/brandojs": "0.55.0"`, Brando's own version. A released
  Brando generates this; `pnpm install` fetches it.
* **A Yalc copy**: `"file:.yalc/@brandocms/brandojs"`, a copy of a Brando
  checkout. A `-dev` Brando generates this, and it is how you work on Brando
  itself. The task publishes the selected Brando dependency's `assets/` to a
  consumer-local Yalc store under `_build` and adds it to the admin. An Elixir
  package from Hex has no JavaScript sources: pass
  `--source /path/to/matching/brando/assets`, or `--npm`.
* **A linked checkout**: `"link:../../brando/assets"` (or a `file:` path
  outside `.yalc`). The task checks that the path holds `@brandocms/brandojs`
  and leaves it to pnpm.

A `package.json` without BrandoJS gets what a generated admin has. To switch,
run `mix brando.assets.setup --local` (or `--source PATH`) to take BrandoJS
from a Yalc copy of a checkout, and `mix brando.assets.setup --npm` to go back
to the npm release of Brando's version. `--npm` also removes the Yalc copy.
The task checks for Node.js, pnpm and, for a Yalc copy, Yalc before it changes
anything, and that the pnpm on PATH runs the pnpm 12 each `packageManager`
names. Put pnpm 12 first on PATH, through the `.tool-versions` pin with asdf
or mise (see [Toolchain pins](#toolchain-pins)) or with
`npm install --global pnpm@12`. pnpm 10 cannot switch to pnpm 12: it fails
with `Failed to switch pnpm to v12.15.0` and `ENOEXEC`, and the task stops
there with nothing changed. Use
`--no-build` to install only, and `--backend-only` to install and build the
admin alone.

`pnpm build` writes `admin_manifest.json`, `manifest.json` and assets to the
consumer's `priv/static`. Production uses them, and so does development with
`config :my_app, hmr: false`. After framework JS changes, rerun asset setup.

### Admin and site CSS

The admin (`assets/backend`) and the site (`assets/frontend`) compile their CSS
with the native EuropaCSS compiler, through the Vite plugin
`@brandocms/vite-plugin-europacss`. pnpm installs the compiler,
`@brandocms/europacss-cli`, from npm, with an executable for the machine it
runs on from the lockfile's optional dependencies (macOS, Windows, and Linux
with glibc or musl, x64 and arm64), so no Rust toolchain is needed. Install on
the machine that builds, as the generated Dockerfile does, rather than copying
`node_modules` between platforms, and never with `--no-optional`. The CLI is
`pnpm exec europa` in either directory.

Each directory has a `europa.json5`. The admin's extends Brando's preset
(`./node_modules/@brandocms/brandojs/europa.json5`) and lists only what the
application changes, such as theme colours; objects merge key by key with the
preset's, and arrays and plain values replace them. The site's holds the
site's own tokens: breakpoints, spacing, typography and colours. A new site
starts with the tokens its installed CSS and default modules read, each group
with a comment on what to change first. Beside it, `europa.example.json5` is
a fuller worked theme to copy tokens from (more type sizes, font families and
spacing steps); nothing loads it, and the site may delete it. A rerun of
`mix brando.install` keeps the site's `europa.json5` as it is, edited or not,
and writes `europa.example.json5` again when it is missing.

The admin's styles are in the cascade layers `reset, vendor, brando, app`, in
that order. Put the application's admin rules in `@layer app { … }`, as the
generated `assets/backend/css/app.css` does: they then outrank Brando's
whatever their selectors, though an `!important` in Brando's layer still
outranks one in `app`.

The block editor shows each module with these styles, keyed on the module's
`b-tpl` name, as the generated `app.css` shows. On an installation with
several sites, two sites may each have a module of the same name. With a site
selected, the block editor's wrapper and its loading skeleton carry the site's
key in `data-site`, so put one site's rules inside its block:

```css
[data-site="acme"] {
  [b-tpl="hero"] {
    @space padding-y 2;
  }
}
```

Rules outside a `[data-site]` block apply to every site, which is what a
module from the shared library needs. `mix brando.gen.site --site acme` says
the same when it finishes, and writes no CSS.

### Vite dev servers

In development the installer sets `config :my_app, hmr: true` in
`config/dev.exs`: the admin loads its assets from a Vite dev server for
`assets/backend` on port 3333, and the site from one for `assets/frontend` on
port 3000. Every other environment gets `config :my_app, hmr: false` from
`config/config.exs` and loads the assets `pnpm build` writes to
`priv/static`. Without that default, the site loads its assets from the Vite dev
server under `:test`, `:e2e` and `:staging` too, whatever answers on port
3000; `mix brando.migrate55` and `mix brando.upgrade` add it to an
application that has none, and `mix brando.doctor` warns until it is there. The installer adds two endpoint watchers to `config/dev.exs`, so
`mix phx.server` starts both servers and stops them when it stops:

```elixir
config :my_app, MyAppWeb.Endpoint,
  watchers: [
    vite_admin: {Brando.Vite, :watch, [Path.expand("../assets/backend", __DIR__)]},
    vite_site: {Brando.Vite, :watch, [Path.expand("../assets/frontend", __DIR__)]}
  ]
```

`Brando.Vite.watch/1` runs Vite from the directory's `node_modules`, so run
`mix brando.assets.setup` (or `pnpm install` in both directories) first. Vite's
output goes to the `mix phx.server` log. Vite stops when Phoenix stops, also
when you leave with Ctrl-C.

The installer fills the watchers only when the endpoint has none (phx.new's
`watchers: []`, or no `watchers` key) and `config/dev.exs` does not set
`hmr: false`. Watchers of the application's own are
kept, and the installer prints the two entries to add by hand. Applications
installed by earlier Brando versions have no Vite watchers: add the two entries
above to the endpoint's `watchers` in `config/dev.exs`, or keep running `pnpm dev` in
`assets/backend` and `assets/frontend`.

Both generated `vite.config.js` files set `server.strictPort`, so Vite does
not quietly move to a port Phoenix does not know. When Vite cannot start,
because another process such as another site's Vite server holds its port,
because `node_modules` is missing, or because `node` is not on the `PATH`,
the log has Vite's own output and one error from `Brando.Vite` saying what to
do. Phoenix carries on without that dev server and does not retry it; restart
`mix phx.server` once it is fixed. Until then the admin, or the site, does not
load from that port, which may hold the other site's Vite: it uses its last
build in `priv/static` (from `mix brando.assets.setup` or `pnpm build`), which
does not follow your edits, and shows a notice saying that Vite did not start
and why. A `pnpm build` while the server runs shows on the next page load. The
same happens when Vite exits with an error after it started. For a taken port
the notice names the variable to change, `BRANDO_VITE_ADMIN_PORT` or
`BRANDO_VITE_FRONTEND_PORT` (below). When you run `pnpm dev` yourself, without
the watchers, the page always loads from the port.
When a dev server's scripts fail to load, because it is not running or cannot
compile a module, the admin or the site shows a notice naming the address it
tried. Copy `strictPort` into the Vite configs of existing applications.

The site's stylesheet comes from its dev server before the page first
renders: `<.head>` loads `css/app.css` from it as a render-blocking module,
`<script type="module" blocking="render">`. Without it, Vite adds the styles
from JavaScript after the first render, and a cross-document view transition
animates an unstyled page. It is the module `js/index.js` imports, so it still
hot-reloads. A frontend without a `css/app.css` gets no such
script, and its styles arrive from JavaScript as before. A build never loads
it: production and `hmr: false` link the built stylesheets.

The critical CSS (`css/critical.css`) reaches the page in two ways in
development. `js/critical.js` imports it from the dev server, so an edit
hot-reloads, but only after the first render. The first render inlines it from
the last build of `assets/frontend`, as production does. Development checks
that build's `priv/static/manifest.json` on each page load and reads the build again when a
`pnpm build` has rewritten it, so the inlined copy follows the next build
without a restart. Production reads the manifest and the critical CSS once,
and keeps them until the release restarts or a site asset set is activated.

To run two Brando sites at once, give one of them other ports. Export them in
that project's shell environment, for example its `.envrc`, so that Phoenix,
which renders the script tags, and the Vite servers its watchers start read the
same values:

```sh
export BRANDO_VITE_ADMIN_PORT=3334
export BRANDO_VITE_FRONTEND_PORT=3001
```

`BRANDO_VITE_ADMIN_HOST` and `BRANDO_VITE_FRONTEND_HOST` set the hosts
(default `localhost`). To use the built assets instead, run `pnpm build` in
both directories, set `config :my_app, hmr: false` in `config/dev.exs` and
remove the two watchers; running `mix brando.install` again leaves them out.

## Installing from a Brando checkout

To work on Brando itself, install it from a local checkout:

```sh
mix igniter.install brando@path:/absolute/path/to/brando
```

or declare `{:brando, path: "/absolute/path/to/brando"}` in `mix.exs` and run
`mix brando.install`. Deploy from GitHub or Hex: the release's Docker build
cannot see the checkout.

While Brando is a path dependency, a running site doesn't pick up changes in
the checkout: the site builds its own copy of the dependency, `mix compile` in
the Brando repository doesn't touch it, and Phoenix's code reloader only
recompiles the site's own code. Adding `:brando` to the endpoint's
`reloadable_apps` does make the reloader compile Brando's edits, but it checks
Brando's whole source tree (about 1,600 files) on every request: 40 to 70 ms
on Elixir 1.18, and on 1.19 and later every request also rebuilds the site's
consolidated protocols, 0.6 to 3 seconds. Leave `:brando`, and every other
dependency, out of `reloadable_apps`. After changing Brando:

```sh
mix deps.compile brando   # in the site
# then restart the server
```

Admin JavaScript and CSS come from the checkout through Yalc while the site's
admin takes BrandoJS from a local source (`mix brando.assets.setup --local`;
see [Build assets](#build-assets)): run `npx yalc publish` in Brando's
`assets` after a change. The admin's Vite config includes BrandoJS's
`yalcAutoUpdate` plugin, so its running Vite dev server pulls each publish
made after it last pulled, and with HMR on there is nothing else to do. An
older publish in the store, from another checkout, is kept out with a warning
at startup. Without the plugin, rerun
`mix brando.assets.setup --backend-only` to rebuild.

The plugin follows the global Yalc store (`~/.yalc`) only when Vite runs with
`BRANDO_YALC_FOLLOW=1`. The store is shared by every checkout and site on the
machine, so a site that takes Brando from GitHub or Hex keeps the copy
`mix brando.assets.setup` installed for its locked Brando, and its dev server
says once at startup that it is not following. `Brando.Vite`, the Phoenix
watcher that starts Vite, sets the variable to `1` when the site's `mix.exs`
takes Brando from a path, as in `{:brando, path: "../brando"}`, and to `0`
otherwise. Export `BRANDO_YALC_FOLLOW=1` to follow anyway, or `0` to never
follow; the watcher passes either on. Export it too before a `pnpm dev` in
`assets/backend` started by hand, which follows only with `1`.

The `brando` section `mix brando.install` writes to `AGENTS.md` links to the
checkout's `usage-rules.md`, which links on to its guides.
