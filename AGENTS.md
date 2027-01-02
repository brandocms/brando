# Brando CMS - Agent Commands and Style Guide

## Build & Test Commands
- Fresh worktree: `scripts/worktree-setup` (deps, private test DB, pnpm 12 installs, Git hooks; prints the env to use)
- The root unit suite resets only PostgreSQL databases created by its test setup. If an existing database predates the disposable fixture mark, choose an unused name with `scripts/worktree-setup my_new_slug` and use the environment it prints. `MIX_ENV=test mix ecto.setup` and `scripts/test-partitions` provision new databases with the same check. A run rebuilds its database in place when the test migrations changed since it was built (one line on stderr says so), vacuums the database's catalog when tests have left it bloated, and, since a vacuum does not shrink it, rewrites the catalog at the next start once its `pg_attribute` is past 64 MB (one line on stderr says so, with the size before and after).
- The unit-test databases run with `synchronous_commit = off`, set on each database by the test setup: a commit then skips the disk flush, which costs about 10 ms on some machines (one test file that restores dumps through `psql` took 13 minutes with it, 21 s without). A crash loses only the last commits of a database each run empties.
- Git hooks and the Gettext merge driver: Git runs copies under the clone's Git directory, so checkout, merge and rebase run nothing from the branch; a push still runs the checked-out tree's `scripts/check`. `scripts/worktree-setup` installs the copies only when they are missing or their interpreter is gone; `scripts/install-git-helpers` replaces them, so run it from a trusted checkout when `mix check` says a copy is stale or a clone still runs them from the tree (setup on a branch forked before the copies does that, so rebase such a branch first).
- Unit suite in partitions: `scripts/test-partitions` (one per core, at most 8, as many as PostgreSQL's free connections hold and no more than the test files it runs; `scripts/test-partitions N` chooses N; split by `test/timings.tsv`; refresh that from CI's latest green `main` runs with `scripts/test-partitions --record-from-ci` when the shards drift apart or `mix check` says it is stale). It and `mix test` leave out the installer and upgrade-replay suites (`test/mix`, `test/brando/migrations`) unless you name their paths; `scripts/test-partitions --all` (or `mix test --include gated`) runs them too, `--gated` only them. Run them when you change what they test: [CONTRIBUTING.md](CONTRIBUTING.md) has the paths. CI runs the suite on the newest Elixir and OTP only, in six shards plus four for the gated suites (on every push to `main`, and on a pull request that touches their paths), and compiles lib and tests on the oldest supported (1.18.1, OTP 27.2).
- More combinations of a test's settings have the tag `every_combination`: every run but `--all` leaves them out, and a weekly workflow runs them. Run them with `mix test --include every_combination <files>` when you change such a test or what it is for; CONTRIBUTING.md ("Writing tests") says how to write one.
- Before pushing: `mix check` (CI's fast gates; the pre-push hook runs `--fast`, `SKIP_CHECK=1` bypasses)
- Wait for CI: `scripts/ci-wait <PR>` (background; silent until a summary line, then one line per failed job: known flake from `.github/known-flakes.txt`, CI infrastructure (failed setting up) or real failure; `--rerun-flakes` reruns flakes and infrastructure failures once)
- Merge: `scripts/queue <PR…>` (background; queues PRs once green, retargets stacked ones, follows each to merged or says why it dropped; `--dequeue <PR>` before pushing to a queued branch)
- Start e2e project server (for use with MCP): `cd e2e && ./run_e2e.sh` - the server starts on port 4444
- End to end tests: the whole E2E suite green is the bar for done (CI runs it on every PR). While working, run the single specs that cover your change (below); for the whole suite locally, `cd e2e && source .envrc && ./test_e2e_parallel.sh 2 --reset`. CI splits the legacy suite into eight shards by `e2e/playwright/shard-timings.json`; when `mix check` says it is stale, refresh it from recent CI runs with `cd e2e/playwright && node scripts/shards.mjs refresh`
- E2E login credentials: email `admin@brandocms.com`, password `brandocms`
- E2E test workflow:
  - **CRITICAL**: Always `source .envrc` in the `e2e/` folder before running any e2e commands
  - **E2E logger level**: Default is `:warning` in `e2e/config/e2e.exs`. Change to `:debug` when troubleshooting server-side issues, then change back.
  - **If JS/CSS changed**: Rebuild assets first: `cd e2e/assets/backend && pnpm build`. The native EuropaCSS compiler comes from npm with the backend's dependencies; for its CLI use `pnpm exec europa` there.
  - **Frontend asset validation boundary**: Do not run or report a standalone build from Brando's root `assets/` directory as a validation gate. Brando's frontend assets are consumed by the actual applications through Yalc and compiled by each consumer application's Vite build. For repository work, validate JS/CSS with the E2E consumer build above and the relevant E2E tests. Only investigate a standalone root asset build if the user explicitly asks for it.
  - **Full suite with reset**: `cd e2e && source .envrc && ./test_e2e.sh --reset`
  - **Single test with reset**: `cd e2e && source .envrc && ./test_e2e.sh --reset tests/path/to/test.spec.js`
  - **When troubleshooting/fixing failing tests**: Always run only the specific failing test, not the full suite. Use the single test command above.
  - **E2E app unit tests** (ExUnit in `e2e/test/unit`, no browser; CI runs them): `cd e2e && ./test_unit.sh`
  - **Individual tests** (server already running): `cd e2e/playwright && pnpm playwright test tests/path/to/test.spec.js`
  - **Start server manually**: `cd e2e && source .envrc && MIX_ENV=e2e PORT=4444 mix phx.server`
  - **Seeding**: `cd e2e && source .envrc && BRANDO_SEEDING=true MIX_ENV=e2e mix run priv/repo/e2e_seeds.exs`
  - **Screenshots**: use `e2e/scripts/server.sh`, `e2e/scripts/shoot.mjs` and `scripts/pr-shots` (see [the admin UI skill's screenshot tools](.claude/skills/brando-admin-ui/references/screenshots.md)); never `pkill` a server or seed with SQL.
  - **E2E migrations**: `e2e/priv/repo/migrations` is a **symlink** to `priv/repo/migrations/`. The e2e project shares the same test migration file as unit tests. Any schema changes to the monolithic test migration file automatically apply to both.
- Test coverage (Elixir's built-in `:cover`; CI runs it weekly via `.github/workflows/coverage.yml`):
  - Unit only: `mix test --cover`
  - Unit + E2E merged: `mix test --cover --export-coverage unit`, then an E2E run with `BRANDO_E2E_COVER=1` (the server exports `cover/e2e.coverdata` on shutdown), then `mix test.coverage` in the Brando root
  - lcov for Codecov (after the above): `MIX_ENV=test mix run --no-start .github/scripts/coverage_lcov.exs` writes `cover/lcov.info`
- Translations: add strings in code, run `mix gettext.extract --merge` (never add or remove catalogue entries by hand), translate the new Norwegian entries; see [TRANSLATIONS.md](TRANSLATIONS.md), which also covers the merge driver for rebases.
- Changelog entries: one line per change, plus the steps when the reader must act, in a fragment file in `changelog.d/` ([its README](changelog.d/README.md) has the naming, sections and format). Leave the PR link out: collation adds it.
- Guide text that describes changed behaviour ships in the same PR as the change. Guides and the README describe what Brando does today, for a reader who never saw the old version; what changed or went away belongs in the changelog and the migration guides.
- Code analysis: CI and `mix check` fail on any finding of `MIX_ENV=test mix credo --strict --all` (lib, test and e2e). Where a check is wrong, put `# credo:disable-for-next-line <Check>` above the line, with the reason on the line before it.
  - Refactoring opportunities: `mix credo suggest --format json --all --only refactor`
  - Design: `mix credo suggest --format json --all --only design`
  - Readability: `mix credo suggest --format json --all --only readability`
  - Warnings: `mix credo suggest --format json --all --only warning`
  - Check single check example: `mix credo --format json --all --checks Credo.Check.Refactor.LongQuoteBlocks`

## Scope
- Ask when a request is ambiguous or leaves a product decision open, rather than guessing.
- Keep a change to its task: fix bugs and optimise without changing behaviour or unrelated code, and propose the rest.

## Reviewing
- Review a change (yours before pushing, or a PR) against [CODING_STANDARDS.md](CODING_STANDARDS.md): tests, field sync, `:has()`, UI.
- Independent bug hunt on a branch or PR: the read-only `reviewer` subagent ([.claude/agents/reviewer.md](.claude/agents/reviewer.md)).
- Second opinion from another model family, in parallel with the reviewer:
  `scripts/sol-audit "<intent of the change>"` (OpenAI Codex, `gpt-6.1-sol`, read-only, same
  reviewer instructions; Codex CLI ≥ 0.162). The two miss different things: on the 0.55 module renames,
  Codex found scoping bugs four Claude rounds had passed, and each found one the other missed.
  Merge both lists before fixing. Codex reviews statically, so reproduce each finding with a
  failing test first.
- Fix rounds: give a round's findings to a fresh agent, with only the branch and the findings as its brief. Re-review only the fix commits, and stop when a round finds no P1.

## Admin UI design
- **Admin screens** follow the [brando-admin-ui](.claude/skills/brando-admin-ui/SKILL.md) skill: its rules for every change, then the references for the components the screen has; its Utilities example is the reference alongside existing components.
- **Scope `:has()` to a row, card or modal**, whose subject cannot contain the block editor. A `:has()` on an ancestor of the editor (`body`, `#brando-main`, the layout's `.content`) is re-checked for every node LiveView inserts, and one took a heavy entry from 8s to 61s. Page-level state comes from the server as a class; open widgets style from their trigger's `aria-expanded`. Details and how to verify: CODING_STANDARDS.md.

## Subsystem skills and docs
Load only what the change touches:
- **Playwright E2E tests** (flakes, readiness, fixtures, fixed waits): [brando-e2e](.claude/skills/brando-e2e/SKILL.md).
- **Blocks** (block state, ops, refs, vars, containers, block changesets): [brando-blocks](.claude/skills/brando-blocks/SKILL.md). Read it before touching block state.
- **Uploads and media fields** (asset browser, pickers, UploadManager): [brando-uploads](.claude/skills/brando-uploads/SKILL.md).
- **Admin form state** (parent/component state, transformers, save collection, recovery): [brando-admin-forms](.claude/skills/brando-admin-forms/SKILL.md). Before reading the 11,000-line `components/form.ex`, find the area in its [section map](.claude/skills/brando-admin-forms/form-map.md).
- **Live preview** (caches, transport, iframe recovery): [brando-live-preview](.claude/skills/brando-live-preview/SKILL.md).
- **Deploying** (Florist releases, server layout, where assets and media live): [florist-deploy](.claude/skills/florist-deploy/SKILL.md).
- **Changesets with associations or embeds** (`put_assoc`, copied structs, adding rows to a LiveView form): [brando-changesets](.claude/skills/brando-changesets/SKILL.md).
- **Background jobs** (Oban workers, job inserts, `unique`, snooze, tenant context): [brando-oban](.claude/skills/brando-oban/SKILL.md).
- **Installers and generators** (`mix brando.install`, `brando.gen*`, Igniter tasks, upgrade tasks): [brando-installers](.claude/skills/brando-installers/SKILL.md).
- **Blueprint DSL**: `guides/blueprints.md` and the guides it links; authorization: `guides/authorization.md`, its two modes and `:forbidden` in `Brando.Authorization.Boundary`.
- **Adding a skill**: it earns its place with task-specific decisions or failure modes that span components and that no guide or existing skill covers. Reports, plans and audits stay out of the repository.

## LiveView components
- **Stable component IDs**: a live_component `id` must be stable (not nil, not derived from rebuilt form internals). LiveView raises for a nil ID; a changed ID, a fresh random UID included, mounts a new component with a new CID.
- **`form.index` for DOM IDs** in a nested form whose rows stay where they are: new records have no database ID yet.
- **A list's rows have an `id` of their own**, not one by their place, and so has every input in them: by it `assets/src/keepPlaces.js` puts a list in its new order before LiveView patches it, around the row an editor writes in. Without one, LiveView takes that row out of the page when another comes in above it, and the cursor is lost. An input whose ID has the row's place goes to another row with the text in it.
- **CID stability**: a remounted component gets a new `@myself`; stored references to the old CID go dead.
- **Constants in templates**: assign a constant list once in `mount/1` with `assign_new/3` and reference the assign (`opts={[options: @my_options]}`) rather than calling `my_options()` in HEEx. The gain is an explicit dependency and no rebuild per component invocation; a call with no assign dependencies is already skipped in tracked patches.
- **Derived assigns in function components are always "changed"**: a function
  component's assigns hold only what the caller passed, so `assign(assigns, :uid, …)`
  marks `:uid` changed on every render and re-sends every expression reading it.
  Expressions reading an `inputs_for` `:let` variable are never tracked either. In the
  block editor this re-sent each block's whole form for an unrelated entry-field change
  (320 KB per keystroke at 115 blocks). Use `assign_derived/3` and `nested_block_form/1`
  in `Block.Render`, or pass precomputed values from the LiveComponent.
- **No loop with components in it in a live component that a page has many of** (a row, a
  block, a variable): LiveView sends the templates in a `:for` or an `inputs_for` again with
  each of them, 600 KB in a list of 115 rows. Draw the list with `Form.Chain`. Components of
  one module that have little in common below the same root say of which kind they are
  (`Form.Kind`), or each comes with its own templates too.
- **What a hook offers the inputs of a form goes in `ofForm(form)`**
  (`assets/src/hooks/Form/ofForm.js`), not on the form's element: reading any name off a
  `<form>` goes through all its inputs first, 3 to 6 ms in a long list.
- **Sticky JS for persistent client-side decorations**: DOM state that must survive
  LiveView patches (field presence, etc.) goes through the hook's `this.js()`
  commands (`addClass`/`setAttribute`/… → `DOM.putSticky`); plain
  `classList`/`setAttribute` mutations are wiped on the next morphdom pass of that
  element. Inline styles and injected child nodes are not sticky-covered: express
  them in CSS keyed on a sticky data attribute (see `assets/src/Presence/fieldPresence.js`
  and the presence palette in `Block.css`). Transient state (drag hover, dropdown open)
  is fine as plain mutations.

## Code style
- Prefer aliases over imports, and import only what's needed: `import Ecto.Query, only: [from: 2]`.
- Arrange Blueprint files as attributes, assets, relations, listings, forms.
