# Migrating from Brando 0.53 or 0.54

Brando 0.55 changes application source, Brando-owned database tables, Blueprint
storage contracts, persisted block data, identifiers, and Gettext structure.
Tasks do most of the work, and each phase stops for you to review what they
did, so treat the upgrade as a rehearsed deployment. Applications on the `0.54`
branch follow the same order and skip one task.

## Which guide

Find the newest Brando migration the application has copied:

```shell
ls priv/repo/migrations | grep -o 'brando_[0-9]*' | sort -t_ -k2 -n | tail -1
```

| Newest migration | The application is on | Follow |
| --- | --- | --- |
| `brando_55` or lower | 0.51 (`legacy`): Vue admin, no Blueprints | [Migrating from 0.51](migrating_from_051.md) |
| `brando_56` to `brando_102` | 0.52 or 0.53: Blueprints, content still Villain JSON in `data` columns, no `*_blocks` tables | This guide, both source tasks |
| `brando_103` to `brando_130` | 0.54: blocks | This guide, without `mix brando.migrate54` |
| `brando_131` or higher | a 0.55 development build | Rerun `mix brando.migrate55` (see [Run the source tasks](#run-the-source-tasks)), then this guide from section 3 |

The `@version` in `deps/brando/mix.exs` is a weaker signal: a development
checkout reported `0.53.0-dev` from mid-2022 to the 0.53.0 release in 2024.

An application installed with a 0.55 development build's `mix brando.install`
may have no `use Brando.SoftDelete.Repo` in its Repo, and Brando stops it at
boot until the line is there. Moving its Git pin from one `0.55.0-dev` commit
to another crosses no version, so `mix igniter.upgrade brando` changes
nothing for it. Before deploying, add the line after `use Ecto.Repo` in
Brando's Repo (the one `config :brando, repo_module:` names) by hand:

```elixir
defmodule MyApp.Repo do
  use Ecto.Repo, otp_app: :my_app, adapter: Ecto.Adapters.Postgres
  use Brando.SoftDelete.Repo
end
```

or rerun `mix brando.install`, which adds it (as does `mix brando.migrate55`).

- On 0.52 (`brando_87` or lower), first make the changes in the 0.53.0
  section of `CHANGELOG.md`. No task covers the 0.52 to 0.53 source changes.
- With Villain content, `mix brando.migrate` converts it to blocks
  (`brando_103` onward), and the Blueprint snapshots predate that conversion.
  Read [Legacy snapshots](#legacy-snapshots) before generating Blueprint
  migrations.
- `mix brando.migrate54` ships in 0.55 and is removed in 0.56, so a 0.53 site
  upgrades to 0.55 before going further ("How long source migrations ship" in
  `UPGRADE.md`).

## The short version

Without named environments, the upgrade is these commands, in this order:

```shell
# 1. Recovery point: commit, back up, start the old site (by hand)

# 2. Source
elixir /path/to/brando/scripts/prepare_055_deps.exs --brando-ref <commit sha>
mix deps.unlock --all
mix deps.get
mix brando.migrate54                  # from 0.53 only
mix brando.migrate55
mix format
mix compile --warnings-as-errors
mix brando.gen.backend --upgrade
mix brando.assets.setup --backend-only

# 3 and 4. Database and derived data
mix brando.upgrade.database           # again after each stop, until it says it is done

# 5. Gettext
mix brando.gettext.reconcile

# 6. Final deployment gate
mix brando.gen.migrations --refresh   # old copies an empty database would stop at
mix brando.upgrade.snapshot …         # compare the public pages with the old site
```

Stop and review at these points:

- **After each source task.** Igniter shows the diff and asks before writing.
  What the task prints is your to-do list: its warnings and notices name, with
  file and line, what it left for you. Work through them in
  [Fix what the tasks list](#fix-what-the-tasks-list) before compiling.
- **After `mix brando.gen.backend --upgrade`.** Review its diff, and port the
  application's own admin CSS ([Admin assets](#admin-assets)).
- **At each stop of `mix brando.upgrade.database`.** It stops after a failed
  conversion check and after writing the Blueprint migrations, and asks before
  every step that changes the database. The copies of Brando's migrations it
  makes are Brando's templates, checked before they run: commit them with the
  rest of the upgrade. On a Fabric deployment, hand the database user
  `oban_job_state` (below) before you answer yes to the migrations.
  Publish the fragments the site shows before you answer yes to the resave
  ([section 4](#4-repair-derived-data)).
- **After `mix brando.gettext.reconcile`.** Review the catalog diff.

And these, which no task does for you:

- Change the Dockerfile's `FROM … twined/fehn:<tag>` to a fehn 4.2 variant for
  the server's Ubuntu release, and build the admin with Node 24
  ([Dependencies and toolchain](#dependencies-and-toolchain)).
- Add the two `Brando.Vite` watchers to the endpoint in `config/dev.exs`, so
  `mix phx.server` starts the Vite dev servers
  ([Vite dev servers in development](#vite-dev-servers-in-development)).
- On a database deployed with the bundled Fabric workflow, give the
  application's database user ownership of `oban_job_state` before
  `brando_153` runs ([section 3](#3-generate-and-review-database-migrations)).
- In an application that sets `config :brando, Oban` itself, look at the jobs
  waiting in Brando's queues before the first deploy, which now also runs
  Brando's queues and nightly jobs, purgers among them
  ([section 4](#4-repair-derived-data)).
- With group authorization, grant `brando.notifications.manage` to the groups
  that should manage notification routes ([section 4](#4-repair-derived-data)).

With named environments, `mix brando.upgrade.database` refuses to run: follow
sections 3 and 4 by hand.

`mix igniter.upgrade brando` does not cover this upgrade. It updates Brando and
runs Brando's `mix brando.upgrade FROM TO` hook, which runs
`mix brando.migrate55` when the upgrade crosses into 0.55 and copies Brando's
missing migrations. But a 0.53 or 0.54 `mix.exs` needs the changes in
[Dependencies and toolchain](#dependencies-and-toolchain) before Brando 0.55
resolves, and the hook refuses versions older than `0.54.0-dev`. Within the
0.55 line it copies new migrations without rerunning `mix brando.migrate55`
([Framework migrations and upgrades](generators.md#framework-migrations-and-upgrades)).

## 1. Establish a recovery point

Before updating the dependency:

1. Commit the complete application worktree, including every existing Ecto
   migration and Blueprint snapshot.
2. Back up the production database and Gettext catalogs.
3. Rehearse the upgrade on a copy of production data or an equivalent staging
   database.
4. Record which database-backed Blueprints already have generated snapshots
   under `priv/blueprints/snapshots`.
5. Start the old site and leave it running through the upgrade (below).

Do not delete a snapshot to repair history. A missing snapshot can make an
existing table look new to the generator.

### Keep the old site running

The final gate compares the public pages before and after the upgrade with
`mix brando.upgrade.snapshot` (see [Final deployment gate](#6-final-deployment-gate)),
which fetches the pages from both sites while they run. Start the old site now,
before changing anything:

1. Restore the production dump twice: one database to upgrade, and an
   untouched copy for the old site.
2. Run the old site from a checkout of the pre-upgrade commit, such as a Git
   worktree (`git worktree add ../myapp-before HEAD`), against the untouched
   copy and on a port of its own (4000, say).
3. Check that it compiles and serves, and leave it running.

A new worktree compiles every dependency from scratch, and an old lock may not
build on a current OTP: one 0.53 site's lock held a `mochiweb` that does not
compile on OTP 27, where `maybe` is a reserved word, and built on OTP 26 with
Elixir 1.17. Give the worktree the toolchain its lock builds on, in a
`.mise.toml` of its own.

## 2. Update source with Igniter

### Dependencies and toolchain

Brando 0.55 does not resolve against a 0.53 or 0.54 `mix.exs`, and the source
tasks run only once it does. Brando's script makes the changes; run it from the
application's root:

```shell
elixir /path/to/brando/scripts/prepare_055_deps.exs --brando-ref <commit sha>
```

`--brando-ref` points the Brando dependency at a commit on GitHub. To rehearse
against a local checkout, give `--brando-path /path/to/brando` instead (see
[Working against a Brando checkout](#working-against-a-brando-checkout) for
picking up edits to it); deploy from the commit, since the release's Docker
build cannot see a checkout outside the project. `--dry-run` writes nothing. The script edits `mix.exs` as text and
prints each change, then lists the `timex` calls left in `lib/` and what
`mix.lock` still has on HTTPoison or hackney 1. Running it again changes
nothing.

Then unlock everything and fetch. The old lock holds versions the new Brando
cannot use, and Mix names `the lock` in the conflict:

```shell
mix deps.unlock --all
mix deps.get
```

On a 0.53 site this resolves on the first `mix deps.get`. When it does not,
the conflict is in a package the script leaves alone:
[Dependencies by hand](#dependencies-by-hand) lists what the script changes and
how to fix the rest. Starting from the `mix.lock` of a site already on 0.55
also works.

Pin the toolchain with mise or asdf:

- Elixir 1.18 or newer on OTP 27 or newer. Develop on Elixir 1.19 or newer: on
  older Elixir, Phoenix 1.8's code reloader unloads every consolidated protocol
  on every request, which adds 50 to 70 ms to each request in development.
- Node 24. The admin's `engines` (`>=24.0.0`) rejects Node 22 and older, and
  the odd 23, in pnpm installs. The script and `mix brando.doctor` print the
  `node` on the PATH and warn about one the builds refuse.
- For the release build, change the Dockerfile's
  `FROM --platform=linux/amd64 twined/fehn:<tag> as deps` line to the fehn 4.2
  variant for your server's Ubuntu release: older tags cannot compile Brando's
  Elixir `~> 1.18`, and no task rewrites `FROM`. [The Docker build](deployment.md#the-docker-build)
  lists the variants and how to check a server.

### Run the source tasks

If the application has never been run through `mix format`, run it and commit
the result first, so the tasks' diff holds only their changes. Then:

```shell
mix brando.migrate54   # from 0.53 only
mix brando.migrate55
```

Neither task compiles the application. They load the dependencies and the
configuration and rewrite source written for the old Brando, which usually
compiles only after both have run. Each shows its diff and asks before writing;
`--dry-run` only shows it. Both match legacy syntax and missing configuration
only, so a second run on migrated source changes nothing. Rerun
`mix brando.migrate55` after updating Brando to a later 0.55 build, to pick up
rewrites added since.

Read what each task prints:

- **The diff** is what it rewrote. Review it as you would a colleague's commit;
  [What the source tasks change](#what-the-source-tasks-change) describes each
  rewrite.
- **Notices** say what it decided, such as the Blueprints it set
  `persist_identifier false` on and the listing actions it removed.
- **Warnings** list, with file and line, what it found and could not rewrite,
  and the decisions it leaves to you. They are the next step.

`mix brando.migrate54` writes every `config :brando` setting the upgrade asks
for at once (`repo_module`, `mailer` and a placeholder sender), and
`mix brando.migrate55` finds them in place: any change to the configuration
recompiles Brando, which takes about a minute.

When a site deploys with Fabric (`deployment.cfg` and `fabfile.py`),
`mix brando.migrate55` also writes a `florist.config.exs`. Review it before the
first Florist command, as
[Review a generated Florist configuration](#review-a-generated-florist-configuration)
describes. Named environments and multi-site tenancy stay opt-in: see
[Named environments](#named-environments).

### Fix what the tasks list

Work through what the tasks listed, then the items no task can find. Fix the
sender first, before the first compile.

**Listed by the tasks:**

1. **The placeholder sender.** Replace `noreply@example.com` in
   `config :brando, Brando.Mailer, from: {"My site", "noreply@my-site.com"}`
   with an address your mail provider sends for, and configure the mailer's
   production adapter in `config/runtime.exs` ([Email](email.md)). Make your
   own configuration changes in the same pass. Outside development and test,
   Brando treats a sender on a domain reserved for examples as no sender: it
   sends nothing, and `mix brando.doctor` fails until it is replaced. A sender
   set anywhere in `config/*.exs`, inside an `if config_env() == :prod` block
   included, gets no placeholder.
2. **Listings left as they are.** Write a row component for each
   ([Rows](blueprint_listings.md#rows)). Replace positional `child_listing`
   declarations with child schemas, and redesign exports that use the removed
   `after_export` callback. Of the listed actions with options beyond `label`,
   `event` and `confirm`, remove the ones `default_actions` already offers
   (edit, duplicate, delete).
3. **Edited Create/Update LiveView pairs.** Merge each into one
   `<Name>FormLive`, as the task did for the unedited ones, and point both
   routes at it. For a route shape the task could not scope, it prints the
   fix: `as:` on the scope and `router_scope:` on the Blueprints routed in it.
   Without the form route, the listing's edit links crash; `mix brando.doctor`
   reports each Blueprint whose route helper is missing.
4. **Navigation reads and page loads.** Read menu items through
   `Brando.HTML.get_menu_item_url/1`, `get_menu_item_text/1`,
   `get_menu_item_target_blank/1` and `item.children`. Give the listed
   `Pages.get_page/1` calls `preload: [:vars]` where their page's vars are
   read.
5. **`.html` reads.** A fragment, and a schema whose Villain field moved to
   blocks, has no `html`, and reading it fails the page with a `KeyError`. Read
   `rendered_blocks` (`rendered_hero_blocks` for `hero_html`), or render a
   fragment with `Brando.Pages.render_fragment/1`.
6. **Reads of an `:entries` relation.** It holds the join rows, each with its
   `identifier`, so `Enum.map(project.related_entries, & &1.entry_id)` fails
   with a `KeyError`. Preload the identifiers through the rows and read the
   entry id there:

   ```elixir
   project = Brando.Repo.preload(project, related_entries: :identifier)
   ids = Enum.map(project.related_entries, & &1.identifier.entry_id)
   ```

   The rows come in the order the editor picked them; a list query on `ids`
   does not keep it (see [Entries](blueprint_fields.md#entries)).
7. **Blueprint inputs.** Give a listed `:multi_select` on a has_many relation
   `relation:` as well as `relation_key:`: the join schema's belongs_to on that
   key (`relation_key: :category_id, relation: :category`). On a listed
   `:entries` input, keep only options identifiers have: order by identifier
   columns (`%{order: "asc language, asc title"}`) and drop `preload:` (see
   [Related entries](blueprint_forms.md#related-entries)).
8. **Gettext calls in Blueprint labels.** Write them as `t("…")`, which
   translates in the schema's domain; `gettext/1` extracts into `default`.
9. **`use Phoenix.HTML`.** Where the task kept view helpers that are in use,
   add `{:phoenix_html_helpers, "~> 1.0"}` to `mix.exs`. Replace any other
   `use Phoenix.HTML` it lists with `import Phoenix.HTML`.
10. **Video scripts.** A file video's `data-src` is on its
    `[data-smart-video]` wrapper, and `<.video>` and `{% video %}` render it
    lazy by default, as video blocks do: the `<video>` has no `src` until
    the site's script sets it. In each listed script under `assets/`, read
    `el.closest('[data-smart-video]').dataset.src`, or fall back to it. A
    site whose script expects `src` on the `<video>`, or a video that must
    start before any script runs, passes `lazy: false` to `<.video>` or
    `{% video %}` (see [Lazy loading](videos.md#lazy-loading)).
    `brando_254` clears the Lazy load Offs stored on videos, and `brando_255`
    those on modules' and blocks' video refs (see Lazy videos below). Pages
    show the new markup once the resave in section 4 has rendered them.
11. **`list_*` calls with no `order:`.** The migrations rewrite rows, and a
    query without `ORDER BY` returns them in storage order, so a page may
    change order (the first category of a menu, articles with equal
    `sequence`). Give each listed call an order before comparing public pages
    with the old site, and check the site's other queries (`Repo` and
    `Ecto.Query`) by hand.
12. **Identifier persistence.** Set `persist_identifier false` on each
    Blueprint the task could not decide, and on any other Blueprint that should
    not persist identifiers. Persistence defaults to true.
    `mix brando.identifiers.sync` then deletes such a Blueprint's identifiers,
    and any pick that points at them.
13. **Slug inputs in the application's generator template.**
    `priv/templates/brando.gen.blueprint/blueprint.ex` is EEx, so the task only
    lists its lines: change `from:` or `for:` on a slug input to `source:`.
14. **Image sizes.** Where the task wrote `default_srcset:` as
    `srcset: %{default: […]}`, check that the sizes it names are in the asset's
    `sizes`.
15. **Villain parser overrides of blocks Brando no longer renders**, such as
    `slideshow/2`. Delete them: nothing calls them.
16. **`get_entries_from_identifiers` calls** whose preloads the task could not
    read. Pass them as `%{preload: [:cover]}`.
17. **Endpoint plugs.** When the task could not find the endpoint, add
    `plug Brando.Plug.Markdown` and `plug Brando.Plug.IndexNow` to it, before
    the router ([Markdown alternates](markdown_alternates.md),
    [IndexNow](identity_and_seo.md#indexnow)). Live previews also need two
    endpoint changes; when the task could not make them, it says which:
    - `plug Brando.Plug.SiteAssets` right before the plug that serves the
      site's static files (`plug Plug.Static`);
    - the live preview socket, next to `socket "/admin/socket"`:

      ```elixir
      socket "/__livepreview/socket", BrandoAdmin.LivePreviewSocket,
        websocket: [check_origin: false],
        longpoll: false
      ```

    See [Live preview](live_preview.md#what-the-preview-page-can-reach).
    With `tenancy_mode: :multi`, add `plug Brando.Plug.Usage` first in the
    endpoint, before `Brando.Plug.SiteAssets`, so each site's requests are
    counted whatever answers them
    ([Usage per site](tenancy_and_environments.md#usage-per-site)). The task
    does not add it.
18. **Module aliases in braces** the new name cannot share. Write the new name
    (the table is in `UPGRADE.md`); the old names warn until 0.57.
19. **An edited `scripts/sync_gettext.sh`.** Compare it with Brando's and merge
    by hand.
20. **A dashboard that renders only a header.** The admin's start page is the
    application's own `MyAppAdmin.DashboardLive`. In the one the task listed,
    render the dashboard component, as the installer's template does:

    ```elixir
    def render(assigns) do
      assigns = assign_new(assigns, :authorization, fn -> nil end)

      ~H"""
      <.live_component
        module={BrandoAdmin.Components.Dashboard}
        id="admin-dashboard"
        current_user={@current_user}
        authorization={@authorization}
      />
      """
    end
    ```
21. **The encryption secret.** The task has `config/runtime.exs` read
    `Brando.Crypto`'s secret from `BRANDO_ENCRYPTION_SECRET` in prod, when it
    is set, and `config/dev.exs` import `config/dev.secret.exs` when it exists.
    Until both are set, Brando keeps encrypting two-factor secrets, webhook
    secrets and the rest with each environment's `secret_key_base`, so a
    database copied between environments cannot read them
    ([Encryption secret](deployment.md#encryption-secret)). Production's
    current `SECRET_KEY_BASE` becomes the site's secret, which keeps what
    production encrypted readable, without re-encrypting anything:

    1. Set `BRANDO_ENCRYPTION_SECRET` in `.envrc.prod` and `.envrc.staging` to
       production's current `SECRET_KEY_BASE`, upload them
       (`florist prod env:upload`, `florist staging env:upload`) and deploy.
    2. Give production a new `SECRET_KEY_BASE`, upload it and deploy again.
       Everyone is signed out once. Otherwise the value developers keep would
       still be the key production signs sessions and tokens with;
       `mix brando.doctor` warns while the two are the same.
    3. Write the same value to `config/dev.secret.exs`, which Git and the
       Docker build leave out:

       ```elixir
       import Config
       config :brando, Brando.Crypto, secret: "<production's former SECRET_KEY_BASE>"
       ```

    What production wrote stays readable everywhere it is copied. A staging or
    development database whose users set two-factor authentication up there,
    under that environment's own `secret_key_base`, stops reading their
    secrets once it has the shared one: those users set it up again, or the
    database is replaced by a copy of production's. An application that
    already configures `Brando.Crypto` for production (in `config/config.exs`,
    `config/prod.exs` or `config/runtime.exs`) gets no `config/runtime.exs`
    lines, and one that configures it for development (in `config/config.exs`,
    `config/dev.exs` or `config/dev.secret.exs`) no import; a secret in
    `config/test.exs` decides nothing.

**Not found by any task.** Their correct rewrite depends on the application:

- **Languages in `config/runtime.exs`.** `:languages` and `:admin_languages`
  are compile-time configuration. Move them to `config/brando.exs` or
  `config/config.exs`: a release whose `config/runtime.exs` sets either to
  anything other than the compiled value stops at boot (see
  [Configure content and interface languages](i18n.md#configure-content-and-interface-languages)).
- **Vars written through a block changeset.** Seeds or scripts that pass a var
  to `Block.block_changeset/3` or `recursive_block_changeset/4` get its type and
  options from the module's definition of its key (the table template's, for a
  row), and a key with no definition is left out. Define the var on the module
  first. A block save no longer changes a saved block's module unless a
  superuser or `:system` makes it.
- **Rows without an `id` in a form.** A form no longer opens when it draws the
  rows of a `has_many` or `has_one` whose schema has `primary_key false`, or a
  `:multi_select` over one. The Blueprint reports it as it compiles, and
  `mix brando.doctor` lists it under Rows without an id in forms. See
  [Rows without an `id`](#rows-without-an-id).
- **Global set setup in legacy mode.** `/admin/config/global_sets` opens for
  superusers only, as the menu always implied; an admin or editor fills in
  values on the Globals screen.
- **Global values in groups mode.** Filling in global values has its own
  permission, Global sets · Edit values, which Edit includes. A new Editor
  group gets it; groups that exist keep their grants, so an Editor group
  prepared before the upgrade, which can only view global sets, cannot save
  on the Globals screen. To let it fill in values, tick Edit values for the
  group under **Configuration → Permissions**.
- **Link globals in HEEx modules.** `@globals` holds a link global as its
  `Brando.Content.Var`, so `<.entry_link var={@globals["set"]["key"]} />`
  renders its text and target. Printing one, as text or in an attribute, gives
  its URL as before, interpolated too, and one with no address is `nil` as
  before, so `:if`, `||` and `<.entry_link href={...}>` work as they did.
  Where a template uses one as a string (`<>`, a `String` function, a
  comparison, a component attribute such as `<.link href={...}>`), wrap it in
  `Brando.Villain.Filters.link_url/1`. `mix brando.doctor` lists these uses
  under Link globals in HEEx.
- **`format_html:` on `Brando.Villain.parse/3`.** The option is gone, with
  `maybe_format/2` in `Brando.Villain.Parser`: the HEEx formatter could turn an
  editor's text into Liquid. A call that passes it, to `parse/3` or
  `render_block/3`, raises an `ArgumentError`. Remove it from the call.
- **Vars created with an owner in params.** `Brando.Content.Var.changeset/3`
  no longer takes an owner key (`page_id`, `module_id`, `global_set_id`,
  `table_template_id`, `table_row_id`, `block_id`, `menu_item_id`) from
  params. A seed or script that creates a var on its own sets the key on the
  struct, `%Var{page_id: page.id} |> Var.changeset(params)`, or saves the var
  through its owner (`Sites.update_global_set/3`, the page's changeset).

- **Markup editors wrote where text belongs.** Liquid modules print `string`
  and `text` vars, globals and identity links HTML-escaped, braces included,
  so Liquid in them is printed rather than run (a comparison, `truncate` or
  `replace` on them sees the escaped text); header refs show their text as
  typed, with line breaks still as `<br>`; Markdown refs render no raw HTML
  and no script links; a picture's own title and credits are escaped. Look
  for markup in those in the content and move it out: HTML in a Markdown ref
  into a text ref, and formatting in a heading into the module template, as
  a plain-text convention the template turns into markup (`***word***`, say),
  since a heading is plain text. The seeded Hero's heading holds a
  `<span class="soft">`: edit it. `{{ title | escape }}` keeps printing the
  text once. See
  [Writing templates safely](block_editor.md#writing-templates-safely).

  `select`, `color`, `date` and `datetime` vars and other globals print
  escaped as well: a `select` value with `&` or a quote compares as its
  escaped text in a template. Values stored in them that are not valid for
  their type stay until edited, print as text, and are left empty in a copy.

  **Liquid in what editors write prints as text.** A text or Markdown ref, a
  var, a global or a caption no longer runs Liquid, including a text ref on a
  module definition (`{{ forloop.index }}`) and in HEEx modules. Run
  `mix brando.doctor`, which lists refs and vars holding it under Liquid in
  editor text, and move what should run into the module's code. Liquid in a
  module's own code keeps running.

  **Entry data prints as text in Liquid.** `{{ entry.title }}`, `identity`,
  `navigation`, ref data read through `refs` and a datasource's `entries` arrive
  escaped, like a `string` var. A rich-text field prints as before. Where a
  template prints a plain field that holds markup on purpose, add
  `{{ entry.embed | raw }}`. A filter of your own that returns markup for a record
  returns `{:safe, html}`, a record it returns reads like entry data, and a map
  it builds from `block`, `globals` or a multi module entry's `vars` it wraps
  with `Brando.Villain.TemplateView.wrap/2`, or its markup and credential fields
  print
  ([What templates read](block_editor.md#what-templates-read)). A tag of your
  own reads its argument with `Brando.Villain.TemplateView.eval/2`. Passwords and other credentials no longer
  reach templates, through `{% inspect %}` either.

  **Check for escaped markup.** `mix brando.migrate55` checks the literal
  Blueprint forms and definitions in `priv/modules` it can read from source.
  After compiling and migrating the database, run `mix brando.doctor --verbose`
  to check compiled forms and stored templates too.

  - Under **Rich text in subforms**, draw each listed field as `:rich_text`
    in the owner's subform, even if only the row's own form draws it today.
  - Under **Filters on rendered blocks**, print the field with `raw` alone
    (`{{ entry.rendered_blocks | raw }}`) and move changes to the markup into
    the module's template. Check values passed through `assign` and computed
    field names by hand.

  Stored pages keep what they rendered until they are rendered again:
  `mix brando.entries.resave`, which replaces any markup Liquid in editor text
  made.

  A `string` or `text` var that is meant to hold HTML becomes a `rich_text`
  var, its values kept (they render sanitized). In `iex -S mix`, for each
  such var, with the module's id and the var's key:

  ```elixir
  import Ecto.Query

  {module_id, key} = {12, "intro"}
  blocks = from(b in Brando.Content.Block, where: b.module_id == ^module_id, select: b.id)

  Brando.Repo.update_all(
    from(v in Brando.Content.Var,
      where: v.key == ^key and v.type in ^[:string, :text],
      where: v.module_id == ^module_id or v.block_id in subquery(blocks)
    ),
    set: [type: :rich_text]
  )
  ```

  Then resave the entries that use the module (`mix brando.entries.resave`).
- **`html` vars are `rich_text` vars.** `brando_225` renames them in the
  database. In code, match `:rich_text` where you matched `type: :html` on a
  var; module definition files that say `:html` still read, and their next
  export writes `:rich_text`. A rich-text var's value is sanitized when it is
  saved and when it renders: one saved before with unsafe markup renders
  without it, and the editor is asked for safe markup when they save it.
- **Image formats.** Test a resize using every configured output format on
  the deployment host, including on sites with local storage. A failed write
  now fails the processing job. Install the missing libvips encoder or remove
  that format from the image configuration before retrying.
- **Image CDN.** Apply `brando_256_add_image_delivery` for all applications.
  Existing CDN configurations keep flat keys. Check that the workers can
  reach the public `media_url` and that each public image answers `HEAD`
  directly with HTTP 200 and an image content type. With
  `keep_local_copy: false`, run the `image_delivery` queue for deferred cleanup.
  To opt into
  [versioned image delivery](cdn.md#versioned-images-on-digitalocean-spaces),
  run the `image_delivery` queue, deny direct web access to
  `/media/brando-private/` and enable `versioned: true` on the image CDN.
  Keep local copies through the first sync and verification in Utilities.
- **Background renders.** Apply `brando_257_add_render_states` in all
  applications before starting the new workers, including sites without a
  CDN. This stores rejected renders and one previous set of HTML per changed
  entry for [Render recovery](block_editor.md#render-recovery) in Utilities.
- **Module translations.** Apply `brando_258_add_module_translations` in all
  applications before starting the new release. Existing modules start with
  an empty dictionary and can keep their variables named `t`.
- **Site password protection.** Apply `brando_259_add_site_lockdowns`
  after `brando_258` before starting the new release. Before deploying,
  update visitor controllers even on named sites using only `lockdown: true`.
  Add `plug Brando.Plug.Tenant` and replace the session renewal and
  `put_session(:lockdown_authorized, true)` after a successful password
  check with `Brando.Plug.Lockdown.authorize_session/1`. Recompile the
  router with the plug in the public pipeline. Keep configured locks
  through the [rollout](installation.md#upgrading-a-site-with-lockdown).
- **Undoing proposals.** Apply `brando_260_add_undo_to_content_proposal_receipts`
  before starting the new release, which keeps there what
  [undoing a proposal](content_assistant.md#undoing-a-proposal) puts back.
  A proposal applied before it can be undone when its revision or receipt is
  certain to be how the entry was, and is refused otherwise. After rolling
  back, the earlier release undoes from the revision a proposal names. The new
  release names one only when that revision is how the entry was, lists
  included. Undo of the other proposals it applied is refused there, with "An
  entry has no earlier revision to go back to."
- **Recovery copies.** Apply `brando_261_add_entry_recovery` in all
  applications before starting the new release. Unsaved recovery copies no
  longer expire, those from before the upgrade included. Remove
  `:draft_retention_days` and `:resolved_draft_retention_days` from
  `config :brando`: they do nothing. Rolling the migration back is refused
  while its tables hold unsaved work. A recovery copy from before the upgrade
  holds the whole form, and still opens, compares and restores; blocks whose
  modules have changed too much are held back for review. Have your editors save
  before the upgrade: a page of 0.54 or older that is open during it keeps
  nothing of what isn't saved.
- **Pictures in block galleries.** Apply `brando_262_name_gallery_pictures` in
  all applications before starting the new release. It adds an empty column to
  the galleries of every environment. Rolling it back is refused while a
  recovery copy holds unsaved work, as with `brando_261`.
- **Variables with the same key.** `brando_262_name_gallery_pictures` also gives
  every variable of a block, a table row, a module and a table template a key of
  its own. Where several have the key `photo`, the last one prints, and keeps
  it. The others become `photo__2`, `photo__3` and so on, or the next number
  that is free, and keep their place and value. So do two that come in later,
  with an old revision, import or recovery copy. Pages print the same, but a
  template that prints or compares a variable's own key in a loop
  (`{{ var.key }}`) shows the new one. The editor's preview in the block list
  showed the first of two, and shows the one that prints from now on. The
  migration logs how many it has renamed, and in which modules and table
  templates. To see beforehand in how many places there are any, run this in the
  schema of each environment:

  ```sql
  SELECT count(*) FROM (
    SELECT 1 FROM content_vars
    WHERE num_nonnulls(block_id, table_row_id, module_id, table_template_id) > 0
    GROUP BY block_id, table_row_id, module_id, table_template_id, key
    HAVING count(key) > 1
  ) repeated;
  ```

  If it finds any, finish imports before you upgrade. An export from before is
  refused where its table template had two of them, and an import that brought in
  a block with two can't be undone.

  Code of your own that takes the first of them, as
  `Enum.find(block.vars, &(&1.key == "photo"))` does, gets the one that prints
  from then on. Delete the renamed variables from the module if nothing reads
  them, or give them a key that says what they are for. A module or a table
  template with two variables of one key is refused from now on, also when it is
  pasted in. A block can have had two where its module has one: it keeps the
  other as a variable its module no longer defines.
- **Your own controls in a form.** What a page types is stored, and sent again
  after a lost connection, from the `input` event of its fields. A script or
  hook of yours that sets a field's value must dispatch it, as it must for the
  form to see the change: `input.dispatchEvent(new Event('input', {bubbles: true}))`.
- **Your own subform components.** Text typed in their rows while the connection
  is down goes back into a row only when the component says which row it is
  ([Custom subform components](blueprint_forms.md#custom-subform-components)).
- **Media served by the web server.** If nginx, Caddy or a CDN serves
  `/media` without `Brando.Plug.Media`, add the plug's
  `X-Content-Type-Options: nosniff` and `Content-Security-Policy: sandbox`
  headers to it ([How media is served](media.md#how-media-is-served)).

- **Legacy video values.** Moving `Brando.Type.Video` embedded values to
  `Brando.Videos.Video` records takes an application-specific schema and data
  migration; renaming the module corrupts storage.
- **Ref paths and galleries in source templates.** Brando's migrations update
  the module and fragment code stored in the database. In Liquid and HEEx
  templates in the source, update ref paths such as
  `refs.name.data.data.path`, and replace `gallery_images` with
  `gallery_objects`.
- **Datasources outside Blueprints.** Move a `use Brando.Datasource` in a
  standalone schema onto the appropriate Blueprint.
- **Events of your own admin views, for User-role accounts.** In legacy mode an
  event in an application's admin LiveView or LiveComponent is refused to a
  User-role account unless the module lists it as read-only:
  `def __read_only_events__, do: ~w(open_tab toggle_row)`. Editors and admins
  are not affected. List only events that store nothing and send nothing.
- **Custom admin form components.** Call the input primitives
  (`field_base/1`, `input/1`, `label/1`, `error_tag/1`, `submit_button/1`,
  `inputs_for_block/1`, `inputs_for_poly/1`, `array_inputs/1`,
  `array_inputs_from_data/1`, `map_inputs/1`, `map_value_inputs/1`,
  `translate_error/1`) on `BrandoAdmin.Components.Form.Primitives`, and the
  image, file and video drawers and their JS command helpers on
  `Form.ImageDrawer`, `Form.FileDrawer` and `Form.VideoDrawer`, in place of
  `BrandoAdmin.Components.Form`. The assigns are the same;
  `mix compile --warnings-as-errors` reports every old call.
- **Video uploads and the CDN.** Update callers of
  `Brando.Videos.Uploader.initiate_upload/3` for its error tuples and provider
  credential failures. Replace each call to the removed `Brando.CDN`
  key-existence check by hand: `key_available?/2` has inverted truth and
  different error semantics, so a rename is wrong.
- **Function-based `config_target` callbacks** on helper modules. Move them
  onto the relevant Blueprint schema.
- **The frontend.** With Vite 5 or newer, set `manifest: 'manifest.json'` in
  the frontend's Vite config (Vite 3 and 4 manifests work as they are). After
  `mix brando.migrate55` pins `phoenix_live_view` in `assets/**/package.json`,
  refresh the frontend's lockfile and rebuild it, and review a nonstandard
  manifest. Replace custom processing that relied on sharp-cli, and adopt
  `<.head>` (the 0.54.0 section of `CHANGELOG.md`).
- **Redirects on listed SSG paths.** A static build no longer follows a redirect
  off its own origin, and that URL fails the build. Where a path in your SSG
  module redirects to an absolute URL, including one on the site's public
  domain, write the target as a relative path or take the path off the list. Have
  a custom `:fetcher` honour `redirect: false` and return `:headers`.
- **Direct Hackney calls.** Declare `{:hackney, "~> 4.0"}`: hackney 1.x does not
  resolve next to Brando.
- **Tokens in the request logs.** Add `"token"` and `"key"` to
  `config :phoenix, :filter_parameters`, and
  `log: {Brando.Plug.RequestLog, :level, []}` to the endpoint's
  `plug Plug.Telemetry`, as a new install has them
  ([Users](users.md)): otherwise password reset, preview and download tokens
  are written to the log.
- **`<input name="id">`.** LiveView 1.2 warns at compile time, since it
  overrides the form's `id` property in the browser. Rename the field (to
  `_id`, say) and map it back where the form is handled.
- **Optional LiveView WebSocket compression.** On Bandit 1.x from 1.15,
  [configure the socket and listeners together](installation.md#liveview-websocket-compression).
  Set `compress: true, max_frame_size: 1_000_000` on the `/live` WebSocket and
  `max_fragmented_message_size: 1_000_000, max_inflate_ratio: 200` in each
  listener's `websocket_options`, including any runtime replacements.
  Check the deployed settings in Utilities → System check.
- **Visitor addresses behind the proxy.** Add `:x_headers` to the
  `connect_info` of the endpoint's `/live` socket, so `LiveForm` counts
  visitors by their own address and not the proxy's:
  `connect_info: [:peer_data, :x_headers, :user_agent, session: @session_options]`.
  Keep the other transport options.
  In a generated `LockdownController`, call `Lockdown.password?(conn, password)`
  so password attempts are limited.
- **Static deploys with several sites.** With `tenancy_mode: :multi`, an rsync
  or S3 deploy needs a list of destinations, and builds refuse to deploy until
  it is there. Add what each site's target needs to `config/runtime.exs`, with
  `{site_key}` for the site's key so one site cannot name another's destination:
  `config :brando, Brando.Sites.DeployConfig, rsync_targets: ["deploy@static.example.com:/srv/sites/{site_key}"], s3_targets: ["s3://static-bucket/sites/{site_key}"]`.
  An entry without `{site_key}`, such as `s3://acme-www`, is open to every site,
  so it suits only sites deployed by the same people. List a destination not
  named by the site key under that site in a map instead:
  `s3_targets: %{"acme" => ["s3://acme-www"], "beta" => ["s3://beta-www"]}`.
  An existing `rsync_targets` parent such as `deploy@static.example.com:/srv/sites/`
  keeps working, but leaves the sites open to each other until it uses
  `{site_key}` or moves into a map; `mix brando.doctor` warns about each such
  entry. See
  [Tenancy and environments](tenancy_and_environments.md).
- **The admin with several sites.** With `tenancy_mode: :multi`, the admin
  answers on the endpoint's host only (`PHX_HOST`); on a site's host its
  paths answer as paths that do not exist. Give `socket "/admin/socket"` in
  the endpoint the admin socket's origin check, on both transports:
  `websocket: [check_origin: {BrandoAdmin.AdminHost, :check_origin, []}]` and
  `longpoll: [check_origin: {BrandoAdmin.AdminHost, :check_origin, []}]`.
  Add `:uri` to the `connect_info` list of each transport of `socket "/live"`
  (`websocket: [connect_info: [:uri, session: @session_options]]`, and the
  same for `longpoll`), so an admin LiveView refuses a join from a socket on a
  site's host; a new installation gets it from `mix brando.install`. Frontend edit mode adds nothing to the sites' pages. See
  [Where the admin answers](tenancy_and_environments.md#where-the-admin-answers).
- **Provider video libraries with several sites.** With `tenancy_mode: :multi`,
  the video picker's "Add from …" button shows only on sites an installation
  superuser has put in a provider library group, and lists what that group's
  sites hold. Sites that should keep sharing the provider accounts need the
  same group key, set under Sites (`/admin/sites`), after `brando_226` has
  run. See [Video provider libraries](tenancy_and_environments.md#video-provider-libraries).
- **Redirect hosts and LiveView origins with several sites.** `brando_229`
  adds `environments.redirect_hosts`: hosts such as `www.example.com` that
  redirect permanently to the environment's domain, set by a superuser under
  Environments (`/admin/config/environments`). Run `mix brando.gen.migrations`
  for it, then `mix brando.migrate`, and on the server before the new release
  starts: with tenancy, a release stops at boot until it has run (see
  [Run them](#3-generate-and-review-database-migrations), step 6). With `tenancy_mode: :multi`, replace the
  production endpoint's `check_origin` list in `config/prod.exs` with
  `{Brando.Tenant.Origins, :allowed?, []}`, so a LiveView on a site added in
  the admin connects; keep an entry that is neither a site's domain nor the
  endpoint's host in its argument, as in
  `{Brando.Tenant.Origins, :allowed?, [["//*.example.com"]]}`. See
  [Router and request context](tenancy_and_environments.md#router-and-request-context).
- **Static sites served by the installation.** `brando_230` adds
  `sites.published_build`, the build a site with the deploy strategy
  **Served by this installation** answers from. Run `mix brando.gen.migrations`
  for it, then `mix ecto.migrate`: the site registry reads the column, so a
  release with tenancy enabled does not start until it has run. With several
  nodes, a site served this way needs `sites/` on storage every node shares.
  See [Served by this installation](tenancy_and_environments.md#served-by-this-installation).
- **Module definitions from the release.** `brando_231` adds
  `content_definition_applies`, each environment's record of the module
  definitions applied to it from files. Run `mix brando.gen.migrations` for it,
  then `mix brando.migrate` and, with named environments,
  `mix brando.migrate --tenants`. To plan the definitions a release ships in
  `priv/modules` against the database after boot, and show superusers what
  waits, add `config :brando, Brando.Content.Definitions, release_path: "priv/modules"`
  to `config/config.exs` (with several sites, `"priv/modules/{site_key}"`); a
  new install has it. See
  [Applying a release's definitions](module_definitions.md#applying-a-release-s-definitions).
- **A Figma token for connected AI tools.** `brando_232` adds the encrypted
  Figma access token to `mcp_settings`, for the tools that read a Figma frame
  and import its images. Run `mix brando.gen.migrations` for it, then
  `mix brando.migrate`. Nothing else changes until an administrator adds a
  token. See [Build from Figma](mcp.md#build-from-figma).
- **Release changes in the admin.** `brando_233` adds
  `content_definition_batches`, each environment's record of the release
  applies made from **Block modules → Release changes** (or `rpc`), which can
  be kept or reverted, and the definition each apply wrote. Run
  `mix brando.gen.migrations` for it, then `mix brando.migrate` and, with
  named environments, `mix brando.migrate --tenants`. With groups
  authorization, grant **Release module definitions · Apply** to the groups
  that should apply them; superusers always may. See
  [Review and apply in the admin](module_definitions.md#review-and-apply-in-the-admin).
- **Var instructions in each language.** `brando_234` turns
  `content_vars.instructions` into a language map, as `brando_190` did for
  `label`, keeping each existing text under the default language, in every
  environment. Run `mix brando.gen.migrations` for it, then
  `mix brando.migrate` and, with named environments,
  `mix brando.migrate --tenants`. Code that reads a var's `instructions`
  gets a map: read it with `Brando.Type.I18nString.localized/1`. See
  [Vars: values, controls and layout](module_definitions.md#vars-values-controls-and-layout).
- **An index for translation history.** `brando_235` indexes
  `translation_pending_versions` by translation in every environment, so
  saving a source whose translations still have text to translate reads only
  their own history. Run `mix brando.gen.migrations` for it, then
  `mix brando.migrate`.
- **Guidance for building from Figma.** `brando_236` adds `kind` to
  `ai_guidance_versions`, so the guidance connected AI tools get for
  building from Figma is versioned beside the Assistant's. Existing guidance
  stays the Assistant's. Run `mix brando.gen.migrations` for it, then
  `mix brando.migrate`. See
  [Guidance for building from Figma](mcp.md#guidance-for-building-from-figma).
- **A site's own allowed deploy targets.** `brando_237` adds
  `sites.allowed_rsync_targets` and `sites.allowed_s3_targets`, the deploy
  targets a superuser allows a site besides those config lists. They start
  empty, so every site keeps the targets its config allows. Run
  `mix brando.gen.migrations` for it, then `mix brando.migrate`: the site
  registry reads the columns, so a release with tenancy enabled does not
  start until it has run. See
  [A site's allowed deploy targets](tenancy_and_environments.md#a-site-s-allowed-deploy-targets).
- **Languages of deleted translations.** `brando_238` removes the
  synchronized-translation memberships of entries already deleted for good,
  with their pending work, so their languages can be translated again; a
  group with no entry left goes too. A translation in the trash keeps its
  membership. A group whose source was deleted but which still has
  translations stays as it was, and the migration logs it: hand the source
  role on to one of them, or make them independent. Run
  `mix brando.gen.migrations` for it, then
  `mix brando.migrate`. See
  [Synchronized translations](i18n.md#synchronized-translations).
- **The source's previous text for translation reviews.** `brando_239` adds
  `translation_group_members.baseline_texts` and
  `translation_work_items.source_previous` in every environment, so a
  synchronized translation's review item keeps the source's text from before
  the change. Both start empty: a translation keeps the texts from its next
  synchronization, and review items raised before that have no previous
  text. Run `mix brando.gen.migrations` for it, then `mix brando.migrate`. See
  [Synchronized translations](i18n.md#synchronized-translations).
- **The Figma token's expiry.** `brando_240` adds
  `mcp_settings.figma_token_expires_on`, the expiry date an administrator
  gives when saving the Figma token, so the admin and the Figma tools warn a
  week before it. A token saved before has no date recorded until it is
  replaced. Run `mix brando.gen.migrations` for it, then `mix brando.migrate`.
  See [Add the token](mcp.md#add-the-token).
- **Proposal previews for connected AI tools.** `brando_241` adds
  `sites_previews.proposal_id`, the proposal a connected tool's short-lived
  preview link shows; it is empty for every existing shared preview. Run
  `mix brando.gen.migrations` for it, then `mix brando.migrate`. See
  [Proposal preview links](mcp.md#proposal-preview-links).
- **Connecting Figma with OAuth.** `brando_242` adds the site environment's
  Figma app (its client ID and secret, encrypted) and the OAuth connection
  made with it to `mcp_settings`. Every column starts empty: a site with a
  pasted Figma token keeps using it, with its expiry date, until an
  administrator connects Figma. Run `mix brando.gen.migrations` for it, then
  `mix brando.migrate`. See [Connect Figma](mcp.md#connect-figma).
- **Language links for fragments.** `brando_244` adds
  `pages_fragments_alternates` in every site environment, where an
  installation that ran `brando_93` before does not have it already.
  Fragments are not linked by it: run `mix brando.fragments.pair` to see
  which fragments with the same keys it would link, then with `--apply`. Run
  `mix brando.gen.migrations` for it, then `mix brando.migrate`. See
  [Synchronized fragments](i18n.md#synchronized-fragments).
- **Palettes and containers as definition files.** `brando_245` adds
  `uid` to `content_palettes` and `content_containers` in every environment,
  and gives each existing row one derived from its namespace and key
  (palette) or namespace and name (container), so two environments seeded
  alike agree on them. Run `mix brando.gen.migrations` for it, then
  `mix brando.migrate`. The next `mix brando.modules export` writes them as
  files beside the modules. See
  [Palettes and containers](module_definitions.md#palettes-and-containers).
- **Media dropped on a multi module.** `brando_246` adds
  `content_modules.media_drop_child` and `media_drop_ref` in every
  environment: the child module each image or video dropped on a multi
  module's blocks becomes, and the ref it goes in. Both start empty, so no
  module takes dropped media until it is set. Run `mix brando.gen.migrations`
  for it, then `mix brando.migrate`. See
  [Dropping media on a multi module](block_editor.md#dropping-media-on-a-multi-module).
- **Translations applied without review.** `brando_247` adds
  `mcp_grants.auto_apply` (`"none"` for every existing connection),
  `auto_apply_set_by_id` and `auto_apply_set_at`, and
  `content_proposals.auto_applied_grant_id` and `auto_apply_reason`. Run
  `mix brando.gen.migrations` for it, then `mix brando.migrate`. See
  [Apply translations without review](mcp.md#apply-translations-without-review).
- **Where an image came from.** `brando_248` adds `images_sources` in every
  environment: the Figma picture of each image `brando_figma_import_images`
  stores or reuses, from which `brando_figma_read_frame` names the library
  image each layer shows. It starts empty, so a frame imported before has
  its images named after its next import. Run `mix brando.gen.migrations`
  for it, then `mix brando.migrate`. See
  [Build from Figma](mcp.md#build-from-figma).
- **Configuring publishing apart from building and deploying.** Saving a
  static site's deployment settings, its SSH key and host keys, and the
  review of the target's files now take Configure on Builds & deployments
  (`brando.publishing.configure`); Build, Deploy and Schedule no longer give
  them. `brando_249` gives Configure to every group that has Build, Deploy or
  Schedule, so nobody loses what they could do. Until it has run, only
  superusers can change those settings. Run `mix brando.gen.migrations` for
  it, then `mix brando.migrate`. A site made from now on gives its Editor
  group View, Build and Deploy; an existing site's Editor group stays as it
  is: tick Build and Deploy for it under Users → Groups to let editors
  publish. See [Scopes and defaults](authorization.md#scopes-and-defaults).
  Without groups, configuring publishing is a superuser's: a site's Admin
  still builds, deploys and rolls back, but no longer changes the delivery
  setup or reads a build's log. The setup moved from Publishing to its own
  screen, Delivery setup (`/admin/config/publishing/setup`).
- **When a static site's content changed.** `brando_250` adds
  `ssg_content_changes` in `public`, when each environment's content last
  changed, and `ssg_builds.started_at`, when a build began. Both start
  empty: a build made before compares by when it was queued, and edits made
  before count through the environment's activity log. Run
  `mix brando.gen.migrations` for it, then `mix brando.migrate`.
- **The Publish button.** `brando_251` adds `ssg_builds.deploy_failed_at`
  in `public`, when a build's deploy was given up, so the navigation's
  Publish button can say that a deploy failed. Builds made before have none.
  Run `mix brando.gen.migrations` for it, then `mix brando.migrate`.
- **A database from elsewhere.** `brando_252` adds `crypto_marker` in
  `public`, the installation's encryption marker. It starts empty: the first
  start of a node that serves writes it, when everything in the database
  reads with the installation's secret. A database copied from another host
  then has its webhooks and notification routes paused at start, and one
  written with another secret is reported by `mix brando.doctor` and on the
  dashboard. See
  [Copying a database between environments](deployment.md#copying-a-database-between-environments).
  Run `mix brando.gen.migrations` for it, then `mix brando.migrate`.
- **Lazy videos.** `brando_254` clears every `preload = false` stored on
  videos, in `public` and every environment, so they render lazy, the new
  default (step 10). The old Edit video form stored it on every save, and
  nothing tells those apart from an editor's Off, so all go; blocks and
  gallery objects that leave Lazy load to the video turn lazy with it. Set
  Lazy load to Off again on a video that should stay eager. Run it once:
  `down` changes nothing, and an Off set after rolling it back is cleared
  again by a second `up`. Run `mix brando.gen.migrations` for it, then
  `mix brando.migrate`.
- **Lazy video refs.** `brando_255` clears every `preload = false` stored on
  video refs and on media refs' video templates, in modules and in blocks, in
  `public` and every environment. The module editor stored it on every save
  of a module with such a ref, and blocks made from the module copied it;
  nothing tells those apart from a chosen Off, so all go, and the ref's blocks
  leave Lazy load to the video. Set Lazy load to Off again on a ref that
  should stay eager. Autoplay, Loop, Muted and Controls keep what is stored.
  A module from release definitions whose file sets `preload: false` is lazy
  until the next release that changes the module applies the file's Off
  again; planning reads the cleared value as unchanged, so that release is an
  update, not a conflict. Run it once, as `brando_254`. Run
  `mix brando.gen.migrations` for it, then `mix brando.migrate`.
- **Reviewed environment switches.** Before confirming a switch from
  [a dynamic environment review](tenancy_and_environments.md#review-a-dynamic-environment),
  drain old `environment_operations` workers and old admin sessions and
  nodes that read the operation log. Older readers cannot load the new
  `stale_review` and `review_busy` cancellation reasons.
- **Markup in option labels.** A select, multi-select or radio shows its
  option labels as text, so a label written as HTML (a swatch, an icon) shows
  its tags. Pass such a label built in code as `Phoenix.HTML.raw(html)`, with
  any stored value in it escaped (`Phoenix.HTML.html_escape/1`); never wrap a
  stored value itself.

Then validate and commit the source migration:

```shell
mix format
mix compile --warnings-as-errors
mix test --warnings-as-errors
```

`mix format` runs LiveView 1.x's HEEx formatter, which rewrites `<%= expr %>`
in HEEx templates to `{expr}`; expect those changes in the same commit.
Before `mix test`, check the Repo `url:` in `config/runtime.exs`, which
`mix brando.migrate55` warns about: see
[Test and development databases](#test-and-development-databases).

### Admin assets

A 0.54 site's `assets/backend` is usually yarn, Vite 5 and Svelte 4, and the
source tasks leave it alone. Bring it to the current template, review the diff,
then install and build:

```shell
mix brando.gen.backend --upgrade
mix brando.assets.setup --backend-only
```

The first takes the template's package versions and Vite config, moves the
admin's CSS build to native EuropaCSS, and replaces the Dockerfile's
`assets_backend` stage with the template's pnpm stage, keeping the
application's own packages, CSS and other existing files. Its notices name
what it kept and why ([What the source tasks change](#mix-brando-gen-backend-upgrade)
has the details). Check that the frontend builds on the Node of the
`assets_frontend` stage.

The admin moves to pnpm 12: its `packageManager` becomes `pnpm@12.15.0`, and
pnpm's settings move from `package.json`'s `pnpm` field, which pnpm 11 stopped
reading, to `assets/backend/pnpm-workspace.yaml`, beside the template's
settings or the ones the application's own file already has. Most keep their
name (`overrides`, `packageExtensions`, `patchedDependencies` and the like);
`allowBuilds` moves as it is, `onlyBuiltDependencies` becomes `allowBuilds`
entries set to `true`, `neverBuiltDependencies` and `ignoredBuiltDependencies`
entries set to `false`, `updateConfig.ignoreDependencies` becomes
`update.ignoreDeps` and `auditConfig.ignoreGhsas` `audit.ignore`. A package
the field gives two build choices takes its `allowBuilds` entry, otherwise
`false`, and a notice names the choice dropped. Where both set the same entry,
the application's value replaces the template's in a file the task just
created, and an existing file's value stays. A notice names what moved, any
value the file kept instead, any `onlyBuiltDependencies`,
`neverBuiltDependencies` or `ignoredBuiltDependencies` the file still sets
(pnpm reads only `allowBuilds`) with the entries that replace it, and any
setting the task has no place for: that one stays in `package.json` for you to
move by hand. The Dockerfile's `assets_backend` stage copies the file before
`pnpm install`.

The pnpm on your PATH must be 10.5 or later: it then runs the pnpm 12 that
`packageManager` names, while an older one cannot read that
`pnpm-workspace.yaml`. `mix brando.assets.setup` checks this before it changes
anything; `npm install --global pnpm@12.15.0` brings an older one up to date.

`assets/frontend` keeps the pnpm its `packageManager` names; pnpm 12 runs that
version for it. To move the site to pnpm 12 as well, set its `packageManager`
to `pnpm@12.15.0`, move its `pnpm` field to `assets/frontend/pnpm-workspace.yaml`
as above (Brando's site template allows no build scripts and declines
`core-js`'s with `core-js: false`), copy that file in the Dockerfile's
`assets_frontend` stage with `package.json` and `pnpm-lock.yaml`, install
`pnpm@12.15.0` there, and run `pnpm install` to update the lockfile.

`--backend-only` leaves `assets/frontend` alone, for a frontend that still uses
yarn or its own build; without it the task installs and builds both with pnpm.
Commit the `assets/backend/pnpm-lock.yaml` it writes: the Docker build installs
from it.

The site's own lock files decide which Vite and Terser build it. Brando's
templates ask for Vite 8.3.8 and Terser 5.51.4, or newer. Bring both folders
there, build, and commit the lock files:

```shell
cd assets/backend && pnpm update vite@^8.3.8 && pnpm build
cd ../frontend && pnpm update vite@^8.3.8 terser@^5.51.4 && pnpm build
```

A frontend on Vite 6 or 7 can stay on it: `pnpm update vite` takes the newest
release of that major.

When the first task's notice says `assets/backend/pnpm-lock.yaml` holds more
than one version of a CodeMirror package, dedupe the lockfile after the install,
build the admin again and commit the lockfile. With two copies of
`@codemirror/language` the code editor shows code unhighlighted; one version
meets every CodeMirror package's range, so no override is needed:

```shell
cd assets/backend && pnpm dedupe && pnpm build
```

Port the application's own admin CSS as [Native EuropaCSS](#native-europacss)
describes; the task lists the `@row` and `@container;` it finds. Check it:

```shell
cd assets/backend
pnpm exec europa migrate css/app.css --from 1.0.0-beta.6 --config europa.json5 --check
```

`mix brando.doctor` reports admin assets from an older BrandoJS, or not on the
native EuropaCSS packages at the versions Brando's template pins, with the fix
for where the admin takes BrandoJS from ([BrandoJS](#brandojs)).

The site's own frontend keeps building on the legacy EuropaCSS PostCSS plugin;
moving it is optional ([Site frontend](#site-frontend)).

### Vite dev servers in development

A site installed before 0.55 has no Vite watchers, and no source task adds
them, because the endpoint config is the application's own. `mix phx.server`
then serves pages whose assets never load: the page shows that the admin's or
the site's assets failed to load from `http://localhost:3333` or
`http://localhost:3000`, and with another site's Vite on port 3333 the admin
loads that site's admin. Add the watchers to the endpoint in `config/dev.exs`:

```elixir
config :my_app, MyAppWeb.Endpoint,
  watchers: [
    vite_admin: {Brando.Vite, :watch, [Path.expand("../assets/backend", __DIR__)]},
    vite_site: {Brando.Vite, :watch, [Path.expand("../assets/frontend", __DIR__)]}
  ]
```

`Brando.Vite.watch/1` runs each directory's own Vite from `node_modules`, so
install both directories first; it works for a frontend that still installs
with yarn, and it stops Vite when Phoenix stops. It runs the first `node` on
the `PATH` that `mix phx.server` was started with: a Node pinned in
`.mise.toml` applies only when mise is active in that shell. Leave out
`vite_site` for a frontend without Vite.

To keep running `pnpm dev` in each directory by hand instead, leave the
watchers out. Stop those servers before adding the watchers:
`mix brando.gen.backend --upgrade` writes `server.strictPort` into the admin's
`vite.config.js`, so a Vite started by hand holds the port and the watcher's
Vite logs that the port is taken. The site's own `vite.config.js` keeps what it
had; add `strictPort: true` beside its `port` for the same behaviour. [Vite dev
servers](installation.md#vite-dev-servers) covers failed starts and running
two sites at once.

## 3. Generate and review database migrations

Without named environments, `mix brando.upgrade.database` runs this section and
section 4. Each run works out where the database stands, runs the next steps
below, and stops where they have you review something; it writes the Blueprint
migrations with `--reconcile`. Run it again after each stop until it says the
database phase is done; `--dry-run` shows the plan. With named environments,
run the steps by hand.

An application on a 0.55 development build starts here, after rerunning
`mix brando.migrate55`, to pick up the migrations added since it last upgraded.

1. **Copy Brando's missing migrations**, and commit them with the upgrade:

   ```shell
   mix brando.gen.migrations
   # In a script, or anywhere without a terminal:
   mix brando.gen.migrations --yes
   ```

   With no input to read (a CI job, `ssh` without a terminal, stdin from
   `/dev/null`) and no `--yes`, it stops with "No input detected when asking
   for confirmation". `--yes` accepts the files without showing them: review
   the result with `git diff`.

   There are no `brando_206` or `brando_208` migrations: both numbers were
   never used. `mix brando.migrations.check`, run against the database you
   will migrate, lists copies made earlier that have not run yet and differ
   from Brando's templates, then those that have run and differ;
   `mix brando.gen.migrations --refresh` rewrites every copy that differs, run
   or not (see [Final deployment gate](#6-final-deployment-gate)).

2. **Fabric deployments: give the application's role the Oban enum.**
   `brando_153` (Oban v14) fails with `must be owner of type oban_job_state`
   when the type belongs to another role, as with the bundled `fabfile.py`.
   Update the `fabfile.py`'s `grant_db` task to Brando's and run
   `fab <env> grant_db` before migrating, or run this once as a superuser:

   ```sql
   ALTER TYPE public.oban_job_state OWNER TO <your_app_db_user>;
   ```

3. **Run Brando's migrations** on the rehearsal copy, then, with Villain
   content, check the conversion:

   ```shell
   mix brando.migrate
   mix brando.check.legacy_conversion
   ```

   The check compares every entry's Villain JSON with the blocks made of it
   and exits with status 1 while anything is missing. When it reports images
   lost in the conversion, run `mix brando.repair.legacy_media --dry-run`,
   then without `--dry-run`, while the Villain columns are still there (see
   [Legacy snapshots](#legacy-snapshots)).

4. **Generate the Blueprint migrations.** They add the columns 0.55's
   `trait :meta`, `trait :creator` and `trait :scheduled_publishing` bring to
   application tables, and anything else a Blueprint changed. Handle each
   Blueprint according to its history:

   - With valid generated migrations and snapshots, run
     `mix brando.gen.blueprint_migration --all` and review the diffs, or plan
     one with `mix brando.gen.blueprint_migration MyApp.Domain.Schema`. `--all`
     also proposes a create-table migration for every Blueprint without a
     snapshot, so rebaseline existing tables first (next point).
   - For an existing table with no generated Blueprint snapshot, do not apply
     the create-table migration that a first normal run would propose.
     Independently verify the live table, columns, indexes, and foreign keys
     against the current Blueprint, then establish the known-good baseline with
     `--rebaseline`.
   - With snapshots older than the blocks conversion (a 0.53 site), generate
     with `mix brando.gen.blueprint_migration --all --reconcile` against the
     migrated copy of production. It fits each migration to the database and
     keeps the Villain columns. With named environments `--reconcile` is
     refused: edit the migrations by hand. [Legacy snapshots](#legacy-snapshots)
     covers both.
   - For a genuinely new table, use the normal generator output.
   - For a table, root primary-key, physical primary-key source, or existing
     column-level primary-key change, write and test a hand-written Ecto
     migration, then rebaseline. The generator refuses to infer these
     operations.

   A migration that adds the Creator trait's `edited_at` to an existing table
   backfills it from `updated_at`. A trait removed from a Blueprint without a migration (Translatable,
   for example) surfaces as a proposal to drop its columns, indexes and tables:
   `language`, its index, `*_alternates`. That is correct but destructive.
   Decide whether the data can go before accepting it, or put the trait back
   for now; `--reconcile` keeps the ones that hold data. See
   [Blueprint migrations](blueprint_migrations.md) for renames, physical Ecto
   sources, relation corrections, type/default conversions, custom paths, and
   fail-closed history recovery.

5. **Review before touching a shared database:**

   1. Read every generated `up/0` and `down/0`.
   2. Resolve data prerequisites such as duplicate unique values and null
      backfills.
   3. Run all migrations forward, backward, and forward again on a disposable
      database.
   4. Commit each Blueprint, Ecto migration, and snapshot together.

6. **Run them:**

   ```shell
   mix brando.migrate
   # With named environments, after public migrations:
   mix brando.migrate --tenants
   ```

   `mix brando.migrate` runs the public migrations. Brando's own migrations
   that work "in every environment" (their notes in the CHANGELOG say so)
   change `public` and every environment schema in that run. `--tenants` then
   runs the tenant migrations in each environment, including the Blueprint
   migrations of content stored there; tenant discovery needs the public
   migrations first. `mix ecto.migrate` runs the same public migrations as
   `mix brando.migrate`, and neither runs the tenant ones.

   On the server, public migrations run before the new release starts. With
   tenancy a release reads `public.sites` and `public.environments` at boot,
   and one deployed before a migration that changes them stops with
   `undefined_column` until it has run. From the new release, before starting
   it:

   ```shell
   bin/my_app eval "MyApp.ReleaseTasks.migrate()"
   # With named environments:
   bin/my_app eval "MyApp.ReleaseTasks.migrate_tenants()"
   ```

   With Florist, deploy with `florist prod release:deploy --migrate`, which
   migrates from the new release after starting it: on a single deployment
   the site is down from the restart until the migration has run, and with
   blue/green the migration runs before the new environment's health check
   while the old one keeps serving.
   [Running migrations](deployment.md#running-migrations) has what each
   layout does.

   Restoring an environment archive taken before such a migration runs the
   migration on the restore. The restore is refused, with nothing restored,
   when the archive cannot be brought up to date or when the application
   changed its copy of the migration (an unchanged copy of an earlier Brando
   version is fine).

## 4. Repair derived data

`mix brando.upgrade.database` runs this section after the migrations, once you
answer yes to "Resave every entry, sync identifiers and rebuild the search
index". Publish the fragments first.

The tasks here run against the database they change, from a checkout. On a
server, a release has no Mix: `mix brando.entries.resave` runs there as
`bin/my_app rpc "Brando.Content.Resave.run()"` (or
`bin/my_app rpc "MyApp.ReleaseTasks.resave_entries()"` with a `ReleaseTasks`
that has it),
`mix brando.identifiers.sync` is Sync identifiers under Configuration →
Utilities (in each environment, with tenancy) and `mix brando.doctor` is the
System check there; the other tasks in this section have no release form, so run them from a checkout against the
server's database, or against a copy you then restore to the server
([Data tasks in a release](deployment.md#data-tasks-in-a-release)).

1. **Publish the fragments the site shows.** Public pages render only
   published fragments: a draft, pending or disabled `partials/footer` renders
   empty. An entry that embeds a fragment through `{% fragment %}` or a block
   template stores it as rendered at its save, so it shows a fragment
   published later only on its next save. To list unpublished fragments, run
   this in `iex -S mix` against each environment's database (in a release,
   `bin/<app> remote`):

   ```elixir
   import Ecto.Query

   unpublished = fn prefix ->
     Brando.Repo.all(
       from(f in Brando.Pages.Fragment,
         where: (f.status != :published or is_nil(f.status)) and is_nil(f.deleted_at),
         select: {f.parent_key, f.key, f.language, f.status}
       ),
       prefix: prefix
     )
   end

   # Without named environments:
   unpublished.(nil)

   # With named environments, once for each environment schema:
   for site <- Brando.Tenant.Registry.list_sites(), environment <- site.environments,
       do: {site.key, environment.key, unpublished.(Brando.Tenant.prefix(site, environment))}
   ```

   `get_fragments/1` with `status: :published` can keep or drop the option.

   The same goes for an entry a module template loads with `get_entry` (a
   card for a linked project, say): the resave renders it only while it is
   published, so publish the linked entries the site should keep showing.

2. **Rebuild persisted block rendering and identifiers**, and record which
   images already match their config:

   ```shell
   mix brando.entries.resave
   mix brando.identifiers.sync
   mix brando.images.adopt --dry-run
   mix brando.images.adopt
   ```

   They mutate application data and `mix ecto.rollback` does not reverse them:
   run them against staging first and inspect counts and representative
   entries. All accept `--yes`, for a script.

   An entry in which a block template fails keeps the HTML it had, and the
   resave names it, its blocks and their errors at the end. Fix each template
   it names, then run the resave again
   ([Villain parser](villain_parser.md#when-a-block-template-fails)).

   In a release, the resave is `bin/my_app rpc "Brando.Content.Resave.run()"`,
   which also empties the running node's query cache when done (what it
   reloads is under
   [Data tasks in a release](deployment.md#data-tasks-in-a-release)), and the
   identifiers sync is Sync
   identifiers under Configuration → Utilities; `images.adopt` has no release
   form.

   `mix brando.images.adopt` records the config of each image whose files
   already match it, so Utilities → Recreate changed images recreates only the
   ones that differ. It reads the image files, so run it where the media is (a
   copy of the server's `media` folder in a rehearsal checkout). In a checkout
   without the production media every image differs, and `mix brando.doctor`
   and Utilities recommend recreating them all: decide from
   `mix brando.images.adopt --dry-run --verbose` with the real media instead
   ([Media](media.md#images-made-before-fingerprints)).

   A project that sets `default_config` under `Brando.Images` in
   `config/runtime.exs` now gets it on every field with `cfg: :default` or a
   partial `cfg:`, as Brando merges it when a field is read. Before adopting,
   run `mix brando.doctor`, and for each field Image srcset sizes lists, add
   the size to `default_config` or to the field's own `sizes`. Then
   Configuration → Utilities → Recreate changed images recreates the images
   of fields whose sizes or formats changed (Image configs counts them).

3. **Restart the server**, or use Configuration → Utilities → Clear caches in
   its admin (with Florist, `florist prod cache:clear`). The tasks write to the
   database, and a server that ran meanwhile keeps serving the pages it cached
   before (pages are cached without expiry). A site with static delivery keeps
   serving its published build until it is built and deployed again.

4. **Fix templates that print image texts raw.** Image alt text, title and
   credits are translated maps, and a template that prints them without the
   `i18n` filter (`{{ entry.cover.alt | i18n }}`) shows the raw map. Module,
   container and menu templates live in the database, so the source tasks
   cannot see them; list the ones to fix with:

   ```shell
   mix brando.check.image_texts
   ```

   It has no release form: run it from a checkout against the server's
   database.

5. **Rebuild the admin search index** once in each environment, from
   Configuration → Utilities → Search index. `brando_212` creates the table
   empty. `mix brando.upgrade.database` rebuilds it for you.

6. **Oban, in an application that sets `config :brando, Oban` itself.**
   Brando lays it over its own queues and cron jobs
   ([Background jobs](deployment.md#background-jobs)), where it used to take
   it in place of them. From the first deploy, such an application runs
   every queue and nightly job of Brando's, those it had left out included.
   Several of those jobs delete: the purgers of soft-deleted entries,
   revisions, drafts, activity, form submissions, 404 log rows and webhook
   deliveries, and the clean-up of abandoned uploads and of media no
   environment uses. A site that ran without them holds rows they delete on
   their first night. Jobs queued for the `webhooks`, `notifications` or
   `content_events` queue while the site ran none are sent once it does.
   Before the first deploy:

   - Look at the jobs waiting in Brando's queues: `mix brando.doctor` lists,
     under Oban queues, those waiting for more than an hour.
   - Delete the copy of Brando's list from the application's
     `config :brando, Oban`, and keep its own queues and jobs, and an entry
     that moves one of Brando's jobs to another hour. A copy left in runs as
     before, with no queue or job twice.
   - To keep the application's configuration as all there is, set
     `config :brando, :oban_defaults, false` before that deploy, since a purge
     job Brando's cron has queued still runs once the line is added. The
     configuration then needs every queue and job of Brando's the site
     wants, from Brando's default (`Brando.Supervisor`), here with the
     application's own queues and jobs added:

   ```elixir
   config :brando, :oban_defaults, false

   config :brando, Oban,
     queues: [
       # …the application's queues
       default: [limit: 1],
       environment_operations: [limit: 1],
       ssg_builds: [limit: 1],
       image_processing: [limit: 1],
       upload_reaping: [limit: 1],
       content_events: [limit: 1],
       webhooks: [limit: 5],
       notifications: [limit: 2],
       search_index: [limit: 2],
       site_usage: [limit: 1]
     ],
     cron: [
       crontab: [
         # …the application's jobs
         {"0 2 * * *", Brando.Worker.SitemapGenerator},
         {"0 3 * * *", Brando.Worker.SoftDeletePurger},
         {"0 4 * * *", Brando.Worker.RevisionPurger},
         {"15 4 * * *", Brando.Worker.DraftPurger},
         {"20 4 * * *", Brando.Worker.ActivityPurger},
         {"30 4 * * *", Brando.Worker.VideoUploadReaper},
         {"45 4 * * *", Brando.Worker.UploadIntentReaper},
         {"0 5 * * *", Brando.Worker.MediaOrphanCleanup},
         {"15 5 * * *", Brando.Worker.FormSubmissionPurger},
         {"25 5 * * *", Brando.Worker.NotFoundPurger},
         {"35 5 * * *", Brando.Worker.WebhookDeliveryPurger},
         {"45 5 * * *", Brando.Worker.SiteUsage, args: %{"all" => true}},
         {"*/10 * * * *", Brando.Worker.ScheduledPublishingSweep}
       ],
       timezone: "Etc/UTC"
     ]
   ```

   `Brando.Worker.SiteUsage` and its `site_usage` queue measure each site's
   storage with `tenancy_mode: :multi`; Brando's default configuration has
   them in `:multi` only, and an application adds them only there. The System
   check names them when they are missing in `:multi`
   ([Usage per site](tenancy_and_environments.md#usage-per-site)).

7. **With group authorization, grant the Notifications permission**
   (`brando.notifications.manage`) to the groups that should manage
   notification routes; no existing group has it. See
   [Notifications](notifications.md).

8. **Fix stored colours that are not colours.** Colour fields accept only
   colours: hex, a CSS colour keyword, or colour functions such as `rgb()`
   and `var(--name)`. Palette keys, namespaces and colour keys accept only
   letters, digits, `-` and `_`. `mix brando.doctor` lists, under Stored
   colours, what was stored before: module var defaults, colour vars in blocks
   and entries, palette colours, `:color` fields, and palette names. Until
   they are fixed, the site leaves those palette colours out, a new block
   starts such a module default empty, a restored revision brings such a
   colour back empty, a palette with such a colour key does not save, and an
   edit that changes a colour must make it one. Pick each colour again in the
   admin, rename each listed palette name, and update any CSS of your own that
   names a renamed palette's `b-section` or custom properties.
9. **Rename fragment keys that are not identifiers.** A fragment's parent key
   and key hold letters, digits, `_`, `-`, `.`, `/`, spaces and parentheses,
   and can't start or end with a space. A stored key that doesn't fit keeps rendering,
   saving and copying, printed escaped, but a change to it must fit. To list
   them, run this in `public` and every environment schema:

   ```sql
   SELECT id, parent_key, key FROM pages_fragments
   WHERE deleted_at IS NULL
     AND (parent_key !~ '^[[:alnum:]_./()-]([[:alnum:]_./ ()-]*[[:alnum:]_./()-])?$'
       OR key !~ '^[[:alnum:]_./()-]([[:alnum:]_./ ()-]*[[:alnum:]_./()-])?$');
   ```

   A key listed only for its non-ASCII letters may still fit: the query depends
   on the database's locale. Rename the others in the admin, along with the
   templates that look them up. A revision from before the rename holds the old
   key, so restoring it, or publishing it on a schedule, is refused (the
   scheduled job is cancelled and Activity says why): schedule a newer revision
   instead. A content transfer that creates a fragment from such a key is
   refused too; change the key in the transfer's preview.
10. **Optional: point the links in synchronized translations' rich text at
    their language.** A synchronized translation's links to entries in rich
    text now follow its language, as its block links do (see
    [Synchronized translations](i18n.md#synchronized-translations)). For
    translations made before, run `mix brando.translations.resync` (in a
    release, `bin/my_app rpc "Brando.Translations.queue_syncs()"`), once,
    with the server running: it queues the sync of every synchronized
    translation, in every environment, and each gets a pending version with
    those links pointed at its language, listed in its work list until it is
    next saved. It writes no entry. A pending version an editor has open is
    replaced, as a save of its source replaces it, so run it when no one is
    translating.

`mix brando.doctor` reports migrations that have not run, in `public` and in
each environment, and Oban queues that are missing. Under Module entry paths it
lists module code that still reads a multi module's entries the 0.53 way
(`{{ link.data.vars.url }}` in `{% for link in entries %}`), which `brando_219`
could not rewrite: each entry is a block, so change `.data.vars.` to `.vars.`
and `.data.refs.` to `.refs.`, then run `mix brando.entries.resave`.

### Rows left by deleted sites and forms

Sites, environments and forms deleted before 0.55 left rows behind: form
submissions hold visitors' personal data, and a later site with the same keys
or a new form with the same key reads them. Brando does not delete them on its
own, because it cannot be undone. Take a backup, then read what there is in
`iex -S mix` (in a release, `bin/<app> remote`):

```elixir
Brando.Worker.OrphanedRowsPurge.report()
```

`:environments` lists scopes that match no registered environment and no schema,
with their rows per table. A scope is found by the tenant prefix stored in form
submissions, unsaved work on entries or guidance versions. Assistant conversations,
proposals and receipts store a digest instead, which includes the database's host and
port, so the rows of a deleted site with no trace in those tables stay, and so do
rows written before the database moved. To delete those listed:

```elixir
Brando.Worker.OrphanedRowsPurge.purge_deleted_environments()
```

`:forms` lists keys with submissions and no form in an active environment.
Copying an environment over another keeps its submissions, so a key here may be
one the next copy brings back. Name those you know are gone, with the scope the
report shows, or `nil` for a site without tenancy:

```elixir
Brando.Worker.OrphanedRowsPurge.purge_form_submissions("tenant_acme_production", ["old-contact"])
```

A key with a form in that environment is skipped, and so is a row of a form since
renamed, so this never reaches a live form's submissions. A job whose scope no
registered environment has is cancelled, and so is one naming a scope on a site
without tenancy. That also means rows left under a key that a form uses again,
or under a site key that a new site uses again, are not found: they look like
that form's or site's own. Rows older than the environment's `inserted_at` are
the sign of a reused site key; delete those by hand after reading them.

## 5. Reconcile Gettext catalogs

`mix brando.migrate55` has already completed incomplete `Plural-Forms` headers
in existing catalogs, and copied the translations of each Blueprint's 0.53
domains into the one it uses now. 0.53 translated a Blueprint's strings into
`<domain>_<schema>_naming`, `_forms` and `_listings`; since 0.54 they are all
extracted to `<domain>_<schema>`, so `menu_menuitem_naming.po` and
`menu_menuitem_listings.po` became `menu_menuitem.po`. It also copied the
`default` domain's translations of the labels `mix brando.migrate54` moved from
`gettext/1` to `t/1`. The merge keeps a translation only when the new domain's
`.po` already has it, so run the task before extracting. It reports messages
the old domains translated differently.

Then run:

```shell
mix brando.gettext.reconcile --dry-run
mix brando.gettext.reconcile
```

It extracts the messages, merges each Gettext backend's existing locales (and
only those, with the `Plural-Forms` header the locale's catalogs use), fills an
empty single-line translation from the same `msgid` in a sibling catalog, and
deletes the old `_naming`/`_forms`/`_listings` catalogs the merge leaves
empty. It then lists, per Blueprint domain and locale, the translations
carried over and the ones dropped because their `msgid` is no longer in the
source; on a 0.53 site these are mostly the old generator's action labels
("Edit vacancy", "Are you sure?"). Review the catalog diff before committing.
It does not guess multiline, plural, or contextual translations; reconcile
those by hand.

[Gettext by hand](#gettext-by-hand) has the same steps without the task.

## 6. Final deployment gate

First rewrite the copies of Brando's migrations that differ from the current
templates, and commit them. The database you migrated has run them and is not
affected, but a database migrated from scratch runs them again: the clean
database reset below, a new server, a CI run. An old copy can stop it with
`relation "…" does not exist` (see
[Test and development databases](#test-and-development-databases)).
`mix brando.doctor` warns about these copies under Migrations, and
`mix brando.migrations.check` lists them. Review the diff, since a copy may
have been edited on purpose:

```shell
mix brando.gen.migrations --refresh
```

Then, before deploying, run the application unit suite and its full serial E2E suite,
including a clean database reset. Verify at least forms, listings, uploads,
LivePreview, block rendering, identifier-backed selections, rollback, and a
second forward migration. If the application has no meaningful tests, the
public-page comparison below is the gate.

Open an entry of every Blueprint in the admin: on one 0.53 site, two of the
four crashes showed only there. Restart the server after any CLI repair task
(`mix brando.entries.resave`, `mix brando.identifiers.sync`, a repair of your
own) first, since it keeps serving the pages it cached.

Compare the public pages before and after the upgrade with
`mix brando.upgrade.snapshot`, against the old site started in
[Keep the old site running](#keep-the-old-site-running) (on port 4000, say).
In the upgraded application, once its database is migrated:

```shell
mix brando.upgrade.snapshot urls --output urls.txt --base-url http://localhost:4000
mix brando.upgrade.snapshot capture tmp/before --base-url http://localhost:4000 --urls urls.txt
# start the upgraded site on another port
mix brando.upgrade.snapshot capture tmp/after --base-url http://localhost:4001 --urls urls.txt
mix brando.upgrade.snapshot diff tmp/before tmp/after
```

`urls` picks, for each Blueprint other than pages, the entry with the most
blocks in each language. With `--base-url` it asks the old site for each
entry URL, leaves out those it answers with 404 (a language whose routes are
switched off, for instance) and tries the next-heaviest entry instead. Add
entries you know are unusual to the list by hand.

It reports status, visible text, `<head>` tags and element structure
separately, so a moved `data-src` or a reordered list shows even when the
text is the same. Then open a page with a video in a browser: a site's own
video script may read markup 0.55 changed (see the CHANGELOG's Breaking
notes).

If the tasks ran with an earlier Brando revision, also go through
[Check what the tasks may have missed](#check-what-the-tasks-may-have-missed).

If the upgrade must be abandoned, restore both the pre-upgrade application
release and database backup. Code rollback plus `mix ecto.rollback` does not
undo entry resaves, identifier synchronization, or manual Gettext changes.

## Reference

The sections below hold detail the main path links to: situational steps,
by-hand alternatives to the tasks, and what the tasks write.

### Dependencies by hand

`scripts/prepare_055_deps.exs` applies the constraints below to the packages
the application declares, bumps `ex_chimp` to 0.2, makes `lazy_html` a
dependency for every environment (dropping its `only: :test`, or adding
`{:lazy_html, "~> 0.1.13"}`), removes `timex` once `lib/` no longer calls it,
adds Igniter, sets
`elixir: "~> 1.18"` and `listeners: [Phoenix.CodeReloader]` in `project/0`,
and points the Brando dependency at the checkout or commit:

```elixir
# mix.exs
{:brando, path: "/absolute/path/to/brando"},
# or
{:brando, github: "brandocms/brando", ref: "<commit sha>"},
```

By hand, change every one of these the application declares before fetching
(the versions are Brando's own, from its `mix.exs`):

```elixir
# mix.exs
{:phoenix, "~> 1.8.18"},
{:phoenix_live_view, "~> 1.2.18"},
{:phoenix_html, "~> 4.4"},
{:ecto, "~> 3.14"},
{:ecto_sql, "~> 3.14"},
{:postgrex, "~> 0.20"},
{:gettext, "~> 1.0"},
{:lazy_html, "~> 0.1.13"},
{:swoosh, "~> 1.17"},
{:igniter, "~> 0.8", only: [:dev, :test]},
```

Brando pins `phoenix` 1.8.18 and `phoenix_live_view` 1.2.18 exactly. If the
application also declares `sentry` (`~> 14.0`), `oban` (`~> 2.23`), `cachex`
(`~> 4.0`), `image`, `req` or another of Brando's dependencies, compare it with
Brando's `mix.exs` as well. In particular:

- Gettext 1.0 is required; `~> 0.26` does not resolve.
- Remove `timex`. No Timex release accepts Gettext 1.0 (3.7.13 requires
  `~> 0.26`), and Brando's installer added it to sites until 2021. Replace its
  calls with `Date`, `DateTime` and `Calendar`; Brando makes the `tz`
  package Elixir's time zone database at boot.
- Brando parses HTML with `lazy_html` at runtime, an optional dependency the
  application declares for every environment: add `{:lazy_html, "~> 0.1.13"}`,
  or drop `only: :test` from the line the Phoenix generator writes. Without it
  the application stops at boot with a message naming that line.
- Brando no longer brings in Floki. An application that calls Floki itself
  (in `lib/`, or in its tests) declares it: `{:floki, "~> 0.38"}`, with
  `only: :test` when only its tests use it.
- Igniter is an optional Brando dependency the source tasks are built on.
- AI (AI actions on fields, alt text and meta description drafts, the
  content assistant) is new in 0.55 and needs the optional
  `{:req_llm, "~> 1.29"}` dependency, which Brando does not bring in. Add it
  to use AI; without it Brando runs with AI unavailable. See
  [Content assistant](content_assistant.md#configure-a-model).
  A 0.53 or 0.54 site has no AI config yet, so nothing here adds it. A site
  already on a 0.55 development build that configured AI gets it from
  `mix igniter.upgrade brando` when its version moves on (to a 0.55
  prerelease, say), as long as `mix.exs` has no `req_llm`. One that follows a
  Git branch, whose version does not change, gets no upgrade step: it adds
  the line itself, as the boot log and `mix brando.doctor` say.
- Sentry 14 removes the `:enable_logs` and `:enable_metrics` options. A
  `config :sentry` that sets `enable_logs: true` instead sets the level to
  send in its `:logs` block (`logs: [level: :info]`); without a `:level`,
  crashes are still reported but structured logs are not. Metrics are always
  sent; drop them in a `:before_send_metric` callback to stop them. See
  Sentry's [13.x to 14.x upgrade guide](https://hexdocs.pm/sentry/upgrade-14.x.html).
- Brando depends on `ex_aws` 2.7, which accepts only hackney 4 whenever
  anything else brings hackney in. Packages still on HTTPoison or hackney 1.x,
  such as `ex_chimp` 0.1, fail with `version solving failed`. Bump `ex_chimp`
  to `{:ex_chimp, "~> 0.2.0"}`, which uses Req with the same API. Upgrade
  other such packages to a release on hackney 4 or Req, or move those calls to
  Req, which Brando already depends on.

The old lock holds packages at versions the new Brando cannot use (`swoosh`
1.14, or `elixir_make` 0.6, which `vix` and `image` cannot use), hence
`mix deps.unlock --all` before `mix deps.get`.

Brando's CI runs its tests on Elixir 1.20 and OTP 28, and compiles Brando and
its tests on Elixir 1.18 and OTP 27, the oldest it supports. Brando's own
`.mise.toml` pins the versions it is developed on. The template
Dockerfile's `node:24` stages build the admin, and
[The Docker build](deployment.md#the-docker-build) has the Elixir and OTP of
each fehn 4.2 variant.

### Working against a Brando checkout

[Installing from a Brando checkout](installation.md#installing-from-a-brando-checkout) describes working against a `path:` checkout.
After editing it, run `mix deps.compile brando` and restart the server:
`mix brando.migrate55` takes `:brando` out of the endpoint's `reloadable_apps`,
so the code reloader does not pick up Brando's changes.

### BrandoJS

The admin's JavaScript, BrandoJS, comes from npm at Brando's version once
Brando is released, and from the same Brando source through Yalc for a
development version or while working on Brando. Keep the Elixir and
JavaScript sides on the same Brando revision.

With a Yalc copy, `mix brando.assets.setup --backend-only` publishes the
dependency's `assets` directory to a store under `_build` and updates
`assets/backend/.yalc`. By hand, the steps are `npx yalc publish` in Brando's
`assets`, then `npx yalc update @brandocms/brandojs` and `pnpm install` in the
application's `assets/backend`, and a restart of its Vite after deleting
`assets/backend/node_modules/.vite`: Vite's dependency cache does not notice a
new BrandoJS, and the setup deletes it for you. Do not use
`yalc push`: it rewrites every project registered with Yalc on the machine.

While working on Brando with the application taking it from a path
(`{:brando, path: …}`), `npx yalc publish` in its `assets` is enough: the
admin's Vite dev server, started by the `Brando.Vite` watcher, watches
`~/.yalc` (or `YALC_STORE_FOLDER`) and pulls its newest publish when it was
made after the admin last pulled BrandoJS (when Yalc copied it into
`assets/backend/.yalc`). For Brando from GitHub or Hex, or a `pnpm dev` started
by hand, export `BRANDO_YALC_FOLLOW=1` for it to follow. An older publish there, such as one
from another checkout before `mix brando.assets.setup` installed the
dependency's copy, is left alone with a warning at startup; publish again to
pull it.

`mix brando.gen.backend --upgrade` keeps where the admin takes BrandoJS from:
an npm version moves to Brando's, and a Yalc copy or linked checkout stays.
When Brando is a release and the admin still uses a Yalc copy, a notice
suggests `mix brando.assets.setup --npm`, which pins the npm release and
removes the copy. The Docker image installs BrandoJS from npm, or ships the
local `assets/backend/.yalc` when the admin uses one, so rerun the setup after
updating BrandoJS.

`mix brando.doctor` suggests the fix for each source: `mix brando.assets.setup
--npm` for npm (`--local` while Brando is a `-dev` version, which has no npm
release), `npx yalc update` and `pnpm install` for a Yalc copy. On a yarn-era
`assets/backend` that is not enough: run `mix brando.gen.backend --upgrade`
first, then `mix brando.assets.setup --backend-only`. Its Admin CSS compiler
check warns while `assets/backend` is not on the native EuropaCSS packages at
the versions Brando's template pins (the legacy `@brandocms/europacss`, a Yalc
copy, other versions, or an install older than `package.json`), and
`mix brando.migrate55` names the same in its notice.

### Legacy snapshots

A snapshot written before Brando's blocks conversion describes a table the
Brando migration chain has changed since. Diffed against it, the generator
proposes storage that already exists (`create table(:projects_blocks)`,
`rendered_blocks`) and drops the legacy Villain columns (`data`, `html`,
`*_data`). It warns when a planned table or column already exists in the
database or a planned drop looks like a Villain column. `mix brando.migrate55`
prints the order below when it sees `brando_102` or older as the newest copied
migration, or a snapshot with a Villain field:

1. `mix brando.gen.migrations`
2. `mix brando.migrate` (Brando's own migrations, the blocks conversion among
   them)
3. `mix brando.check.legacy_conversion`
4. `mix brando.gen.blueprint_migration --all --reconcile`, against a migrated
   copy of production
5. Review, with a rollback and forward
6. `mix brando.migrate` again

`mix brando.check.legacy_conversion` compares, for every entry, the Villain
JSON with the blocks the upgrade migrations made of it (blocks at each level,
vars and their values, refs, table rows, fragments) and names what is missing,
such as `pages #12 › block 3 (module "Values") › vars: heading missing`. Run it
straight after `mix brando.migrate`; it exits with status 1 while anything is
missing. Its documentation lists what it leaves out, such as rendered HTML,
which the public-page comparison in section 6 covers.

It also checks that media refs kept their media: a picture whose Villain data
had a `path` has an image, a gallery has as many images as Villain listed, a
video has a video. A `brando_133` copied before Brando fixed it linked a
picture to an image by `path` only, and left it empty when the image had no row
(deleted, or in the trash); galleries lost such images too. The check reports
those as `ref pic: legacy image images/site/posts/1n60vo3o9p06.jpg has no image
now (lost in the conversion, or removed by an editor since)`. Repair them soon
after the upgrade, while the Villain columns are there:

```shell
mix brando.repair.legacy_media --dry-run
mix brando.repair.legacy_media
```

It links the image the Villain data names, or makes its row from that data,
and adds missing gallery images in their places. It writes only where it can
tell the media was lost in the conversion: it skips, with the reason, an entry
whose blocks no longer line up with Villain's, an entry, block or gallery
edited since the conversion, and, once the conversion is more than 30 days
old, any image it would have to make, as emptying the trash leaves no trace of
what an editor deleted. Run the check again afterwards; what it skipped is for
an editor. A site that has resaved its entries since resaves them again.

`--reconcile` reads the database: it guards what exists with
`*_if_not_exists`, turns the `create table` of an existing table into an
`alter`, or records only a baseline when the table already matches, leaves out
existing `references(...)` columns, keeps every Villain column, every column
or table that holds data (with a comment giving the count) and anything the
Blueprint's generated migrations did not create (dropping the `NOT NULL` of a
kept column the schema no longer writes), and keeps pre-existing storage out of
`down/0`. Run it against the production database or a current copy: the data
it reads decides what is kept, and each migration names that database in its
first comment. It prints what it did per file; see
[Reconciling with an existing database](blueprint_migrations.md#reconciling-with-an-existing-database).
Still by hand: step 1 below for types, defaults and nullability
(`--reconcile` compares names only), step 7, a foreign key missing from an
existing column (a comment in the migration names it), and whether to drop the
columns and tables kept for their data, later, in a migration of your own.

With named environments `--reconcile` is refused, so edit each generated
migration by hand:

1. Compare `\d table` in a migrated copy of production with every generated
   operation.
2. For a table or index that already exists, use `create_if_not_exists`, and
   `add_if_not_exists` for an existing column.
3. Rewrite a `create table(...)` of a table that already exists (one that
   predates Blueprint snapshots, so the generator saw no history) as an
   `alter table(...)` that adds only what `\d` lacks, such as the Creator
   trait's `edited_at` and `updated_by_id`. A table that already matches the
   Blueprint needs no migration: establish its baseline with `--rebaseline`.
4. Do not combine `add_if_not_exists` with `references(...)` on a column that
   already exists. PostgreSQL skips the column but still adds the named
   foreign-key constraint, and stops with `constraint ... already exists`.
   Leave the column out, or drop the constraint first with
   `drop_if_exists constraint(...)`.
5. Keep `data`, `html` and the other Villain columns until the converted
   content is verified on production data with
   `mix brando.check.legacy_conversion`. They are the only record of what the
   conversion started from, and repairs need them. Keep any other column the
   plan drops while it still holds data, such as one removed from the
   Blueprint years ago without a migration; count its non-null values before
   deciding.
6. In `down/0`, undo only what `up/0` added: leave out the tables, indexes
   and columns that existed before the migration.
7. Roll back and forward once on a scratch copy. A second
   `mix brando.gen.blueprint_migration --all --dry-run` should then propose
   no changes.

### Rows without an `id`

A form tells the rows of a list apart by their id: what an editor changes, what
colleagues see of it, what comes back after a reconnect and what is saved all go
by it. So a table whose rows a form draws, as a subform or as the picks of a
`:multi_select`, needs one. `primary_key false` stays right for a join schema
that no form draws, and for embedded schemas.

In the rows' Blueprint, take out `primary_key false`, and `primary_key: true`
on its relations. Then add the column by hand, as the generator doesn't change
a primary key:

```elixir
defmodule MyApp.Repo.Migrations.AddIdToArticleContributors do
  use Ecto.Migration

  def up do
    drop constraint(:articles_article_contributors, "articles_article_contributors_pkey")

    alter table(:articles_article_contributors) do
      add :id, :bigserial, primary_key: true
    end

    create unique_index(:articles_article_contributors, [:article_id, :contributor_id])
  end

  def down do
    drop unique_index(:articles_article_contributors, [:article_id, :contributor_id])

    alter table(:articles_article_contributors) do
      remove :id
      modify :article_id, :bigint, primary_key: true
      modify :contributor_id, :bigint, primary_key: true
    end
  end
end
```

The rows that are there get an id each. The index keeps what the old key said,
that no two rows join the same two entries. A table that had no key at all has
no constraint to drop, and may hold such rows: there the migration is the
`alter table` alone, with `remove :id` as its `down/0`. With named environments
it is a tenant migration.

Once it has run, record the table as it is now:

```shell
mix brando.gen.blueprint_migration MyApp.Articles.ArticleContributor --rebaseline
```

### Test and development databases

A site that copied Brando migrations years ago may not replay them from an empty
database: early copies use modules that no longer exist (such as
`Brando.Sequence.Migration`), and `mix brando.gen.migrations` leaves an
existing copy as it is. Production is unaffected, because it only runs the new
migrations.

Copies of Brando's data migrations made before this release can also stop an
empty database with `relation "…" does not exist`, naming one of the
application's own tables (`brando_53` is the first). They find the
application's tables through its current Blueprints, and on an empty database
those tables are created by later migrations. The current templates skip a
table that is not there yet. Rewrite the copies that differ from them, keeping
their names and timestamps, and review the diff, since a copy may have been
edited on purpose:

```shell
mix brando.gen.migrations --refresh
```

`mix brando.doctor` counts the copies that have run and differ, and
`mix brando.migrations.check` lists them; both are clean once the refresh has
rewritten them. A database that has already run a copy is not affected by
rewriting it.

Alternatively, keep the copies as they are and load test and development
databases from a `structure.sql`, so they never replay the chain: migrate a
copy of production, run `mix ecto.dump` (it writes `priv/repo/structure.sql`),
and commit the result. The usual `test` alias runs
`ecto.migrate` on an empty database, which replays every migration, so load the
dump before it:

```elixir
# mix.exs, in aliases/0
test: ["ecto.create --quiet", "ecto.load --skip-if-loaded", "ecto.migrate", "test"]
```

Check `config/runtime.exs` before running the alias. The 0.53 installer's
sets the Repo's `url: System.get_env("BRANDO_DB_URL")` in every environment,
and a `url:` overrides the `database:` in `config/test.exs`. Until it is
guarded with `if config_env() != :test do … end`, `mix test` uses, and its
alias loads and migrates, whatever database the shell names, and
`MIX_ENV=test mix ecto.drop` drops it. `mix brando.migrate55` warns about
such a `url:`, and when `test_paths` names a missing directory;
`mix brando.doctor` checks the same in development.

With the guard in place, `--skip-if-loaded` leaves a database that already
has its migrations table alone, so if the old alias already created the test
database, drop it once (`MIX_ENV=test mix ecto.drop`), or give the test
database a new name instead. Phoenix's generated `config/test.exs` appends
`MIX_TEST_PARTITION` to it (`"myapp_test#{System.get_env("MIX_TEST_PARTITION")}"`),
so `MIX_TEST_PARTITION=_055 mix test` creates and loads `myapp_test_055`; to
keep the new name without the variable, change it in `config/test.exs`.
`ecto.migrate` then runs only the migrations newer than the dump.

### Gettext by hand

`mix brando.gettext.reconcile` is `mix gettext.extract`, then
`mix gettext.merge priv/gettext/<backend> --locale <locale>
--plural-forms-header "nplurals=2; plural=(n != 1);"` per backend and locale,
then `bash scripts/sync_gettext.sh priv/gettext/<backend>/<locale>/LC_MESSAGES`.
Avoid `mix gettext.extract --merge DIR --locale LOCALE` here: it merges every
backend it extracted, whatever directory it is given, and creates `LOCALE` in
each one (a `frontend/en` or `backend/se` the site never had).

### Named environments

Named environments and multi-site tenancy are opt-in. Projects staying in the
default `tenancy_mode: :none` keep their existing content and media in the
classic locations; they apply the ordinary Brando-owned public migrations, but
do not add the tenant plug, create tenant migrations, provision
site/environment records, or copy data with `mix brando.migrate_to_tenant`.

An application choosing tenancy runs, after this source upgrade,
`mix brando.setup.tenancy --mode single --site-key my-site` or
`mix brando.setup.tenancy --mode multi`. That Igniter task makes the
application source changes without running migrations or copying live data;
[Tenancy and environments](tenancy_and_environments.md) has the ordered
conversion workflow.

An application already on named environments passes the actor when its own code
sets a domain, `Brando.Tenant.Registry.update_environment(environment, %{domain:
host}, actor: :system)` and `create_environment/3` likewise, and clears or
rewrites any stored domain with a trailing dot, which no longer routes, or with
a scheme or port, which never did. Per-site administrators no longer change domains; a superuser does.

### Review a generated Florist configuration

When both `deployment.cfg` and `fabfile.py` exist and there is no Florist
configuration yet, `mix brando.migrate55` writes `florist.config.exs` from
their literal settings and adds `plug Brando.Plug.Health` to the endpoint;
[Migrating from Fabric](deployment.md#migrating-from-fabric) says what it
carries over and where it looks. The configuration holds no passwords: before
loading it, export `FLORIST_DB_PASSWORD_PROD` and, when generated,
`FLORIST_DB_PASSWORD_STAGING`.

Treat switching deployment tools as its own rehearsed migration. Before the
first Florist command:

1. Compare every generated target with its `GLUE_SETTINGS` and target function
   in `fabfile.py`, especially domain, base directory, process name, database,
   Docker host, and Dockerfile. Check each domain, SSL mode and port the
   converter took from the legacy `.envrc`, nginx and process manager files
   (its warnings name the source), and any it fell back on. Florist names the
   single-deployment application port `blue_port`.
2. Keep `deployment type: :single` and `webserver type: :nginx` for the initial
   cutover. Moving to blue/green changes services, ports, proxying, and release
   directories and should be tested separately.
3. Protect persistent media deliberately. The bundled Fabric media operations
   and Florist both use `<base>/<project>/media`, but Florist changes releases
   to versioned directories and creates a `current/media` symlink. Verify any
   project-specific media path before cutover, back it up, and confirm the
   symlink points at the existing persistent directory.
4. Compare the legacy `etc/` process manager (systemd units or supervisord
   programs), nginx, logrotate, pgbackup, cron, and env files with Florist's
   generated/bootstrap behavior. Florist runs the release as a systemd service:
   on a supervisord site, stop and disable the supervisord program at cutover so
   the two do not compete for the port. Do not run bootstrap over a production
   service until the resulting paths and units have been reviewed. The
   generated staging target retains the bundled nginx `noindex` behavior.
5. Confirm `plug Brando.Plug.Health` sits in the endpoint before the router.
   Florist checks `/health` during deploys; without the plug the check never
   passes.
6. Configure rclone manually if the fabfile used it. Its prompted credentials
   and deployment-specific bucket paths are not migrated.
7. Verify the Docker image contains the standard Mix release tarball at the
   path expected by Florist's `release_builder: :elixir`, then rehearse build,
   copy, upload, unpack, migrate, restart, and rollback on staging.

The legacy files remain available as an audit trail. Remove them only in a later
commit after the Florist deployment has been proven.

### Native EuropaCSS

The admin's CSS builds with the native (Rust) EuropaCSS compiler through its
Vite plugin, `@brandocms/vite-plugin-europacss`, in place of the legacy
`@brandocms/europacss` PostCSS plugin. `mix brando.gen.backend --upgrade` makes
these changes to `assets/backend`, keeping the application's CSS and its own
configuration:

- `package.json` drops `@brandocms/europacss` and `autoprefixer` and adds the
  Vite plugin and `@brandocms/europacss-cli`, both from npm at an exact
  version; `vite.config.js` (replaced) runs the plugin with `europa.json5`.
- `europa.json5` is created. It extends Brando's preset, so the application
  lists only what it changes:

  ```json5
  {
    extends: './node_modules/@brandocms/brandojs/europa.json5',
    theme: { colors: { dark: '#1d2422', blue: '#3a5f8a' } },
  }
  ```

  Objects merge key by key with the preset's; arrays and plain values replace
  them. The preset sets `nesting: 'expanded'`, so nested rules under a
  selector list compile to plain lists, each with its own specificity, as the
  legacy compiler wrote them, and `responsiveOrder: 'generated-last'` (below).
  Its `migration: { mediaPacking: 'none' }` tells `europa migrate` that the
  0.13 build did not pack media queries, so it skips the warnings that assume
  packing; the compiled CSS is unaffected.
- `postcss.config.cjs` and `europa.config.cjs` are removed when they are an
  earlier template's, unchanged. An application's own is kept with a notice:
  move its settings into `europa.json5` (`pnpm exec europa migrate-config
  europa.config.cjs -o converted.json5` converts static ones) and its PostCSS
  plugins into `vite.config.js`, then delete it. The converter warns that
  `theme.typography.paddingDivider` is deprecated: it fed
  `@column-typography`, which EuropaCSS removed in 0.2.0, so it had no effect
  in 0.13 either. Delete it unless the application's CSS reads it with
  `theme()`. `lineHeight` (the default for `vertical-rhythm()`) and `sections`
  (applied with `@unpack`) remain supported.

`@brandocms/europacss-cli` provides the compiler: pnpm installs its
executable for the machine it runs on from the lockfile's optional
dependencies (macOS, Windows, and Linux with glibc or musl, x64 and arm64), so
no Rust toolchain is needed. Install on the machine that builds, as the
template Dockerfile does, rather than copying `node_modules` between
platforms, and never with `--no-optional`. The CLI is `pnpm exec europa` in
`assets/backend`.

The application's admin CSS needs these changes; the upgrade task lists the
`@row` and `@container;` it finds:

- **Cascade layers.** The admin's styles are in the layers `reset, vendor,
  brando, app`, in that order. Put the application's rules in `@layer app { … }`
  and declare the order first, as the template's `css/app.css` does:
  application rules then outrank Brando's whatever their selectors. Unlayered
  rules outrank every layer. `!important` reverses layer order: an
  `!important` in Brando's layer outranks one in `app`.
- **`@row`** is gone. Write out what 0.13 compiled it to; `gap` is not
  equivalent where children set their own margins:

  ```css
  .row {
    display: flex;
    flex-wrap: nowrap;            /* `wrap` for `@row N/wrap` */

    > * {
      @space margin-left 1;

      &:nth-child(2n+1) {         /* `@row N`: Nn+1; bare `@row`: 1 */
        margin-left: 0;
      }
    }
  }
  ```

- **`@container;`** is a CSS container query: use `@space container;`.
- **Suffix nesting** (`&__title`, `&-pin`) is not CSS nesting. Write the full
  class; `pnpm exec europa migrate --fix` rewrites the simple cases.
- **`@keyframes` inside a rule** is an error: move it outside the selector.
- **Responsive order is 0.13's.** The preset sets `responsiveOrder:
  'generated-last'`: a hand-written `@media` stays where it is written, and
  media from Europa's directives (`@space`, `@fontsize`, `@responsive`…)
  comes after the plain rules of the stylesheet, as 0.13 appended it. Keep
  it: the application's `europa.json5` compiles Brando's CSS as well, and
  EuropaCSS's default, `'all-last'`, would move Brando's hand-written `@media`
  after its plain rules too.
- Package imports (`@import 'pkg/file.css'`) and Vite aliases work: the Vite
  plugin resolves them.

Check the stylesheet, then compare the old and new builds in a browser:

```shell
cd assets/backend
pnpm exec europa migrate css/app.css --from 1.0.0-beta.6 --config europa.json5 --check
pnpm exec europa compare http://localhost:4000/admin --before old-admin.css --after new-admin.css \
  --stylesheet /assets/admin/admin-<hash>.css --viewport 1440x900 --viewport 390x844
```

`europa migrate` follows package imports from `node_modules`, as the Vite
plugin does. Keep a copy of the CSS the legacy build wrote before upgrading;
`europa compare` swaps it into a logged-in page (see EuropaCSS's guide to
comparing rendered styles).

### Site frontend

`mix brando.install` writes `assets/frontend` for the native compiler as
well: the same two packages, a `europa.json5` with the site's own tokens (it
does not extend Brando's preset), and no `postcss.config.cjs` or
`europa.config.cjs`. No task changes an existing site's frontend, and moving
it is optional: a frontend on the legacy `@brandocms/europacss` PostCSS plugin
keeps building, in development and in the Docker image, and
`mix brando.doctor` checks only the admin's compiler.

To move a frontend that a 0.55 install wrote (`@brandocms/europacss`
1.0.0-beta.16), work in `assets/frontend`:

1. Keep a copy of the CSS the current build wrote
   (`priv/static/assets/main-<hash>.css`) to compare against.
2. Swap the packages, then convert the config. `migrate-config` converts a
   static `europa.config.cjs` and never overwrites:

   ```shell
   pnpm remove @brandocms/europacss postcss postcss-reporter css-mqgroup
   pnpm add -D --save-exact @brandocms/vite-plugin-europacss@0.1.0-beta.2 @brandocms/europacss-cli@0.1.0-beta.2
   pnpm exec europa migrate-config europa.config.cjs -o europa.json5
   ```

   The plugin needs Node 22.12 or 24 (`engines.node` in `package.json`). Delete
   `europa.config.cjs` and `postcss.config.cjs` once `europa.json5` is
   reviewed.
3. Copy the template's `vite.config.js`, or make the same changes to the
   site's own: add `europa({ config: './europa.json5', targets: ['defaults'] })`
   to `plugins`, set `css.postcss` to `{ plugins: [] }`, and remove the
   `HMREuropa` plugin. The Vite plugin watches `europa.json5` and updates the
   CSS when it changes, with no page reload.
4. Check the stylesheet, review what it reports (below), then build and
   compare the builds in a browser as for the admin above:

   ```shell
   pnpm exec europa migrate css/app.css --from 1.0.0-beta.16 --config europa.json5 --check
   pnpm build
   pnpm exec europa compare http://localhost:4000/ --before old-main.css \
     --after ../../priv/static/assets/main-<hash>.css \
     --stylesheet /assets/main-<hash>.css --ignore-custom-properties --settle 1200 \
     --viewport 390x844 --viewport 1024x900 --viewport 1440x900
   ```

   `--settle 1200` waits out the header's entrance animation, which otherwise
   stops the comparison with "DOM changed during comparison".

The check exits with status 1 for as long as any finding is unresolved, and
some of its findings are correct CSS: it still exits 1 on the 0.55 template's
own native stylesheet. What it reports for a frontend the 0.55 installer
wrote:

- **Fix first: `EU_MIGRATION_INCOMPLETE`.** Two rules stop the analysis, and
  the order findings below appear only once both are fixed:
  - `theme(spacing.radius.regular)` (`EU_FUNCTION`): a breakpoint map is not a
    CSS value. The legacy build wrote `[object Object]`, which browsers
    dropped. Use `@space border-radius radius.regular;`.
  - `@extend .plain` in `cookies.css` (`EU_EXTEND`): `@extend` takes
    `%placeholder`s only, and no `.plain` rule exists, so it never extended
    anything. Delete it.
- **Fix: `EU_MIGRATION_BUNDLE_ORDER`** on `@europa arrows; @europa base;` at
  the end of `app.css`. Bundles expand where they are written, so the reset
  would outrank the site's rules. `@import`s have to come first, so move the
  bundles to a file imported before the others, as the template's
  `css/includes/bundles.css` does. The finding stays after the move: the check
  reports every bundle, wherever it is.
- **Expected: `EU_MIGRATION_BREAKPOINT`** (six related findings). Named
  ranges end at `< next` where the legacy build wrote `<= next - 1px`, which
  closes the one-pixel gap between them. Nothing to change.
- **Review: `EU_MIGRATION_ORDER`** on a plain declaration after a directive in
  the same rule (`line-height` after `@fontsize`), and on a `$sm` override of a
  directive's value (the mobile `gap`s, the ledger's `padding-left: 0`). The
  legacy build never applied them; the native one does. Keep one for the value
  it names, or delete it to keep what the page showed. The 0.55 template keeps
  the line heights and the mobile gaps, writing the gaps as
  `@space gap sm $sm;`. Where a `$sm` rule only undid a desktop treatment, it
  scopes the treatment instead: the ledger's divider is
  `@space padding-left md $lg;` with a `$lg` border. The cards and tips use
  `@space column-gap 1 $lg;` in place of `@space gap 1` with `row-gap: 0`,
  and the cards space their rows with `@space row-gap xl $lg;` rather than a
  bottom margin. The check still reports the order of the template's line
  heights and mobile gaps: they are correct.

The check does not report two order changes, so look for them in the site's
own CSS:

- `@color border-top bone.hair;` followed by `border-top: 1px solid;`. The
  legacy build wrote the directive's colour after the shorthand, so the token
  won; natively the shorthand resets the colour to `currentColor`. Put the
  token in the declaration: `border-top: 1px solid theme(colors.bone.hair);`.
- `@color fg token;` followed by `color: …;` in the same rule: the plain
  `color` lost in the legacy build and wins natively.

### Check what the tasks may have missed

The source tasks and checks find the following. A site that ran
`mix brando.migrate54`, `mix brando.migrate55` or the conversion migrations
with an earlier Brando revision can still have them: each let a 0.53 site
compile and then fail at runtime or lose content. Check each one from the
application's root:

1. **`.html` on fragments and partials.** Fragments have no `html` since the
   blocks conversion, so a read such as `@partials["footer"].html` raises a
   `KeyError` on every page that renders it.

   ```shell
   grep -rnE '(\]|\w)\.html([^.a-zA-Z_"]|$)' lib
   ```

   Read `rendered_blocks` instead, or render the fragment with
   `Brando.Pages.render_fragment/1`.
2. **`:entries` relations mapped to `entry_id`.** An `:entries` relation
   (`relation :related_entries, :entries`) holds join rows that point at an
   identifier, so `Enum.map(entry.related_entries, & &1.entry_id)` raises a
   `KeyError`.

   ```shell
   grep -rnE 'relation :\w+, :entries' lib
   grep -rn '\.entry_id' lib
   ```

   For each relation the first command lists, preload the identifier
   (`preload: [related_entries: :identifier]`) and map
   `& &1.identifier.entry_id`.
3. **`:multi_select` on a `has_many` without `relation:`.** The admin form
   crashes on open with "Multi selects for a :has_many relation needs a
   `relation_key` and a `relation`".

   ```shell
   grep -rn -A6 ':multi_select' lib
   ```

   Give each such input `relation:` as well as `relation_key:`: the
   `belongs_to` in the join schema that `relation_key` points at
   (`relation_key: :category_id, relation: :category`).
4. **`sources:` options on an `:entries` input that mention `sequence` or
   `preload`.** The options load identifiers (`content_identifiers`), which
   have `title`, `language`, `status`, `url`, `schema`, `entry_id`, `cover` and
   `updated_at`, and no associations. An order on `sequence` crashes the form
   with `column c0.sequence does not exist`.

   ```shell
   grep -rn -A4 'sources:' lib | grep -E 'sequence|preload'
   ```

   Order by identifier columns (`%{order: "asc language, asc title"}`) and
   drop `preload:`.
5. **Module code in the database that reads `data.vars` or `data.refs`.** A
   multi-module's children are blocks, so a template that reads
   `{{ link.data.vars.url }}` in `{% for link in entries %}` renders them
   empty. `brando_219` rewrites these paths (see section 4) and leaves a
   variable it cannot follow, such as one assigned an entry and then assigned
   again; `mix brando.doctor` lists what is left under Module entry paths.
   Change `.data.vars.` to `.vars.` and `.data.refs.` to `.refs.` in each
   module it lists, then run `mix brando.entries.resave`.
6. **Refs that lost their image.** A `brando_133` copied before the fix
   emptied a picture ref whose image had no live row, and left such images
   out of galleries. `mix brando.check.legacy_conversion` lists each one, and
   `mix brando.repair.legacy_media` restores those it can tell were lost in
   the conversion (see [Legacy snapshots](#legacy-snapshots)). The legacy
   Villain column is then the only copy of that image data, so run both
   before anyone drops it.
7. **A parser that overrides `html/2`.** An HTML ref's template can take
   parameters ([HTML refs](block_editor.md#html-refs)), and the default
   `html/2` fills their values in. An override that returns `data.text` as it
   is renders a template without parameters as before, and leaves a
   parameterized one's `{{ key }}` unfilled.

   ```shell
   grep -rn 'def html(' lib
   ```

   Return `Brando.Villain.Blocks.HtmlBlock.render(data)` where the override
   returned the text.

## What the source tasks change

The diffs of `mix brando.migrate54`, `mix brando.migrate55` and
`mix brando.gen.backend --upgrade`, described. Each task lists, with file and
line, what it found and did not rewrite; [Fix what the tasks list](#fix-what-the-tasks-list)
has the fixes.

### mix brando.migrate54

`mix brando.migrate54` covers the 0.53 to 0.54 source changes. It:

- rewrites legacy Blueprint list, single, and selection datasources; trait,
  villain/block, form, input, metadata, and JSON-LD syntax; and listing queries,
  filters, actions, selection actions, and supported exports;
- preserves legacy Meta and JSON-LD path/mutator behavior
  (`meta_field "og:locale", [:language], &encode_locale/1` becomes
  `field "og:locale", fn entry -> encode_locale(get_in(entry, [Access.key(:language)])) end`);
- replaces `use Brando.Datasource`, which imported `Ecto.Query`, with
  `import Ecto.Query` in a Blueprint whose functions call its macros (`from`,
  `where` and the rest). A list and a selection datasource may still share a
  name (`list :all` beside `selection :all`): content modules name a
  datasource by its type and name;
- renames legacy listing `filter:` keys and `list_villains/0` calls on
  `Brando.Villain`;
- rewrites every legacy LivePreview target with its own layout and template
  module;
- replaces `mix phx.digest` in a root Dockerfile, removes `?vsn=d` from font
  URLs in application styles/templates, and adds a missing single-Repo
  `config :brando, repo_module:` setting;
- points Brando at the application's mailer and writes a placeholder sender
  when none is set, as `mix brando.migrate55` does (see below), so Brando's
  configuration changes only once;
- removes `processor_module: Brando.Images.Processor.Sharp` from config. Brando
  refuses to boot with it, and Vix is the default;
- moves Gettext backends to `use Gettext.Backend` and their importers to
  `use Gettext, backend: ...`, leaving the `gettext` requirement alone;
- creates the `scripts/sync_gettext.sh` helper in the application, replacing a
  copy of the 0.54 helper. A copy the application edited is left alone with a
  warning;
- moves a Villain editor (`input :data, :blocks`, inside a tab or fieldset) to
  a form-level `blocks :blocks`, and removes the tab or fieldset it leaves
  empty;
- rewrites reads of a Villain HTML field (`entry.html`, `@entry.html`,
  `hero_html`) in a moved schema's own templates to `rendered_blocks`
  (`rendered_hero_blocks`), and lists, with file and line, the `.html` reads
  it left;
- rewrites a fragment's `html` read out of a fragments map to
  `rendered_blocks` (`@partials["footer"].html`, where
  `plug Brando.Plug.Fragment, as: :partials` or a `get_fragments` call fills
  the map), and lists the other `…].html` map reads with file and line. A
  fragment has no `html` since 0.54, and such a read fails the page with a
  `KeyError`;
- adds `relation:` to a `:multi_select` on a has_many relation that has only
  `relation_key:`, naming the join schema's belongs_to on that key
  (`relation_key: :category_id` gets `relation: :category`). The admin form
  crashes without it, and a Blueprint without it does not compile in 0.55. An
  input whose belongs_to it cannot find is listed;
- drops the options of an `:entries` input's `for:` (in 0.55, `sources:`) that
  the identifiers it lists do not have, such as `preload:` and an order by
  `sequence`, and says what it dropped. The options apply to the identifiers,
  not the source schema (see [Related entries](blueprint_forms.md#related-entries));
  a Blueprint with such options does not compile in 0.55. Options it cannot
  read are listed;
- rewrites 0.53 navigation item reads inside `for item <- @navigation.items`
  (and `:for`) to `Brando.HTML.get_menu_item_url/1`, `get_menu_item_text/1`,
  `get_menu_item_target_blank/1` and `item.children`, and, when templates read
  the page's vars (`@page`, `assigns[:page]`), adds `:vars` to the `preload` of
  the `Pages.get_page/1` calls written with a map, or with a variable the same
  function assigns one (`page_opts = %{…}`). Reads it cannot rewrite, and page
  loads it cannot update, are listed with file and line. When vars are read
  on something other than the page, the `Pages.get_page/1` calls are listed
  beside the reads, for you to give `preload: [:vars]` where their page
  reaches them;
- converts each admin Create/Update LiveView pair the generator made and the
  application did not edit into one `<Name>FormLive`, written beside the
  `UpdateLive` it replaces, deletes the pair and points both routes at the new
  module. A pair that differs from the generator's only in the text of its
  `<:header>` slot counts as unedited, since the 0.55 form shows no header.
  Edited pairs are listed. When two FormLives would share a route
  helper (two `Category` schemas, say) and one is routed in a plain
  `scope "/menu", MyAppAdmin.Menu do` holding only that domain's admin
  LiveViews, the task adds `as: :menu` to the scope and `router_scope: :menu`
  to every Blueprint routed in it. Routes listed flat in `admin_routes`, as the
  0.53 generator wrote them, are wrapped in a new
  `scope "/menu/categories", MyAppAdmin.Menu, as: :menu do` when the domain's
  lines are adjacent. Other shapes are listed with the same fix;
- rewrites a listing's 0.53 `field` and `template` columns into a row
  component when it can convert every column: `component
  &__MODULE__.listing_row/1` in the listing and a `listing_row/1` at the end of
  the module. An `:image` field becomes `<.cover>`, a `:url` field `<.url>`,
  and a Liquid template whose only link goes to the entry's admin update form
  becomes `<.update_link>`, with the markup before the link in its `:before`
  slot and the markup after it in its `:outside` slot (`{{ entry.a.b }}`
  becomes `{@entry.a && @entry.a.b}`, also inside attributes,
  `{% if entry.x %}` an `:if`, and `{% for c in entry.categories %}` a
  `:for={c <- @entry.categories || []}`). Language columns and inline `<svg>`
  icons in badges are dropped. Any other listing is left as it is and listed
  with file and line;
- removes listing actions whose event is `edit_entry`, `duplicate_entry` or
  `delete_entry` from listings that keep `default_actions`, which already
  offers them, and names each one; an action with options beyond `label`,
  `event` and `confirm` is listed instead;
- writes Blueprint labels given as `gettext("…")` as `t("…")` where the admin
  translates them in the schema's domain (tab names, alerts, `label:`,
  `placeholder:` and `instructions:`, listing filter, action, sort and export
  labels, action confirmations, `translate` values), and lists the Gettext
  calls there it cannot rewrite. `gettext/1` extracts into `default`, so such
  a label stayed in English;
- deletes a Phoenix.View-era `ErrorHelpers` module, `view/0` and
  `view_helpers/0` when nothing uses them. Otherwise it replaces their
  `use Phoenix.HTML` with `import Phoenix.HTML`, `import Phoenix.HTML.Form` and
  `use PhoenixHTMLHelpers` and asks you to add `{:phoenix_html_helpers,
  "~> 1.0"}`. It lists any other `use Phoenix.HTML`;
- adds `listeners: [Phoenix.CodeReloader]` to `project/0` (Phoenix 1.8's code
  reloader warns at boot without it), turns `use Mix.Config` into
  `import Config`, and Logger's `:warn` level into `:warning`.

### mix brando.migrate55

`mix brando.migrate55` covers the 0.54 to 0.55 source changes. It:

- points references to the modules renamed in 0.55 at their new names in
  routers, sockets, config and code: a route's `Brando.SEOController, :robots`
  becomes `BrandoWeb.SEOController, :robots`, and so on (the table is in
  `UPGRADE.md`). An alias in braces the new name cannot share is reported
  instead; the old names keep working, with a warning, until 0.57;
- adds the narrow listing component imports used by custom row functions;
- adds `use Brando.SoftDelete.Repo` after `use Ecto.Repo` in Brando's Repo
  when it has no such line: every delete and restore calls the functions it
  adds, and the application does not boot without them. Brando's Repo is the
  one `config :brando, repo_module:` names, or the application's only Repo
  under `lib/`; other Repos are left alone, and when it cannot tell which is
  Brando's it says so and names the line to add (`--repo MyApp.Repo` names
  it);
- has `config/runtime.exs` read `Brando.Crypto`'s secret from
  `BRANDO_ENCRYPTION_SECRET` in prod when the variable is set and not empty,
  so a release deployed before it exists boots as before, makes
  `config/dev.exs` import `config/dev.secret.exs` when the file exists, and
  adds that file to `.gitignore` and to an existing `.dockerignore`. It
  writes no value: the right one is production's `secret_key_base` (see
  item 21 in [Fix what the tasks list](#fix-what-the-tasks-list)). Each
  part is left out for an environment whose configuration already sets
  `Brando.Crypto`'s secret. `mix brando.upgrade` does the same on every
  version change;
- makes `lazy_html` a dependency for every environment: it drops the
  `only: :test` from the line `mix phx.new` writes, or adds
  `{:lazy_html, "~> 0.1.13"}` when `mix.exs` has none, as
  `mix brando.install`, `mix brando.upgrade` and `scripts/prepare_055_deps.exs`
  do. Without it the application stops at boot;
- adds `config :my_app, hmr: false` to `config/config.exs` when it sets no
  `hmr` for the application, and then `config :my_app, hmr: true` to
  `config/dev.exs` when that sets none, as `mix brando.install` writes them.
  Without `hmr: false`, every environment but production loads the site's
  assets from the Vite dev server, `:test`, `:e2e` and `:staging` included.
  An `hmr` in `config.exs` is left as it is, and so is every other file.
  `mix brando.upgrade` does the same on every version change, and
  `mix brando.doctor` warns while `:test`, `:e2e` or `:staging` gets no
  `hmr: false`;
- defaults an unconfigured Swoosh API client to `Swoosh.ApiClient.Req` and
  pins declared `phoenix_live_view` dependencies in `assets/**/package.json`
  to the loaded server version;
- points Brando at the application's `Mailer` (`config :brando, mailer:
  MyApp.Mailer`), or, when it has none, creates `MyApp.Mailer` with the local
  adapter in development and the test adapter in test, and writes a
  placeholder sender (`noreply@example.com`) when none is set. After
  `mix brando.migrate54` these are already in place. `mix brando.doctor` warns
  until the placeholder and the production adapter are replaced
  ([Email](email.md));
- gives calls to the application's `list_*` queries that order a Sequenced
  schema only by `sequence` a tiebreak (`"asc sequence, desc inserted_at"`, or
  `"asc sequence, asc id"` without timestamps), and lists the calls with no
  `order:` with file and line, until the application has copies of Brando's
  0.55 migrations (`brando_131` and later);
- lists front-end scripts under `assets/` that read `data-src` from a
  `<video>`;
- warns when `config/runtime.exs` reads the Repo `url:` from the environment
  in `:test` too, and when `test_paths` names a missing directory (see
  [Test and development databases](#test-and-development-databases));
- removes `:brando` and the Hex and git dependencies from the endpoint's
  `reloadable_apps` (usually in `config/dev.exs`), and lists each list it
  changed with file and line. With `:brando` listed, the code reloader checks
  Brando's sources on every development request, and on Elixir 1.19 and later
  each check rebuilds the application's protocols. The application and path
  dependencies you edit alongside it stay; a list left with only the
  application goes, since Phoenix's default reloads the application itself;
- removes a bare `use Phoenix.Component` from a module whose
  `use BrandoWeb, :html` (or a kind of the application's web module that uses
  Phoenix.Component) already does it. Elixir 1.20 warns about the second one,
  which fails `--warnings-as-errors`;
- writes `Brando.Content.get_entries_from_identifiers(ids, [:cover])`, whose
  list of preloads is deprecated, as
  `get_entries_from_identifiers(ids, %{preload: [:cover]})`, and lists a call
  whose preloads it cannot read;
- adds `plug Brando.Plug.Markdown` and `plug Brando.Plug.IndexNow` to the
  endpoint, before the router (and before `Brando.Plug.Health`), unless it
  already has them. See
  [Markdown alternates](markdown_alternates.md) and
  [IndexNow](identity_and_seo.md#indexnow);
- adds `plug Brando.Plug.SiteAssets` to the endpoint, right before its
  `plug Plug.Static`, unless it already has it. It serves the asset sets
  shared previews pin, and sends the site's static files with the
  cross-origin header sandboxed live previews need to load the site's module
  scripts and fonts ([Live preview](live_preview.md#what-the-preview-page-can-reach));
- mounts the live preview socket (`BrandoAdmin.LivePreviewSocket`) in the
  endpoint, after `socket "/admin/socket"`, unless something is mounted at
  `/__livepreview/socket` already. Live previews are sandboxed and connect
  from origin `null`, which the admin socket refuses;
- gives Villain parsers (`use Brando.Villain.Parser`) back what the parser's
  `__using__` does not bring in, where they use it: `use Phoenix.Component`
  for `~H`, `import Brando.HTML` for components such as `<.picture>`,
  `import Phoenix.HTML`, and the `Brando.Cache`, `Content`, `Datasource`,
  `Utils`, `Villain` and `Liquex.Context` aliases. It also warns about
  overrides of blocks Brando does not render, such as `slideshow/2`
  (slideshows became `gallery` in `brando_77`);
- removes the Sharp `processor_module` setting, as `mix brando.migrate54` does;
- writes `identifier false` on an embedded Blueprint (`data_layer :embedded`)
  that declares an identifier, which 0.55 refuses to compile;
- writes `default_srcset:` in an image asset's `cfg` as `srcset: %{default:
  […]}`, or removes it beside a `srcset:`. Brando ignored `default_srcset`
  there, so the asset used its `srcset` or the default config's; 0.55 rejects
  the field;
- writes `from:` or `for:` on a slug input as `source:`, or removes it beside
  a `source:`. The slug input reads only `source:`: under the others the slug
  never filled in, and 0.55 refuses to compile them. The 0.55 development
  `mix brando.gen.blueprint` wrote `from:`; the task reads the application's
  own copy of its template as text and lists the lines that look like a slug
  input naming `from:` or `for:`;
- lists, with file and line, each read of an `:entries` relation
  (`project.related_entries`) that does not go through `.identifier`;
- adds `sort_param: :sort_<name>_ids` and `drop_param: :drop_<name>_ids`,
  whichever is missing, to each `:has_many` relation with `cast: true` and
  each `:embeds_many` relation that a many-subform (`inputs_for` with
  `cardinality :many`) edits. Without them editors get no drag handle or
  remove button for the subform's rows, since a save would drop the change.
  Transformer subforms and ones a custom `component` draws are left alone.
  It lists, with the line to add, a relation or subform whose options it
  reads are not literals (a module attribute, a function call); a
  `:has_many` whose related Blueprint has no `trait :sequenced`, which keeps
  the order in `sequence`: the drag handle shows only with it; and a
  `:has_many` with no `on_replace:` (Ecto's default, `:raise`), where saving
  after removing a saved row raises. The task does not choose what becomes
  of a removed row: `on_replace: :delete` is the usual line.
  `mix brando.doctor` lists the relations still missing an option, and
  those without an `on_replace:`;
- copies each Blueprint's translations from its 0.53 `*_naming`, `*_forms`
  and `*_listings` catalogs, and the `default` domain's translations of its
  `t/1` labels, into its schema's domain, in every locale of the Gettext
  backend the Blueprint translates through (its `gettext_module`, by default
  `MyAppAdmin.Gettext`). Copies of those catalogs in another backend, such as
  the frontend's, are read by nothing and are left alone (see
  [Reconcile Gettext catalogs](#5-reconcile-gettext-catalogs));
- sets `persist_identifier false` on Blueprints with no admin editor (no
  `:update` form route and no admin LiveView), no `absolute_url`, and nothing
  that could select their entries (no `:selection` or `:single` datasource,
  no `:entries` input whose `sources:` name them, no `:entries` relation
  without an input that lists its `sources:`), and lists the Blueprints it
  could not decide. A join schema such as `ArticleCategory`, which only
  `belongs_to` its two sides, is set too;
- completes `Plural-Forms` headers in `priv/gettext/**/*.po`. Gettext 1.0 warns
  on `nplurals=2;` without a rule and on a rule without its trailing `;`, once
  per catalog per compile, so `--warnings-as-errors` fails until they read
  `nplurals=2; plural=(n != 1);`. Older Poedit releases wrote the line without
  its `\n`, so Gettext reads it joined to the next header
  (`plural=(n != 1);X-Generator: Poedit 3.0.1`) and warns although the rule is
  complete. The task gives such a rule a line of its own, keeps the header that
  followed it, and drops text that is no header of its own (a stray
  `"3.0.1;\n"`) or a header a later line sets again, listing each file;
- refreshes `scripts/sync_gettext.sh` and archives the consumer-owned
  `mix brando.upgrade` task that 0.54 installed, wherever it lives under `lib/`,
  so Brando's own `mix brando.upgrade FROM TO` hook can take over the task name
  (`mix brando.gen.migrations` copies migration files);
- replaces a `MyAppAdmin.DashboardLive` that is exactly the old installer's
  with the current template, and lists one that renders `Content.header` but
  differs;
- creates `florist.config.exs` when both legacy `deployment.cfg` and
  `fabfile.py` exist and no Florist configuration is already present, and adds
  `plug Brando.Plug.Health` to the endpoint, before the router. Florist's
  deploy and nginx templates check `/health`. See
  [Migrating from Fabric](deployment.md#migrating-from-fabric).

It does not connect to the database, generate application Blueprint migrations,
choose identifier persistence beyond the Blueprints above, migrate data, or
resolve production constraints.

### mix brando.gen.backend --upgrade

`mix brando.gen.backend --upgrade` takes the template's package versions,
`engines` and `packageManager` (keeping the application's own packages, scripts
and BrandoJS source), replaces `vite.config.js`, removes `svelte.config.cjs`
and yarn/npm lockfiles, and replaces the Dockerfile's `assets_backend` stage
with the template's pnpm stage. That stage copies `assets/backend/.yalc` only
when it exists, which Dockerfile frontends up to 1.1 can reject, so an older or
missing `# syntax=` line at the top of the Dockerfile moves to the template's
`# syntax=docker/dockerfile:1`; a custom frontend is kept with a notice. An
older `twined/fehn` tag in the `deps` stage's `FROM` is named in a notice and
kept (see [Dependencies and toolchain](#dependencies-and-toolchain)). It moves
the admin's CSS build to native EuropaCSS (see
[Native EuropaCSS](#native-europacss)). Customized CSS and other existing files
are kept. The new `vite.config.js` sets `publicDir: false`: the admin build
wrote `assets/backend/public` to the root of `priv/static`, so a local
`pnpm build` replaced the site's `favicon.ico` with Brando's. The task removes
the files an earlier template put there (the favicon, an avatar and the
admin's fonts, which BrandoJS now ships) when they are unchanged, and names any
other file in it, which the build no longer ships: move the ones the site
serves to `assets/frontend/public`. It also moves the `assets_frontend` stage up to the same Node major
when `assets/frontend/package.json` sets no `engines.node`, or one that allows
it; otherwise a notice says why it was kept. A notice names the CodeMirror
packages (`@codemirror/language`, `@codemirror/state`, `@codemirror/view`,
`@lezer/common`, `@lezer/highlight`) that `assets/backend/pnpm-lock.yaml` holds
in more than one version, with `pnpm dedupe` to fix it.
