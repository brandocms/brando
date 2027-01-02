# System check

<!-- llms-description: `mix brando.doctor` finds what is misconfigured or out of date and says how to fix it; add checks of your own. -->

Most problems on a Brando site come from something out of date or
misconfigured: a migration not run, admin assets from an older BrandoJS,
images made before their settings changed, blocks on old module versions, a
missing sitemap. `mix brando.doctor` checks for all of these and says what to
do about each one.

```
$ mix brando.doctor
Brando 0.55.0-dev (git 12c2289, branch main) · Phoenix 1.8.18 · LiveView 1.2.18

✓ Versions                   Brando 0.55.0-dev (git 12c2289, branch main) · Elixir 1.20.3 · OTP 28
✓ Node.js                    v22.15.0
✓ Migrations                 up to date
✓ Oban queues                6 queues, 0 stuck
✓ Configuration              URL, mailer and media settings in place
✓ LiveView WebSocket         compression and message limits configured on /live
✓ Encryption secret          a secret of its own
✓ Encrypted data             written with this installation's secret
✓ Admin routes               every Blueprint's admin route helpers exist
! Admin assets               .yalc brandojs 0.55.0-beta.0
                             expected 0.55.0-dev, run npx yalc update @brandocms/brandojs and pnpm install in assets/backend
! Image configs              2 configs changed since their images were made (14 images)
                             Utilities → Recreate changed images
! Modules                    4 blocks on outdated module versions
                             they hold refs or vars their module no longer defines: resolve them under Block modules, or with mix brando.modules resolve --uid UID --user ID
✗ Sitemap                    not generated
                             Utilities → Generate sitemap
✓ robots.txt                 served from SEO settings
✓ JSON-LD                    identity complete
! Alt text                   38 images without alt (en)
                             Images → Alt text drafts it with AI, for review before saving
✓ Deprecations               none in lib/
✓ Background jobs in tests   Oban starts no queues, plugins or stager in tests
✓ Test database              my_app_test, not the development database

1 error: Sitemap. 4 warnings: Admin assets, Image configs, Modules, Alt text. Details: mix brando.doctor --verbose
```

The checks only read. Nothing is migrated, regenerated or recreated: each
failing check names the fix, and in the admin links to the screen for it. The
task starts the application without its web server and with Oban's queues
stopped, so it can run beside a running server and no job runs while it looks.
The Logger stays at `:error` while it runs, so development's SQL log does not
run through the report, and the last line names the checks that failed or
warned. Where the shell's locale is not UTF-8, the marks, bullets and arrows
print as ASCII (`+`, `!`, `x`, `-`, `->`).

<!-- usage-rules:start topic="deployment" -->

## Options and exit status

| Option | Result |
| --- | --- |
| `--verbose` (`-v`) | Lists what each check found: the pending migrations, the stale modules, the files and lines of deprecated calls |
| `--json` | Prints the report as JSON for scripts (see below) |
| `--strict` | Fails on warnings as well as errors |
| `--offline` | Does not ask Brando's git remote for its latest commit (see below) |

The task exits with status 1 when a check finds an error, so CI can run it;
with only warnings it exits 0, unless `--strict` is given. A skipped check
never fails.

<!-- usage-rules:end -->

## Which Brando is running

The header and the Versions check name Brando's version and where it came
from, so you can tell whether a fix is live:

| Source | Shown as |
| --- | --- |
| A git dependency | `git 12c2289, branch main`: the locked commit, and its branch or tag. `--verbose` lists the full commit and the repository |
| A Hex package | `Hex` |
| A path dependency | `path ../brando`, relative to the application |
| Brando's own repository | `this checkout` |

The source is recorded when Brando is compiled, from what Mix gives the
dependency, so it is the code that runs, also in a release where there is no
`mix.lock`. Mix recompiles a git or Hex dependency from scratch when its lock
entry changes.

For a git dependency that follows a branch, `mix brando.doctor` also runs
`git ls-remote` against the repository. When the branch is now at another
commit, the Versions line says so (`main is now at a1b2c3d`) and `--verbose`
suggests `mix deps.update brando`. This is a note, not a warning. The lookup
gives up silently after three seconds, without network or for a repository
that asks for credentials; `--offline` skips it. A tag or a pinned `ref:` is
not looked up, and the admin never makes the call.

`--json` prints:

```json
{
  "status": "warning",
  "versions": {
    "brando": "0.55.0",
    "brando_source": {"type": "git", "url": "https://github.com/brandocms/brando.git", "commit": "12c2289e98fa058a8168720b802c13b42a2c21b4", "branch": "main", "tag": null, "ref": null},
    "elixir": "1.20.3", "otp": "28", "phoenix": "1.8.18", "live_view": "1.2.18"
  },
  "counts": {"ok": 9, "warning": 3, "error": 0, "skipped": 0},
  "checks": [
    {"id": "migrations", "label": "Migrations", "status": "ok", "summary": "up to date", "fix": null, "items": ["54 run"]}
  ]
}
```

`status` is `ok`, `warning`, `error` or `skipped`; `items` is what
`--verbose` lists. `brando_source.type` is `git`, `hex` (with `version`),
`path` (with `path`), `checkout` or `unknown`. The ids are stable; the labels
and summaries are prose.

## What is checked

| Check | Looks at |
| --- | --- |
| Versions | Brando's version and source, and Elixir, OTP, Phoenix and LiveView against the versions this Brando supports |
| Node.js | The `node` on the PATH, which builds the admin and frontend assets: an odd release, or one older than Brando is tested on (`Brando.Toolchain`), is a warning. Skipped in a release |
| Migrations | Public migrations not run (Brando's upgrade migrations included), tenant migrations not run in each environment, copies that differ from Brando's templates (as `mix brando.migrations.check`; a copy that has run and differs is a warning to run `mix brando.gen.migrations --refresh`, since a new database runs it again), and upgrade migrations Brando added since they were copied |
| Oban queues | The configured queues (in the admin, the running ones, so a paused queue shows), that the `content_events`, `webhooks` and `search_index` queues are among them, jobs waiting or executing for over an hour, jobs discarded in the last 24 hours |
| Configuration | The endpoint URL, [Google Workspace sign-in](users.md#sign-in-with-google-workspace) when configured, the mailer and its sender, the CDN settings of `Brando.Images` and `Brando.Files` when enabled, the `req_llm` dependency when AI settings are present, the Assistant's API key when a model is configured, and the deploy target settings: entries, keys or values of a form no target can pass, and with `tenancy_mode: :multi` a list entry without `{site_key}`, an `rsync_targets` entry with `{site_key}` in the user alone, or entries of two sites that reach one destination. On Utilities, anyone but a superuser sees how many such entries there are, not which, and a site's sender with a problem without naming the site |
| LiveView WebSocket | With [compression on `/live`](installation.md#liveview-websocket-compression), checks the Bandit version and the effective frame, fragmented message and inflate limits for each active HTTP and HTTPS listener. Warns about the default ratio, an unbounded or oversized message, or another compressed socket with too large a frame limit. Skipped for other adapters and uncompressed connections |
| Encryption secret | Whether `Brando.Crypto` has a secret of its own (`config :brando, Brando.Crypto, secret: …`), one value for every environment of the site ([Encryption secret](deployment.md#encryption-secret)). A warning when none is set and Brando uses the endpoint's `secret_key_base`, and when the secret is the same value as `secret_key_base`; an error when it is not a string of at least 32 bytes, or still the installer's placeholder |
| Encrypted data | Whether this installation's encryption secret wrote the database, by its marker ([Copying a database between environments](deployment.md#copying-a-database-between-environments)). An error when the marker does not decrypt, or when there is none and values do not decrypt, with how many of each kind (two-factor secrets, webhook secrets, notification route URLs, Figma credentials) and whether the secret changed here or the database came from another host. Skipped before the migration that adds the marker. Reads only |
| Video providers | The problems `Brando.Videos.ProviderConfigCheck` logs at boot, in the same words: a provider with some of its credential keys set and others missing or empty, credentials without a webhook secret (`read_only_api_key` counts for Bunny), and a `default_video_upload_strategy` whose provider has no usable credentials. A provider with no configuration at all is not listed. Each problem is a warning; see the [videos guide](videos.md#boot-time-configuration-check) |
| Soft delete | That the application's repo has Brando's soft-delete functions (`use Brando.SoftDelete.Repo`), which every delete and restore calls: without them nothing can be deleted, and the application also refuses to boot. An error names the line to add |
| Sites without a frontend | With `tenancy_mode: :multi` and a non-empty `site_frontends` ([per-site layouts and templates](tenancy_and_environments.md#per-site-layouts-and-templates)): each active site, or environment, with no entry, whose pages answer 404 and cannot be previewed, and each entry whose key names no site or environment. In the admin, only the site it runs in is checked for an entry. Skipped otherwise |
| Pages without their template | With `tenancy_mode: :multi` and a non-empty `site_frontends`: per site and environment, the pages whose `template` is not a function of that site's `PageHTML`, counted, with the templates named. A site without a frontend is left to the line above. Skipped otherwise |
| Admin routes | For each of the application's Blueprints with an admin listing or form route that declares a form (a `forms` block) or has its form LiveView routed, the route helper its rows and links call, `admin_<singular>_form_path` with `:update` (`admin_<scope>_<singular>_form_path` with `router_scope:`). A schema routed only as a listing, with no `forms` block, has no editor and passes ([A listing with no form](blueprint_listings.md#a-listing-with-no-form)). A site still routing 0.53's `<Name>CreateLive`/`<Name>UpdateLive` fails here; `mix brando.migrate54` converts generated ones |
| Admin assets | The `@brandocms/brandojs` version the admin installs against Brando's: from `node_modules` for an npm version, from `assets/backend/.yalc` (or the checkout it links to) for a local source. An npm install at another version suggests `mix brando.assets.setup --npm --backend-only`, or `--local --backend-only` for a development Brando, which has no npm release |
| Admin CSS compiler | The native EuropaCSS packages in `assets/backend` (`Brando.EuropaCSS`): `@brandocms/vite-plugin-europacss` and `@brandocms/europacss-cli` declared from npm at the versions Brando's backend template pins, and installed at them. The legacy `@brandocms/europacss`, a Yalc copy or path, or another version is a warning with `mix brando.gen.backend --upgrade` as the fix; an install behind `package.json` asks for `pnpm install`. Skipped in a release |
| Image configs | Images made with an older image config: what Utilities → Recreate changed images recreates. Images made before Brando recorded configs are split, as a dry run of `mix brando.images.adopt`, into those whose files already match and those that differ, counted by how they differ (formats, sizes, missing files, dimensions). With no image files in the media folder at all, it says so and asks for the media instead of a recreate |
| Image srcset sizes | Image and gallery fields whose `srcset` names a size their config does not have with the `default_config` in effect: a field with a `srcset` and no `sizes` of its own takes its sizes from `default_config`, which may have been narrowed since. Such a field is read and rendered without those entries, and the log says so once per field. The fix: add the size to `default_config`, or to the field's own `sizes` |
| Rich text in subforms | Fields that print as rich text on a row but as escaped text through its owner. Draw the field as `:rich_text` in the owner's subform, including when the subform omits it. The [rules for printing](blueprint_forms.md#rich-text) account for default and named forms and component-only subforms |
| Rows without an id in forms | Forms that draw, as a subform or a `:multi_select`, the rows of an association whose schema has no `:id` as its primary key. Such a form does not open, as nothing tells the rows apart. The Blueprint reports it as it compiles, but not when only the rows' schema has changed. The fix: [give the table an `id`](migrating_from_053.md#rows-without-an-id) |
| Locked inputs in embedded rows | Inputs locked with `readonly:` or `disabled:` in the rows of an `inputs_for` over an `embeds_many` whose embedded schema has no primary key. A save keeps a locked input in a row by the row's id, so in these rows the lock is only shown: an editor can change the value by sending it. The form warns when it compiles if the embedded schema compiled first. The fix: give the embedded schema an id, or leave the input unlocked |
| Modules | Blocks behind their module's version, per module |
| Module media drop | Multi modules whose media drop setting no longer fits their children: the child module deleted or moved, its ref renamed or retyped, or the module no longer multi. Their blocks show no drop zone and the definition export leaves the setting out; choose the child and ref again in the module editor, or clear them |
| Module entry paths | Liquid module code that reads a multi module's entries as Villain stored them, `{{ link.data.vars.url }}`, which renders nothing since the blocks conversion; `brando_219` rewrites it to `{{ link.vars.url }}`. Datasource modules are left out: their `entries` are records |
| Filters on rendered blocks | Liquid that filters a rendered block field before `raw` in modules, containers, menus, HTML and SVG refs, media refs that offer SVG, and [definition files](module_definitions.md). Each environment checks its own overrides and the shared templates it uses, including those still referenced after being disabled. The report marks shared rows with `[public]`. Print the field directly with `raw` and change the markup in the module's template. The check follows literal field names in a single expression. It cannot follow a value through `assign` or resolve a computed field name |
| Link globals in HEEx | HEEx module and container code that uses a link global as a string: joins it with `<>`, compares it, passes it to a function or gives it to a component attribute such as `<.link href={...}>`. A link global is its var in HEEx, so these raise, compare false or link nowhere; wrap it in `Brando.Villain.Filters.link_url/1`. `<.entry_link var={...} />`, `<.entry_link href={...}>`, `:if` and printing it need no change. It reads the code as text, so a use it lists may be fine, and a global reached through a variable is not seen |
| Liquid in editor text | Refs and vars holding `{{` or `{%`, on blocks and module definitions, which print as text; SVG and HTML refs are templates and are left out |
| Block uids | The number of block rows whose uid is not letters, digits, `-` and `_` ending in anything but `-`, a shape Brando holds new uids to. A row stored before that check keeps its uid and renders without the markers frontend edit and live preview find it by. The fix duplicates each block and deletes the original, and gives the SQL that lists the rows; look into any uid holding markup. Earlier revisions that hold a deleted row can no longer be activated. Rows are not rewritten |
| Translation galleries | Independent translations that still point at a gallery record another language version of their group uses, named by schema, id and language. A synchronized translation shows the source's galleries, and **Make independent** gives it copies of its own; one made independent before it did keeps the shared record, so editing its gallery changes the other version too. The fix runs `mix brando.translations.split_galleries`, which copies each shared gallery for the translation |
| Fragment pages | Fragments not in the trash whose page is in the trash or gone, named by parent key, key and language. The site still shows them, but the admin lists a fragment under its page; the pages listing shows these under Fragments without a page, where each can be given a page or deleted. A page deleted before 0.55 left its fragments on it. Fragments that never had a page are counted in the summary, which stays OK |
| Stored colours | Colours stored before colour values were checked that are not colours (`Brando.Color`): module var defaults, colour vars in blocks and entries, palette colours and the `:color` fields of Blueprints, subform rows included. Palette keys, namespaces and colour keys that are not CSS names (letters, digits, `-` and `_`) are listed with them |
| Sitemap | A sitemap module, and a sitemap generated within two days |
| robots.txt | `/robots.txt` routed to Brando, and no static file in front of it: a `priv/static/robots.txt` counts only when the endpoint's `Plug.Static` serves it, by its `only:` (a literal list, or `static_paths/0` on Phoenix 1.7 and later) or for want of one, and the fix names that setting |
| Static paths of served builds | With a site served from its published build (deploy strategy `:local`): the web module's `static_paths/0` is the same list as the `only:` of the endpoint's `Plug.Static`, read from the endpoint's source, and each prefix only one of them names is listed. A file under a prefix only `only:` names is answered with the build's 404 page. Skipped without such a site, or when the source can't be read: a release has neither the source nor a record of the options `Plug.Static` was compiled with, so there it says it runs in development. A web module without `static_paths/0` is a warning even then |
| JSON-LD | An identity for each language with a name and a logo, and a site URL |
| Alt text | Images without alt text, per content language |
| Media paths | Image and file rows, deleted ones included, whose stored path leaves the media folder: an image's path or one of its sizes, or a file's name, that is absolute, starts with `~/` or climbs out with `..`. Brando refuses such a path when it is saved and in every file operation, but a row stored before that check keeps it, and the crop editor may have written an upload to the place it names. The details list each row and its path: remove what was written there, then delete the row or have a superuser correct its path |
| Deprecations | Calls to Brando functions marked `@deprecated` in the project's `lib/`, following aliases, imports and pipes |
| Release dependencies | Development and test libraries the release ships: from the terminal, `mix.exs` dependencies whose `only:` is missing or includes `:prod`; in a production release (its admin or a remote shell), the ones it loaded. Tidewave, the coding agents' MCP server, is a warning in `mix.exs` and an error when a production release has it loaded: the check cannot tell whether the endpoint plugs it, and a plugged Tidewave strips the frame protection headers from every response. The test libraries are ExMachina, Mox, Bypass, Mimic, Wallaby and ExCoveralls; installers before 0.55 added ExMachina to every environment, with the factory under `lib/`. Skipped under `MIX_ENV=test` and in the admin of a development server |
| Dependency sources | Brando as a path dependency (`{:brando, path: "../brando"}`), read from where the running Brando was compiled from, so a release reports it too; and, from the project's source, each `@brandocms` package an asset project (`assets/backend`, `assets/frontend`, `assets/sites/*`) takes from a `link:`, `file:` or `portal:` path other than a Yalc copy. The Docker build Florist runs installs from an asset project's `package.json`, lockfile and `.yalc` copy alone, so it fails late or builds against whatever is at the path, and a path dependency recompiles every dependency when its checkout moves. A path is a warning, and an error in production (a production release, or `MIX_ENV=prod`). The doctor has no deploy mode, so from a development shell it stays a warning: `mix brando.doctor --strict` before a deploy fails on it. A Yalc copy (`file:.yalc/…`) builds, but a deploy ships whatever the copy holds: a warning while Brando has an npm release, and only listed for a `-dev` Brando, whose installer sets the admin up with one |
| Deploy hosts | `PHX_HOST` in `.envrc.prod` and `.envrc.staging` still the placeholder `mix brando.install` writes without `--domain`: `my-app.com` and `staging.my-app.com` for the application `:my_app`. Only an exact match counts, by each file's last `PHX_HOST` line; a site whose domain really is the placeholder skips the check. A file without a `PHX_HOST`, or with an empty one, warns too. Skipped without the files and in a release |
| Preview hosts | With `preview_host` set for static sites' build previews ([Preview hosts](tenancy_and_environments.md#preview-hosts)): a value that is no string, a pattern that does not name `{site_key}` once as its whole first label, or has no host name of two labels after it, and one an installation host matches, are errors, as at boot. With `tenancy_mode` other than `:multi` it says the setting has no effect. Warnings: an active static site with no preview host (a key longer than 63 bytes, a host longer than 253, or a host an environment binds, named with the site that binds it), a session cookie `domain` in the endpoint's socket session options that covers the pattern's base, and, with the served hosts file on, a preview host its DNS check does not admit, with the wildcard record as the fix. Skipped without the setting |
| Site assets outside development | In development, the application's `hmr` under `:test`, `:e2e` and `:staging`, each read as for the test database below when its `config/<env>.exs` exists. Outside production the site loads its assets from the Vite dev server unless `hmr` is `false`, so an application that sets it only in `config/dev.exs` and `config/prod.exs` renders those environments' pages with whatever answers on Vite's port, or without scripts and styles. The fix is `config :my_app, hmr: false` in `config/config.exs`, with `hmr: true` in `config/dev.exs` only, as `mix brando.install` writes them ([Vite dev servers](installation.md#vite-dev-servers)). An environment whose configuration cannot be read is left out. Skipped without any of those files, or when none can be read |
| Background jobs in tests | In development, the `config :brando, Oban` that `mix test` gets (read as for the test database below), laid over Brando's default as at boot ([Background jobs](deployment.md#background-jobs)): without one, the tests run Brando's Oban, whose queues, cron plugin and stager query outside the SQL sandbox. Oban's `testing: :inline` or `:manual` passes, and so does `queues: false` with `plugins: false` and `stager: false`; queues left out or empty are Brando's, unless the test configuration sets `config :brando, :oban_defaults, false`. The fix is the configuration in [Testing](testing.md#setting-up). Skipped without `config/test.exs` or without tests |
| Test database | In development, the Repo's database for `:test` (read from `config/config.exs` and `config/runtime.exs` in the current shell) against the one in use: a `runtime.exs` that reads the Repo `url:` from the environment in every environment makes `mix test` use, and migrate, the development database |

With tenancy enabled, the content checks (pages without their template, image configs, modules, module
media drop, module entry paths, filters on rendered blocks, block uids, stored colours, sitemap,
JSON-LD, alt text, media paths) run in every environment of every active site,
and their details name the environment. The check for filters reads each site's
definition directory once. In the admin it checks the current environment
and its site's definitions.

## In the admin

**Configuration → Utilities** shows the same checks as the System check
card. They run in the background when the page opens, so the page itself does
not wait; "Run again" repeats them. Each row shows what was found, its status,
the fix, and a link to the screen that fixes it where there is one. The
details under a row are what `--verbose` prints. The Versions row starts with
the running Brando and its source.

A release has no source tree, so in production the checks that read the
project's files (admin assets, deprecations and deploy hosts among them) are
skipped and say so, and Dependency sources checks only Brando's own source.

<!-- usage-rules:start topic="deployment" -->

## Add a check

A check is a module implementing `Brando.Doctor.Check`. It reads, and returns
a `Brando.Doctor.Result`:

```elixir
defmodule MyApp.Doctor.SearchIndex do
  use Brando.Doctor.Check

  @impl true
  def id, do: "search_index"

  @impl true
  def label, do: "Search index"

  @impl true
  def run(_context) do
    case MyApp.Search.unindexed() do
      [] ->
        ok("up to date")

      entries ->
        warning("#{length(entries)} entries not indexed",
          fix: "run mix my_app.reindex",
          items: Enum.map(entries, & &1.title)
        )
    end
  end
end
```

Register it, and Brando's own checks run first:

```elixir
config :brando, Brando.Doctor,
  checks: [MyApp.Doctor.SearchIndex],
  # Leave out a check that does not apply
  skip: [Brando.Doctor.Checks.AltText]
```

- `ok/2`, `warning/2`, `error/2` and `skipped/2` take `:fix` (what to do),
  `:items` (what `--verbose` lists) and `:link`, an admin LiveView or path and
  a label: `link: {MyAppAdmin.SearchLive, "Open search"}`.
- Return `true` from `needs_source?/0` when the check reads the project's
  files, so it is skipped in a release.
- `run/1` gets a `Brando.Doctor.Context`. `Brando.Doctor.Context.each_environment/2` runs a
  function in each tenant environment the check should cover.
- `label/0` and the result text appear in the admin card too. Translate them
  with the application's Gettext backend if the admin is used in more than one
  language; the doctor runs checks in the admin user's locale there, and in
  English in the terminal.
- A check that raises, or takes over a minute, is reported as an error; the
  others still run.

<!-- usage-rules:end -->
