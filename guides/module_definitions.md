# Module definitions as files

Brando can export modules created in the admin to an Elixir DSL, then import
edits into the same database records. A definition includes its template, refs,
vars, editor settings, defaults, children and table template. You can also author
a new module entirely in files. Palettes and containers are definitions too
([Palettes and containers](#palettes-and-containers)).

The guarantee is a **semantic round trip**: export → read → import without edits
does not duplicate modules, replace their identities, bump versions, synchronize
blocks or enqueue renders. Export produces canonical source; it does not recover
comments or formatting from previously authored files.
Empty values use the same schema normalization when exporting and reading, so
legacy blank values do not produce spurious updates or writes on reimport.

This workflow supports standalone applications and local modules in a selected
tenant environment. The admin's copy/install export is also available.

## Using the admin

Open **Block modules → Import / export → Modules as files**. Both directions use
the same definitions, authorization checks and importer as the CLI.

1. Choose **Prepare export**, then **Download ZIP** for all local modules in the
   current workspace. To export particular modules, select their listing rows and
   choose **Export DSL files**. Child modules, required table templates and the
   palettes the vars of either name travel with the selected module trees. The full
   export has every local palette and container.
2. Unzip the bundle, edit its `.exs`, `.heex` or `.liquid` files, and zip them
   together with `modules.lock.json`. Files may be at the archive root or inside
   one enclosing folder. Keep the baseline with your edits.
3. Upload the ZIP under **Import definitions** and choose **Preview import**.
   The preview lists creates, updates, unchanged definitions, conflicts and
   required migrations. Expand a definition to inspect current and imported
   values and the affected block/entry counts. Preview and cancellation do not
   write definitions.
4. Choose **Apply import** after reviewing the changes. Conflicts and required
   migrations disable this action. The server rechecks permissions and the
   baseline at apply time, including changes made after opening the preview.
5. Choose **Download updated ZIP** after a successful import. This preserves
   the uploaded source, comments and templates, and advances the baseline. Use
   this updated bundle for your next edit; the browser cannot update your original
   local ZIP in place. The result also reports refresh failures and offers
   **Retry refresh** without reimporting definitions.

For another installation or tenant environment, expand **Importing into another
site?** and enter a JSON object mapping external tokens to destination record
IDs (see [Media and content references](#media-and-content-references)). Missing
mappings are reported before a plan can be applied. The modal identifies the
current workspace; it does not switch the active site or environment.

ZIP uploads are limited to 5 MB compressed, 20 MB expanded and 500 entries.
Only definitions, templates and the baseline lockfile are accepted; archive
traversal and overlapping paths are rejected. macOS `.DS_Store` and `__MACOSX`
metadata are ignored. A disconnected/reloaded page requires a new upload and
preview. Temporary files are removed after reading; uploaded contents and the
preview are held only in the current LiveView session.

The **Import modules** and **Export modules** actions create copies using the
legacy encoded format. Use the DSL actions to update existing module
identities.

## Export, edit, inspect, import

Run the framework upgrade migrations first. Migration 172 adds and backfills
stable UIDs for table templates, in public and existing tenant schemas.

<!-- usage-rules:start topic="module-definitions" -->

From your Brando application's directory:

```sh
mix brando.modules export --out priv/modules --user 1
# Edit the .exs definitions and .heex / .liquid templates.
mix brando.modules import --from priv/modules --user 1 --dry-run
mix brando.modules import --from priv/modules --user 1
```

`--user` is an active account ID. Commands use that account's normal permissions;
being able to run Mix does not implicitly select a system actor. An export needs
export access to the selected modules, table templates, palettes and containers.
A full export leaves out the palettes and containers the account may not export,
unless an exported module, table template or container names one: that export is
refused, naming both. Imports need create or
update access to each definition, and read access to referenced media/content.

Tenant applications must supply both selectors on every command:

```sh
mix brando.modules export --out priv/modules \
  --user 1 --site acme --environment staging
mix brando.modules import --from priv/modules --dry-run \
  --user 1 --site acme --environment staging
```

There is no implicit live-environment default. The command restores the previous
tenant context on success or failure.

An import re-renders the entries that use the changed modules, and the command
waits until they have rendered before it returns, printing its progress. With
no server running, its own Oban queue renders them; with one running, either
can. It exits non-zero, naming the entries, when a render fails or when
`--timeout SECONDS` (default 600) passes first. `--no-wait` leaves the renders
queued for the running server and says how many: the command then runs no
queue of its own, and without a server they wait until one starts. `refresh`
and `resolve --apply` take the same options.

<!-- usage-rules:end -->

Export requires a **new directory**. It writes:

- One `.exs` file per module or table template, named `<namespace>/<name>.exs`
  in the admin language (`default_admin_language`), `tables/<name>.exs` for
  table templates, and `palettes/<name>.exs` and `containers/<name>.exs`. A child module goes in a folder beside its parent,
  `<namespace>/<parent>/<child>.exs`, whatever its own namespace. Definitions
  that would share a name get a short UID digest appended. The Elixir module
  name follows the path, e.g. `BrandoDefinitions.Sections.Hero`.
- One adjacent `.heex` or `.liquid` file per module and container, preserving its
  source bytes.
- `modules.lock.json`, containing the format version, source scope, definition
  digests and external reference bindings. No database credentials are included.

Names are only for people. Identity is the `uid` inside each file, so you can
rename files and move them between folders; keep each `template_file` path,
which is relative to its `.exs` file, pointing at the template.

Use repeatable `--uid UID` on export to select module trees. Selecting a child
includes its root, siblings, descendants and required table templates. This
prevents a partial export from accidentally detaching an existing child.

Commit the DSL, templates and lockfile together. After a successful import the
CLI updates the lockfile to the applied baseline, leaving authored source alone.
That baseline lets you make another edit and import again. A dry run changes
neither database definitions nor files.

### Importing on save in development

`Brando.Content.Definition.Watcher` runs the import whenever a definition or
template in the directory changes:

```elixir
# config/dev.exs
config :brando, Brando.Content.Definition.Watcher,
  path: "priv/modules",
  user_id: 1
```

Tenant applications also set `site:` and `environment:`. The directory must
exist (export it first), and `FileSystem` must be loaded, which Phoenix apps get
in dev through `phoenix_live_reload`. Each save plans the whole directory: a
clean plan is applied and the lockfile advances; conflicts and required
migrations are logged and nothing is written; an unchanged save does nothing.
It applies without a preview, so never configure it in production.

While it runs, the admin shows which modules have a file: a marker with the
path in the module listing, and a notice in the module editor. Both warn when
the module changed in the admin after the file was imported (the file's next
save would be refused), when both sides changed, or when the file has changes
that are not imported. Set `PLUG_EDITOR` (as for Phoenix's error pages, e.g.
`vscode://file/__FILE__:__LINE__`) to link the path to your editor.

## Applying a release's definitions

A site's release ships its `priv/modules`, the same files the watcher imports
in development. Production applies them from there, after someone has
reviewed what they change, without moving a database or retyping a template
into the admin.

<!-- usage-rules:start topic="module-definitions" -->

```elixir
# config/config.exs (a new installation has it in config/brando.exs)
config :brando, Brando.Content.Definitions, release_path: "priv/modules"
```

<!-- usage-rules:end -->

A relative path is in the application's `priv` as the release has it
(`Application.app_dir/2`). Without `release_path`, none of this runs. With
`tenancy_mode: :multi`, write `{site_key}` where the site's key goes
(`"priv/modules/{site_key}"`); a site without that directory has no release
definitions. Without it, every site's environments are planned against the
same directory. With `:single`, every environment of the site is.

### Each database's own baseline

The lockfile describes the database the files were last imported into, which
is the developer's. Each database instead records, in
`content_definition_applies`, every definition applied to it from files: by a
release, `mix brando.modules import`, the admin's ZIP import or the watcher.
A release's definitions are planned against the latest record:

| Action | When |
| --- | --- |
| `update` | The files changed, and the database still equals what was last applied here. |
| `create` | The module doesn't exist here. |
| `noop` | The database already equals the files, or only the admin changed it since the last apply: that change stays. |
| `conflict` | The files changed, and the module was also changed in the admin since the last apply. The plan names who changed it and when, and the release and account of the last apply. |
| `migration_required` | As for any import. |

A definition with no record whose database copy equals the files is recorded
as applied (an adoption), when the release is planned. One that differs is a
conflict, "never applied from files", and nothing applies it until the
operator names it with `--replace UID` (`replace: ["uid"]`): its database copy
is then replaced with the release's, and the record says so. `replace` never
overrides a conflict on a definition applied here. A definition deleted here
after it was applied is a conflict too, which `replace` creates again; one in
the trash stays a conflict until it is restored. A conflict on a definition
applied here is settled by keeping the version here (`Release.keep_here/2`,
recorded as `kept`: the release's file waits no longer, and stays out of date
until a developer exports the module and commits it) or by taking the
release's (`discard: ["uid"]`, recorded as `replaced`). The record of each
apply keeps the definition it replaced, and the one it wrote.

The admin's ZIP import and `mix brando.modules import` use the same records
when the bundle's lockfile was written for another database, or the bundle
has none: an update development already imported is an update here, not a
conflict. Without a record, the lockfile's baseline counts when the database
equals it.

### Who sees what waits

Superusers review and apply a release's definitions. With groups
authorization, so may a group granted **Release module definitions · Apply**
(`brando.module_definitions.apply`): what they write is the release's code,
or what an apply replaced, never their own, so it isn't a superuser's alone as
module code is. No preset grants it.

On a node that serves, a few seconds after boot, Brando plans the release's
definitions against every environment in the background. Nothing is applied
at boot. With blue/green deploys the old release keeps serving while the new
one boots, and someone reviews the changes first. The result is kept with the
release's and the database's digests.

Only the environment that changed is planned again: when a module or table
template is saved or deleted, definitions are applied or imported, or the
environment is created, copied over or restored from an archive. A burst of
changes, such as a ZIP import or several saves in a row, is planned once,
half a second after the last (five seconds at most). The node that made the
change plans and sends the result to the other nodes, which keep it without
planning (`Brando.CacheSync`); a node running another release plans for
itself.

When anything isn't a `noop`, the dashboard tells them how many module
changes the release has that aren't applied yet, with a link to **Block
modules → Release changes**. Block modules marks each module that differs:
changed in this release, changed here since the release's version was
applied, both, or never applied from the release.

### Review and apply in the admin

**Block modules → Release changes** lists the release's definitions that
differ from this environment's, one row per module tree (a module with its
children and the table templates it uses), container (with its palette) or
palette, and a summary: the release, the
changes by action and by kind (`ModuleDiff` class) and the entries they
re-render. Each row has four tabs:

- **Template**: the template's diff, highlighted, or the definition's when
  only its fields change.
- **Refs & vars**: what changes in the refs, vars and fields, and what that
  does to the blocks that use them. Changed asset bindings show their previous
  and incoming identifiers.
- **Entries**: the entries that use the tree, with their type, language,
  status and links, searchable and sortable.
- **Preview**: an entry's page as it is and with the release's modules,
  side by side in the browser, at mobile, tablet or desktop width. The
  blocks that differ are outlined in both (**Mark changes** turns that off),
  **Full screen** gives the pair the whole window, and **Share preview**
  copies a shared preview link of the proposed page.

A container's or palette's row has **Template** (the container's template,
or the definition with a palette's colours) and **Entries**: Verify and
Preview render the release's modules, and leave containers and palettes as
they are here.

**Verify** (per tree, or **Verify all**) is a dry run: every affected entry
is rendered with the release's definitions, in the background on the node
that serves the page, and nothing is written. Each entry renders with
changes, renders the same, or fails, with the error and the block. **HTML
diff** shows each block's rendered HTML both ways. A run can be cancelled,
and the next one keeps what it found for the entries it doesn't render.

The rows that are ready are checked; one **Apply N changes** covers them.
Some need something first:

- **Conflict** (changed here and in the release): a three-way view of the
  version last applied, the one edited here (who and when) and the
  release's. **Keep the version edited here** leaves the module out and
  records the release's file as applied. Brando saves all these choices
  together with the selected changes. If the apply is refused or rolls back,
  the conflicts still wait. **Revert** leaves the choices in place.
  Block modules marks the file out of date until a developer exports the
  module (**Block modules → Export**, or `mix brando.modules export`) and
  commits it to `priv/modules`. **Use the release's version** replaces the
  edit, which the apply's record keeps.
- **Never applied** from files: **Replace with the release's version**.
- **Needs a migration**: shown, locked, with what blocks it.

Each choice applies to the versions you reviewed. If the files, the local
edit or another operator’s decision changes the conflict, review it again.
If you only keep local edits or there are no changes left to apply,
the previous apply keeps its **Revert** options.

A row that removes a ref or var is ready, and says how many blocks hold a
value for it: they keep the values after the apply, and the applied module's
row links to **Resolve blocks**
([Removing a ref or var](#removing-a-ref-or-var)).

If Brando cannot confirm whether the database saved the changes, reload
**Release changes** and check what still waits before trying again. A failed
refresh after the database saved the changes leaves them in place.

The confirmation repeats what the apply covers, the entries it re-renders,
what it leaves out, and the entries that failed in Verify. When the apply
removes refs or vars that blocks hold a value for, it has one box, unticked
each time it opens: **Also drop the values N blocks hold in the removed refs
and vars**. Ticked, the apply deletes those values in its own transaction,
as **Resolve blocks** would drop them, so the blocks end on the module's
version: each entry gets a revision before and after, Activity records the
drop on the entries and the module, and editors with an entry open see the
blocks without them. The apply keeps every value it drops, whole, for
Revert. The right to apply is all it asks for; it doesn't ask for the right
to edit each entry, as Resolve blocks does.

The box drops only the removals no `renamed_from` in the release names as
its source, held under the type the module defines (a value an older change
left is not this apply's), in blocks of this site's own modules. Under the
box the dialog lists, per module, the refs and vars it drops values of, and
says what it leaves for **Resolve blocks** instead:

- the modules of a tree whose apply Revert couldn't undo: the reverse needs
  a migration (the apply adds a child, for one), or a module of the tree
  moves values under renamed keys;
- a ref whose slot holds blocks or footnotes;
- all the values, with the box disabled, if dropping them alongside the
  selected renames would affect more than 1,000 entries or 3,000 blocks.

Editors' saves wait for both operations, so they share one limit. Renames
take priority. The limit counts each affected block and each entry once,
even when one block on a page has a value to move and another has a value
to drop. Only renames that move values in this apply count. At exactly
1,000 entries and 3,000 blocks you can do both.

For example, if 800 pages need renames and 400 other pages have values to
drop, the dialog disables the box. Apply the renames on all 800 pages,
then use **Resolve blocks** to drop the values on the other 400. The apply
never drops just part of the selection.

The apply checks again under lock. If you ticked the box and the refs or
vars to drop changed, or the selection now exceeds the limit, nothing is
applied. After a refusal or rollback, review the new block count before
ticking the box again. If Brando cannot refresh the count, reopen the
dialog when the database is available. If someone else already applied
the changes and kept the values, use **Resolve blocks** to remove them.

After the apply, a banner follows the renders until every entry has
rendered, and names those that failed. It then counts the blocks in the
applied modules that still hold values the module no longer defines, with
**Resolve blocks** beside Keep and Revert: to the module's blocks, or to the
list of modules when several have them. Activity records the apply with the
release version.

While any module on the site has such blocks, a notice above the review
counts them and links to **Resolve blocks** the same way, whichever apply or
module save left them (those of an apply's modules are in its banner until
it is kept or reverted); it goes once they are resolved. A block that is only
behind its module's version, with nothing left over, does not count.

**Keep** and **Revert** wait for the renders. Revert applies again the
definitions the apply replaced, through the same plan and apply, and
re-renders their entries; a module edited here after the apply is left as
it is and listed as a conflict, and a module the apply created stays. The
banner names the definitions a conflict or a migration also prevents reverting.
Independent definitions can still be reverted. An
apply can be reverted, with no time limit, until someone keeps it or the
next release apply confirms it. Each environment has its own applies.

The banner of an apply that dropped values says how many blocks they were
in. Revert puts them back for each module it restores, before the blocks
sync with the restored definition, and says how many values went back and
how many didn't, and why: a block deleted since, a block now of another
module, or a key that holds a value again (a scheduled version published
since brings back the blocks as they were saved, the dropped values with
them, as leftovers, and Revert leaves those). Each block gets every value it
held for a key, with a new uid for a ref whose uid was taken since, and
without what the value pointed at that was deleted since (an image, a form,
a link's entry, a palette). A module Revert leaves as it is keeps its
dropped values with the apply's record, and the message counts the blocks.
Keep, or the next release apply, deletes the values the apply kept.

### Review and apply on the server

<!-- usage-rules:start topic="module-definitions" -->

In a release, without Mix, `rpc` runs on the running node:

```sh
# What waits in each environment: counts by action and kind of change,
# the entries affected, and conflicts with who and when
bin/my_app rpc 'Brando.Content.Definitions.Release.status()'

# Apply module trees by UID (children and table templates go with them),
# or :all; --replace's counterpart is replace:, and discard: takes the
# release's version over an edit made here
bin/my_app rpc 'Brando.Content.Definitions.Release.apply!(["acme-hero"], user: 1)'
bin/my_app rpc 'Brando.Content.Definitions.Release.apply!(:all, user: 1)'
```

Each apply is a batch that can be kept or reverted
(`Brando.Content.Definitions.Release.Batches.keep/2` and `revert/2`, as the
admin's banner does) until the next apply confirms it.

In development, against the development database:

```sh
mix brando.modules plan --release --user 1
mix brando.modules apply --release --uid acme-hero --user 1
mix brando.modules apply --release --all --replace acme-card --user 1
```

<!-- usage-rules:end -->

Tenant applications pass `site: "acme", environment: "production"` (or
`--site` and `--environment`); `status/1` without them reports every
environment, and `apply!/2` needs them. `user:` is an active account that may apply
release definitions (a superuser, or with groups a member granted
`brando.module_definitions.apply`). Its ID is the record's `applied_by`. Apply refuses,
writing nothing, while a selected definition is a conflict or needs a
migration; `:all` names them, so they can be left out or resolved. Media and
content tokens an earlier apply bound here are reused; map new ones with
`references:` (`--references FILE`), as for an import. After applying, `apply!/2` waits until every entry that uses a changed
module has rendered again, on whichever node runs the jobs, printing its
progress (`timeout:` in milliseconds, 10 minutes by default; `wait: false`, or
`--no-wait`, leaves the renders queued for the running server). `status/1` and
`apply!/2` raise when they fail, a render fails or the timeout passes, so
`rpc` exits with a non-zero status; changes waiting are not a failure.

A deploy can say what waits, one line per environment:

```sh
bin/my_app rpc 'Brando.Content.Definitions.Release.status(format: :line)'
# 3 module changes waiting in release 1.4.0: https://example.com/admin/config/content/modules
```

`Brando.Content.Definitions.Release.plan/1` and `apply/2` return the same data
without printing: the plan with each definition's action, state, diff,
`ModuleDiff` class and affected blocks and entries, the counts, and the last
apply and admin edit. The apply's record and its definition writes share a
transaction.

<!-- usage-rules:start topic="module-definitions" -->

## Authoring a definition

```elixir
defmodule MySite.Definitions.Hero do
  use Brando.Content.Definition

  uid "acme-hero"
  name en: "Hero", no: "Topp"
  namespace en: "Sections"
  help_text en: "An introductory section"
  class "hero"

  refs do
    ref :heading, :header do
      description "Headline"
      config level: 1, placeholder: "Write a headline"
      default text: "Welcome"
    end
  end

  vars do
    var :theme, :select do
      label %{"en" => "Theme", "no" => "Tema"}
      default "light"
      options [{"Light", "light"}, {"Dark", "dark"}]
      placement :config
      width :half
      new_row true
    end

    var :show_intro, :boolean do
      label "Show introduction"
      default true
    end
  end

  template_file :heex, "hero.heex"
end
```

<!-- usage-rules:end -->

A var's `label` is what editors see above the field. Give it per admin
language as a map, as for `name`; editors see their own language, then the
default language, then any. A plain string, as in `show_intro`, is read as the
default language. Export always writes the map. `instructions` work the same
way. A select's `options` take the
same: `{"Light", "light"}` is a label in the default language, and
`%{"label" => %{"en" => "Light", "no" => "Lys"}, "value" => "light"}` gives
both.

<!-- usage-rules:start topic="module-definitions" -->

With `hero.heex` beside it:

```heex
<section class={["hero", @theme]}>
  <.ref block={@block} ref={:heading} />
  <p :if={@show_intro}>Explore our work.</p>
</section>
```

Exactly one template is required. Use `template_file :liquid, "hero.liquid"`
for Liquid, or an inline literal such as
`template :liquid, "<h1>{{ title }}</h1>"`. Relative template paths must stay
inside the definition directory; symlinks are rejected. Liquid prints values
without escaping them: see
[Writing templates safely](block_editor.md#writing-templates-safely).

The file reader accepts one `defmodule` per `.exs` file, literal values, DSL
declarations and `use Brando.Content.Definition`. Maps, keyword lists, lists,
atoms, strings, numbers and raw string sigils are supported. Functions, module
attributes, loops, arbitrary `use` statements and expressions such as
`System.get_env/1` are rejected by the reader. It does not evaluate the files.
HEEx templates remain trusted server-side code, just like templates edited in
the admin: planning compiles them, and rendering executes their expressions.
Planning or applying modules takes a superuser (or `:system`). Only import
definitions and templates from trusted authors.

<!-- usage-rules:end -->

### Metadata and identity

`uid` identifies the module lineage, independently of the Elixir module name,
filename, translated display name or namespace. Keep it when updating an
existing module. `name`, `namespace` and `help_text` use locale maps or keyword
lists. Other declarations are `class`, `svg`, `color`, `write_with_ai`,
`multi`, `media_drop` (see [Children and table templates](#children-and-table-templates)),
`sequence`, `datasource`, `datasource_module`, `datasource_type` and
`datasource_query`. Datasource configuration uses the same values as the
admin. `write_with_ai true` offers Write with AI in the module's text blocks;
left out, it is off.

Export preserves module UIDs and definition-ref UIDs. Existing vars match by
`key`; their database IDs remain local. Versions are managed by import and are
not authored in the DSL. Changed modules advance once; unchanged modules retain
their version and timestamps. Versions are migration markers, not immutable
rendering snapshots.

A newly authored ref may omit its UID: it is derived deterministically from the
module UID and ref name. Export makes that UID explicit. Keep it on subsequent
edits. To install a separate copy, use the admin copy workflow or author
new module, ref and table-template identities throughout the copied tree.
Changing only the module UID while retaining another module's ref UIDs is rejected.

### Translations in Liquid modules

<!-- usage-rules:start topic="module-definitions" -->

A `translations` section gives a module its own strings. Each `text` takes
a key and a keyword list of content languages. For example, a newsletter
can use the same text as the placeholder and the accessible name of a field.

```elixir
translations do
  text "email", en: "Your email", no: "Din e-post"
  text "submit", en: "Sign me up", no: "Meld meg på"

  text "greeting",
    en: "Welcome to %{company}, %{name}!",
    no: "Hei, %{name}! Velkommen til %{company}."
end

template_file :liquid, "newsletter.liquid"
```

In `newsletter.liquid`, use `t.key` directly for a fixed string. For a
sentence with placeholders, pass each value by name to `interpolate` as
the first filter.

```liquid
<p>{{ t.greeting | interpolate: name: entry.title, company: identity.name }}</p>
<input type="email" placeholder="{{ t.email }}" aria-label="{{ t.email }}">
<button type="submit">{{ t.submit }}</button>
```

The entry's language selects the text, with the site's default language
as fallback. The editor's language has no effect. A child module has its
own dictionary, even when its parent uses the same key. A module without
translations may use a var named `t`. Declaring both is an error. A module
with translations requires a Liquid template. Remove the dictionary and
its references before switching to HEEx.
The inline tag `{% t no 'Hei' %}` also works alongside a dictionary.

Use Liquid identifiers for keys and placeholder names. Each language can
reorder and repeat placeholders. Brando substitutes values once, so a
name containing `%{company}` stays that way. Strings and values print as
escaped text, including in double-quoted attributes. Markup and Liquid
inside them stay literal. No extra `escape` filter is needed. A field such
as `entry.title` keeps the characters it prints directly, including a soft
hyphen written as `&shy;`. A quoted Liquid argument and the translation
itself keep `&shy;` as literal text.

A fixed string also works as a tag argument, for example
`{% picture entry.cover { alt: t.cover_alt } %}`. The inline editor shows
direct outputs such as `{{ t['email'] }}` and named interpolation using
the current block, its refs and the entry. Both `entry.title` and
`entry['title']` follow edits. After a move, `block.sequence` gives the
zero-based position, including through `block[field_name]` when the field
name is `sequence`. A multi-module child's `forloop.index` counts from
one. Use live preview for control flow, datasource results and project
filters.

The file reader and compiled definitions check for duplicate keys or
languages, empty or missing translations for the site's languages, and
different sets of placeholder names. They check direct references such
as `t.greeting` for unknown keys and missing named arguments. If a
required value is `nil` or cannot be printed, Live Preview and frontend
edit mode leave the interpolation blank until the value is usable. For
a header ref, pass its text (`refs.h1.data.data.text`). On save or a
background render, the error names the argument, key and language and
the entry keeps its previous HTML.

Export writes the dictionary back into the module's `.exs` file. After
adding a site language, export still works. Fill in the new language
before importing. A translation-only edit appears as a render change
in the plan. Import, the development watcher and release apply advance
the module version and queue the entries that use it for rendering.

<!-- usage-rules:end -->

### Refs: settings and initial content

<!-- usage-rules:start topic="module-definitions" -->

`ref :name, :type` declares a normal content ref. Available types include
`:header`, `:text`, `:picture`, `:media`, `:video`, `:gallery`, `:file`, `:blocks`,
`:html`, `:markdown`, `:markdown_source`, `:svg`, `:map`, `:input` and `:comment`.

<!-- usage-rules:end -->

`config` and `default` are maps of the ref type's persisted data fields. They
must not declare the same field twice. Together they describe the complete
initial ref data. Export places fields protected by the block type, such as a
header's `text`, in `default`, and other fields in `config`. Those labels do not
override Brando's synchronization rules: each block type still decides which
editor values survive a definition update
([What a module save changes in a block](#what-a-module-save-changes-in-a-block)).

Refs also support `uid`, `description`, `active`, `collapsed` and `assets`.
Declaration order determines ref order. A blocks ref can declare
`config module_set: "all"`; the owned block subtree remains entry content and is
not exported with its definition.

Nested media templates use the same field names as the embedded schemas:

```elixir
refs do
  ref :visual, :media do
    config %{
      available_blocks: ["picture", "gallery"],
      template_picture: %{placeholder: "dominant_color", formats: ["webp"]},
      template_gallery: %{display: "grid", allowed_types: ["image"]}
    }
  end
end
```

An HTML ref's template, parameters and default values are protected
fields, so they go in `default`
([HTML refs](block_editor.md#html-refs)):

```elixir
refs do
  ref :embed, :html do
    default %{
      "text" => ~s(<div data-checkin="{{ checkin_id }}"></div>),
      "params" => [%{"key" => "checkin_id", "label" => "Check-in ID", "type" => "id"}],
      "values" => %{}
    }
  end
end
```

`available_blocks` takes `"picture"`, `"video"`, `"gallery"`, `"svg"` and
`"file"`, each with its own `template_*`. A file in a media slot is an
ordinary file ref: `{% ref refs.visual %}` renders the download link. To show
some files another way (play a Lottie animation, embed a PDF), declare the
slot with `headless_ref` and decide in the template:

```liquid
{% headless_ref refs.visual %}
{% if refs.visual.data.type == "file" %}
  <canvas data-animation="{{ refs.visual.file | media_url }}"></canvas>
{% else %}
  {% ref refs.visual %}
{% endif %}
```

The declaration is what gives the ref its slot in the block editor: a
`{% ref %}` inside `{% if %}` alone gets none.

Unknown settings and unsupported ref types fail validation. Export includes default and nil values so a later schema
default cannot quietly change an existing definition.

<!-- usage-rules:start topic="module-definitions" -->

A ref appears in the block editor where the template renders it
(`<.ref block={@block} ref={:note} />`, `{% ref refs.note %}`); a ref the
template never places isn't editable. This holds for a `:comment` ref too:
it renders nothing on the site, but still has to be placed to be written in
the editor.

### Vars: values, controls and layout

The DSL supports the schema's var types: `:boolean`, `:string`, `:text`,
`:rich_text`, `:image`, `:video`, `:gallery`, `:datetime`, `:color`, `:select`,
`:file`, `:link` and `:date`. A file that says `:html` reads as `:rich_text`, and
is written as `:rich_text` on its next export. Values retain the same
representation as in the admin; for example, date/datetime values use strings,
and a `:rich_text` default is sanitized rich text. `default` writes
`value_boolean` for booleans, an asset token for media vars, and `value` for the
remaining types.

Use `label`, `placeholder`, `instructions` and `options` for controls.
`label` and `instructions` (the help text editors see under the field) take a
string or a per-language map, `%{"en" => "Keep it short", "no" => "Hold den kort"}`;
`placeholder` takes a string. Options
accept `{label, value}` pairs or maps with `label` and `value`. Layout declarations
are `width` (`:full`, `:half`, `:third`, `:fourth`, `:auto`, `:fill`), `new_row`
and `placement` (`:content`, `:config`, `:hidden`). Var order is declaration order.
HEEx's reserved assign names cannot be used as var keys, and no two vars of a
module or a table template can have the same key.

A `:link` var can point at an entry of any status. A template that loads that
entry (`{% assign e = card.identifier | get_entry %}`) gets it on the site only
while it is published, and in live preview whatever its status; publishing,
unpublishing or deleting the entry renders the pages that link to it again,
its own included
([Liquid tags and context](block_editor.md#liquid-tags-and-context)). Its
status reads as text, so `{% if e.status == "draft" %}` marks one in live
preview that is not out yet.

<!-- usage-rules:end -->

Additional persisted var settings belong in `settings`, for example:

```elixir
var :website, :link do
  label "Website"
  default "https://example.com"
  settings link_text: "Visit", link_type: :url,
    link_target_blank: true, link_allow_custom_text: false
end
```

This also covers color picker/opacity flags, media config targets, gallery
allowed types and link identifier schema restrictions. Export emits all of them.
`link_default_type: :identifier` opens an empty link's dialog on Content
instead of URL (`:url`, the default); a link the editor has set keeps its own
type, and the editor can still switch tabs.

<!-- usage-rules:start topic="module-definitions" -->

### Var layout

The block editor lays out a block's vars in rows of twelve units, in
declaration order. `width` is the share of a row a var takes: `:full` (12
units, the default), `:half` (6), `:third` (4) or `:fourth` (3); `:auto` is as
wide as its control and `:fill` takes what the row has left. A var joins the
row before it when it fits there, up to four vars a row, and starts a new row
otherwise. `new_row true` starts a new row even when the var would fit.

A var without `width` is full width, so it has a row of its own. Leave text and
rich-text vars that way: a one-line field beside a multi-line one is hard to
read. Give short controls such as selects, colours and booleans a width to put
them side by side:

```elixir
vars do
  var :heading, :string do
    label "Heading"
  end

  var :size, :select do
    label "Size"
    width :third
    options [{"Small", "small"}, {"Large", "large"}]
  end

  var :align, :select do
    label "Alignment"
    width :third
    options [{"Left", "left"}, {"Centre", "centre"}]
  end

  var :tone, :select do
    label "Tone"
    width :third
    options [{"Light", "light"}, {"Dark", "dark"}]
  end

  var :intro, :text do
    label "Introduction"
  end
end
```

The heading takes the first row, the three selects share the second, and the
introduction takes the third. Vars with `placement :config` are laid out the
same way in the block's configuration dialog. In the module editor, the Editor
layout panel shows these rows: drag vars between rows and set their widths
there.

<!-- usage-rules:end -->

<!-- usage-rules:start topic="module-definitions" -->

### When a definition is invalid

An import, a dry run, the development watcher, a ZIP import in the admin and the
release review all read the files the same way, and refuse a bundle with an
invalid definition. Each problem is one line: the file (relative to the
application, or within the ZIP), the var or ref, the field, what it takes and
what it got:

```text
priv/modules/sections/hero.exs: var "theme": width must be one of full, half, third, fourth, auto, fill (got "huge")
priv/modules/sections/hero.exs: var "theme": placeholder must be a string (got a map)
priv/modules/sections/hero.exs: ref "embed": params[0].key is required
```

A problem found when planning against the database, with no file to name,
names the definition instead: `module "hero-test": var "theme": …`.

<!-- usage-rules:end -->

## Children and table templates

Define dependencies in separate `.exs` files within the same directory tree.
Reference their UID, or their Elixir module name. For example, a multi module
can include:

```elixir
multi true

children do
  child MySite.Definitions.Card
  child "acme-quote"
end
```

Every child must exist in the bundle, may have only one parent, and cannot form
a cycle. Child declaration order controls child order. All definitions in the
bundle are planned and persisted in dependency order in one transaction.

`media_drop` makes each image or video dropped on the module's blocks a new
entry of one of its children, with the file in one of that child's refs
([Dropping media on a multi module](block_editor.md#dropping-media-on-a-multi-module)):

```elixir
multi true
media_drop child: "acme-image-card", ref: :picture

children do
  child "acme-image-card"
  child "acme-quote"
end
```

`child` is the UID or the Elixir module name of one of the module's children,
and `ref` names a `:media`, `:picture` or `:video` ref of that child. Anything
else is refused, naming the module and what is wrong. Left out, files dropped
on the module's blocks make no entries. A stored setting that no longer fits
the module's children is left out of an export, so importing the export
changes nothing.

A table template uses the same var declarations for columns:

```elixir
defmodule MySite.Definitions.Prices do
  use Brando.Content.Definition
  kind :table_template
  uid "acme-prices"
  name "Prices"

  vars do
    var :description, :string do
      label "Description"
    end
    var :price, :string do
      label "Price"
      width :third
    end
  end
end
```

The consuming module declares `table_template MySite.Definitions.Prices`.
Table templates match by UID, so two different templates may share a display
name. Table row values belong to entries and are never definition data.

## Palettes and containers

A palette and a container are definitions with `kind :palette` and
`kind :container`. They have a `uid`, are exported, planned and imported with
the modules, and take part in the lockfile, the admin's ZIP, the watcher and
a release's Release changes as modules do:

```elixir
defmodule MySite.Definitions.Palettes.Paper do
  use Brando.Content.Definition

  kind :palette
  uid "acme-palette-paper"
  name "Paper"
  namespace "site"
  key "paper"

  colors do
    color :background, "#fff9f4" do
      name "Background"
      instructions "Behind the text"
    end

    color :foreground, "#000000" do
      name "Text"
    end
  end
end
```

```elixir
defmodule MySite.Definitions.Containers.Tinted do
  use Brando.Content.Definition

  kind :container
  uid "acme-container-tinted"
  name "Tinted section"
  namespace "Sections"
  palette "acme-palette-paper"

  template :liquid, ~S(<section b-section="site-paper">{{ content }}</section>)
end
```

A palette declares `name`, `namespace`, `key`, `global` and `instructions`,
and its colours: each a key and a value, with a `name` (required) and
`instructions`. A palette's colours apply under
`[b-section="<namespace>-<key>"]` in the palette CSS, or with `global true`
as `--palette-<namespace>-<key>-<colour>` on `:root`. A container declares
`name`, `namespace`, `help_text`, one template (`template_file` or
`template`, `{{ content }}` in Liquid and `@content` in HEEx), and the
palette settings of its form: `palette` (its default palette, by uid or
module name), `allow_custom_palette` and `palette_namespace`. Names are plain
strings, as the admin stores them. A Liquid container template is given
`{{ content }}` and nothing else: write the palette's section attribute into
it, as above, for the palette CSS to apply. Status and order are each
environment's own: a palette an import creates is published.

A var that points at a palette names it by uid, `assets palette:
"acme-palette-paper"`, which export writes for every palette here.
A file written before names it by a token mapped to an ID (`--references`),
which still imports.

An import writes palettes first, then containers, then table templates and
modules, so a container or a var can point at a palette the same import
creates. A container whose palette is neither in the files nor here is
refused when planning, by name; a palette in the trash doesn't count: against
the lockfile that refuses the plan, and against the database (a release, a
revert, files without a lockfile for this database) the container is a
conflict until the palette is restored, so a revert lists it with the others. A
container whose default palette is in the trash here is exported without
one, and the export (the admin's and `mix brando.modules export`) and the
plan name that palette: an import of the file keeps the link, so restoring
the palette restores the container's default.
Selecting a container brings its palette, and selecting a module brings the
palettes its vars and its table template's vars name (`--uid`, `select:`, a
release apply), so a selection
whose palette is a conflict is refused.

An update replaces a palette's colours as a set, the definition being the
whole palette, and the plan names each colour it removes; CSS that reads one
is yours to change. Blocks keep pointing at their container and palette, and
keep their own palette choice. The palette CSS is rebuilt and the entries
that use the palette or the container are rendered again, as after a save in
the admin; `refresh` retries that for a palette or container UID too. A
container's HEEx is code, as a module's: only a superuser (or `:system`)
plans or applies one. A shared-library override is neither exported nor
imported over, and keeps its source. A palette or container made local from
the shared library gets a uid of its own, kept when it takes a library update;
its source relates it to the library entry.

An import does not update a palette's or container's admin form that is open:
reload it to see the imported version before you save it.

Palettes and containers saved in the admin get a uid of their own. The
`brando_245` upgrade migration gives existing ones a uid derived from what
two environments seeded alike share, `palette-<namespace>-<key>` and
`container-<namespace>-<name>`, so the first import of one environment's
files into the other adopts its rows instead of creating copies; a derived
uid another definition of any kind has gets `-2`, `-3`, …. That suffix is
each environment's own: when only one environment has a module or table
template with the derived uid, its palette or container gets `-2` and the
other's does not, so the first import of one's files creates a copy in the
other instead of adopting it. Give it the same uid in both environments
before that first export. Within one
bundle, and here, a uid belongs to one kind, the trash included: a palette
is refused the uid of a module in the trash, which a restore would bring
back.

## Media and content references

Media files and referenced records are not bundled or uploaded. A definition's
`assets` uses typed tokens instead of local foreign keys:

```elixir
ref :cover, :picture do
  assets image: "cover-photo"
end

var :logo, :image do
  label "Logo"
  default "brand-logo"
end
```

Export records the source bindings in the lockfile. Reimport into the same
installation and environment can reuse them. For a different destination, or
newly authored tokens, provide a JSON mapping:

```json
{"cover-photo": 42, "brand-logo": 81}
```

```sh
mix brando.modules import --from priv/modules --user 1 \
  --references destination-references.json --dry-run
```

Use the same mapping on the real import. All referenced records must exist in
the selected destination and be readable by the actor. Equal numeric IDs in
two environments are never assumed to refer to the same asset. Ref assets
support image, file, video and gallery; var assets additionally support palette
and identifier. Gallery-object override IDs are exported as typed tokens too.
Keep token names stable while editing. To replace an asset in the same destination,
use a new token with a new mapping; rebinding an existing token is rejected so its
baseline meaning cannot change.

Markdown-source refs use typed tokens for their source and pinned/review version:

```elixir
ref :document, :markdown_source do
  default source_id: "product-docs", policy: :pinned, version_id: "product-docs-v1"
end
```

Map both tokens to destination records with `--references`, just like asset
tokens. Export records their `markdown_source` and `markdown_version` kinds in
the lockfile. Import checks source-read and publication permissions, connection
availability, and that the mapped version belongs to the mapped source. Source
configuration, credentials and document contents are not included in the bundle.
Use a blank ref if editors should select the document themselves.

## Plans, conflicts and migrations

The plan lists each definition's action, changed fields, affected block count
and affected entry count:

| Action | Meaning |
| --- | --- |
| `create` | This UID does not exist in the target. |
| `noop` | The target already has this complete definition. |
| `update` | The baseline matches and the change can use existing synchronization. |
| `conflict` | The target changed since export, or an update has no baseline. |
| `migration_required` | The change would reinterpret content blocks hold; nothing applies it. |

The baseline is the lockfile's when it was written for the target's
database, and otherwise what was last applied to the target (see
[Each database's own baseline](#each-database-s-own-baseline)).

Changes to template source, metadata, ref configuration/defaults, var settings,
options/layout, added refs/vars and removed refs/vars can be applied. Existing
block values continue to follow Brando's protected-content rules. Planning
parses Liquid or compiles HEEx, but does not render every affected entry or
prove that all datasource/runtime expressions will succeed.

These need a migration: a retyped ref or var, a changed ref identity, moving
an existing child, removing a child definition, changing table columns, a
change to the module contract (engine, multi, datasource or table binding),
and a var added under a key that blocks still hold a leftover of another type
for. There is no force switch that silently deletes or reinterprets editor
content. Removing a top-level definition file does not delete its database
module.

### Removing a ref or var

Delete the `ref` or `var` from the file and import. The import is an
`update`, as the same edit saved in the admin is: the module no longer
defines the key, and nothing an editor typed is deleted. Each block that
holds a value for it keeps it as a leftover and stays on the older version
(see [Blocks left on an older version](#blocks-left-on-an-older-version)).
The block renders from the rows it holds, so a template that still names a
removed var (`{{ tagline }}`) keeps printing the editor's value until the
leftover is resolved: take it out of the template in the same change.
The plan counts the blocks that hold the key, not every block of the module,
and prints the command that drops it from them:

```
update module kulturslider: removes var link (5 of 13 blocks hold it, 3 entries)
  resolve: mix brando.modules resolve --uid kulturslider --user 1 --drop var:link --apply
```

Run it as printed once the import has run; a tenant application's line has
`--site` and `--environment`, and each value a shell would read is quoted.
It drops only the keys some block holds. When no block holds any of them,
there is no resolve line. The watcher logs the same two lines, and the
admin's ZIP import shows the count with a link to **Resolve blocks**. Until it runs, a revert of the import (or the same var added
back with the same type) gives the blocks their values back.

### Renaming a ref or var

Rename the key in the file and in the template, and name the old key with
`renamed_from`:

```elixir
vars do
  var :heading, :string do
    renamed_from "title"
    label "Heading"
  end
end

refs do
  ref :lead, :text do
    renamed_from "intro"
  end
end
```

The apply that removes `title` and adds `heading` moves each block's value
from the old key to the new one, in the same transaction as the definition:
the template never renders `heading`'s default in between. A ref's region
or footnotes move with it. The plan says what moves, in how many blocks and
entries, and the Release changes screen lists it under Ready to apply:

```
update module kulturslider: moves var title → heading in 12 blocks (8 entries)
```

The move is a change to entries made outside their editors, recorded as the
person who applied (the `--user` account for `mix brando.modules import`, the
operator for a release, also when they apply with the
`brando.module_definitions.apply` grant): a revision of each entry before
the apply and one after, however many of its modules move, and an Activity
record on each entry and module naming the release and the renames. Entries
in the trash move too. An entry whose schema keeps no revisions (a template)
moves without a restore point; the review screen counts them. A release
apply that moved values can't be reverted: keep it, or restore the entries'
revisions. The review screen says so for a module ready to apply, and for a
conflict once you choose the release's version.

The first version moves values that keep their type. The plan refuses
(`migration_required`, naming the blocks and the entries you may open) a
rename that also changes the type (rename in one release and change the type
in the next; when `resolve --map` converts the values, the refusal also
prints the command that moves them after an apply without `renamed_from`;
the command names any block whose value it can't convert, such as a text
with a line break becoming a string, and then changes nothing), a block whose stored value doesn't fit the new key (stored
under another type, or not one of a select's options), and a block that
already holds a value of its own under the new key, a leftover from an
older version of the module. A value that is empty or equal to the
definition's default gives way. The apply plans the moves again with the
blocks locked, and rolls back everything, definitions included, with
"content changed since you reviewed it" when a block changed since the plan.
An editor who saves one of those blocks at the same moment can make the
database stop the apply; nothing is applied, and you try again. Or the
database stops the editor's save instead: their form stays open with what
they typed, and they save again. An editor activating a revision of an entry
with those blocks is told the same way to activate it again.

Every editor's save in the environment waits while values move, so one
apply moves values in at most 1,000 entries and 3,000 blocks, counted across
all the modules it applies. Moving values in 1,000 pages with three blocks
each took about five to six seconds on a development machine. Renames get
the full allowance. If optional drops would put the apply over the limit,
the dialog leaves all those drops for **Resolve blocks**.

If the renames alone exceed either limit, the apply adds the new keys
and moves no values. Each block keeps its value under the old key as a
leftover. Until the values move, the template shows the new keys' defaults.
The plan flags a module over the limit on its own, and modules selected
together (on the Release changes screen, or with
`mix brando.modules apply --release --uid`) that are over it together;
each module within it on its own is planned as moving, and the apply
decides with the blocks locked, so a count that crossed the limit since the
review moves or leaves accordingly. The apply's output (the Mix task, the
release apply, the Release changes and Module files screens and the
definition watcher's log) says what it moved and what it left, with the
command that moves the rest:

```
update module kulturslider: moves no values over the apply's limit; blocks keep var title (renamed to heading) in 3001 blocks for the resolve command
  resolve: mix brando.modules resolve --uid kulturslider --user 1 --map var:title=heading --apply
```

Run it after the apply, as a user who may edit the entries that hold the
values (in place of `USER_ID` when the plan ran without a user, as the
status at boot does). Keep `renamed_from` in the file until it has
run: while it names the old key, every plan of the module, the release
status and the module's applied row on the Release changes screen print
that command. A module that also removes keys no rename accounts for gets
their `--drop` command on a line of its own, so moving never needs a drop.
An editor may fill in the new key in a block before the command runs: the
command keeps that value, leaves the old one as a leftover in that block,
and lists the block, for **Resolve blocks**. Run again once the values have
moved, it says there is nothing left for that key. An apply over the limit
records no move in the release's history, so it can be reverted like any
other.

Over the limit, the apply still refuses what the command can't move either:
a rename that changes type, and a ref whose region or footnotes hold blocks
(`--map` renames the ref, not what is in its slot); move those blocks out of
the slot first, or apply fewer modules at once. A block whose value doesn't
fit the new key is refused by the command, which names it, not by the
apply.

`renamed_from` is read from the file and never stored: the database keeps no
rename, and an export doesn't write it. Keep it in the file until every
environment has applied that release. After its apply it does nothing. In an
environment that already defines the new key, or no longer the old one, the
apply keeps the old key in the blocks as a leftover, as for a removal, and
the plan prints the resolve command that moves it (`--map var:title=heading`)
when a dry run of it moves something and refuses nothing, and the old ref has no blocks in its region or footnotes
(`--map` doesn't move those); otherwise it points to **Resolve blocks**. Without `renamed_from`, a rename is a removal
and an addition, and `--map OLD=NEW` moves the values afterwards, but the plan has nothing
to go on and its resolve line drops the old key: name the move yourself:

```sh
mix brando.modules resolve --uid kulturslider --user 1 --map title=heading
mix brando.modules resolve --uid kulturslider --user 1 --map title=heading --apply
```

The first `resolve` is a dry run that lists what it moves; a mapping that
loses content is refused, a block whose new key holds a value of its own
keeps both (the command lists it), and **Resolve blocks** in the admin makes
exceptions per block.

`renamed_from` is refused when the files are read on a table template's var,
onto the key itself, from a key the file still defines (a chain of renames is
one), and when two refs or two vars name the same old key. A ref and a var
may each be renamed from the same old key.

A key added back with another type while blocks still hold its leftover is
`migration_required`, and names the blocks: the next sync would read the
stored value as the new type, or keep the leftover ref in the new one's
place. Resolve the leftover first, or choose another key.

### Moving values to child modules

Values that move from a parent's blocks to its children's (row-level layout
settings that become per-item ones) are a data migration in the project.
Definitions are parsed, never evaluated, so a definition cannot carry one.
Add the children's vars and import, then move the values. No Brando function
moves a value from one block to another, so the migration does by hand what
`mix brando.modules resolve` does within a block: a revision of each entry
before and after, the rows written in one transaction, the entries rendered,
and the editors that have one open moved onto the new rows
(`Brando.EditSession.sync_saved/1`), so a later save from them keeps the
moved values:

```elixir
defmodule MyApp.Release.MoveRowLayout do
  import Ecto.Query, only: [from: 2]

  alias Brando.Content.{Block, Blocks, Module}
  alias Brando.Repo

  # Where a var keeps its value, for every type; the rest is its definition
  @value_fields ~w(value value_boolean image_id file_id video_id gallery_id form_id identifier_id
                   palette_id link_text link_type link_target_blank)a

  # Copies each media row's `layout` onto its items' new `width` var, which
  # has the same type
  def run(user) do
    row = Repo.get_by!(Module, uid: "media-row")
    block_ids = Blocks.list_block_ids_using_module(row.id, :local)

    entries =
      block_ids
      |> Blocks.list_root_block_ids_by_source()
      |> Blocks.list_entry_ids_for_root_blocks_by_source()

    {:ok, _} =
      Repo.transaction(fn ->
        # A revision of each entry first, for History to restore
        each_entry(entries, &revision!(&1, user, false))

        blocks = Repo.all(from(b in Block, where: b.id in ^block_ids, preload: [:vars, children: :vars]))

        for block <- blocks,
            layout <- Enum.filter(block.vars, &(&1.key == "layout")),
            child <- block.children,
            width <- Enum.filter(child.vars, &(&1.key == "width" and &1.type == layout.type)) do
          width |> Ecto.Changeset.change(Map.take(layout, @value_fields)) |> Repo.update!()
        end

        Blocks.enqueue_entry_map_for_render(entries)

        each_entry(entries, fn entry ->
          revision!(entry, user, true)
          Brando.EditSession.sync_saved(entry)
        end)
      end)

    :ok
  end

  defp each_entry(entries, fun) do
    for {schema, ids} <- entries, id <- ids, do: fun.(Repo.get!(schema, id))
  end

  defp revision!(%schema{} = entry, user, active?) do
    if schema.has_trait(Brando.Trait.Revisioned) do
      {:ok, _} = Brando.Revisions.create_revision(entry, user, active?)
    end
  end
end
```

It records nothing in Activity, and it does not check that `user` may edit
each entry: run it as a superuser. Then remove `layout` from the parent's
file, import, and run the resolve line the plan prints to drop the old
values.

### In a release

A release that removes a ref or var is ready to apply like any update:
`Release.status/1` prints the same counts, and given `user:` the same
resolve line. The status at boot or in a deploy has no user, so its line
says to resolve the blocks after the apply, under **Resolve blocks** in the
admin or with `mix brando.modules resolve`. The Release changes screen lists
the removal under Ready to apply, saying the blocks keep the values until
they are resolved, and its apply dialog can drop them in the apply instead
([Review and apply in the admin](#review-and-apply-in-the-admin)). After the apply, the module's row says how many blocks
hold values the module no longer defines and links to **Resolve blocks**,
where a server without Mix resolves them
(`Brando.Content.StaleBlocks.apply/4` is the API it uses). Only what still
needs a migration is shown locked.

For a conflict, export the target into a new directory, review the admin changes
against your edits, and apply your intended changes onto that fresh export.
Do not discard or fabricate baseline digests to hide concurrent edits.

The baseline records a digest of each definition as it was exported. Empty
values (`nil`, `false`, `""`, `[]`, `%{}`) are left out of it, so a Brando
upgrade that adds a field to a block type or a var doesn't make untouched
definitions look changed. A lockfile without `"version": 2` in `baseline` is
compared exactly; the next import or export rewrites it.

Apply locks the definition tables and recalculates the plan before writing.
Changes after planning invalidate the plan. A database error rolls back all
definition writes in that import. Authorization and reference availability are
checked again at apply time.

After commit, imports use the existing module synchronization, cache eviction,
render enqueueing and module notifications. The result reports refresh as
`requested`, including any remaining stale block IDs. If refresh raises an
error, definitions remain committed. Retry it explicitly without changing their
versions:

```sh
mix brando.modules refresh --uid acme-hero --user 1
```

The CLI then follows the jobs that import or refresh queued, and no others:
the render of each affected entry, the renders those queue (the entries that
embed a fragment that was rendered) and any cascade. It prints how many entries
are done as they finish:

```
Applied 1 definition changes; baseline saved
Refresh requested for acme-hero; 0 stale blocks remain
Rendering entries: 0 of 12 done
Rendering entries: 7 of 12 done
Rendering entries: 12 of 12 done
Rendered 12 entries
```

A render that fails an attempt counts as failed at once: the command names the
entry and its error and exits non-zero, and Oban retries the render later on a
node that runs its queue. A render whose block template fails is not retried:
its job is cancelled with the failing blocks and their errors as its error, and
the entry keeps the HTML it had ([Villain parser](villain_parser.md#when-a-block-template-fails)). When the timeout passes, the command names the
entries still waiting and exits non-zero; their renders stay queued. Either
way, it stops the application before it returns, so a render its own queue
has started finishes.

While it waits, the command runs only Oban's `default` queue, where entry
renders run, and may take other jobs of that queue too; stopping, it gives a
job it is running 35 seconds, as long as a render may take. It never starts
the definition watcher. Use `--no-wait` in a deploy script that runs beside a server, when the
server should do the rendering.

If saving the new lockfile fails after commit, export into a new directory before
the next edit. The CLI reports this separately from an import rollback.

## What a module save changes in a block

A module save syncs every block that uses the module. On each ref the module
defines, the block keeps the fields the table below lists, and takes the
module's other settings for that ref: its classes, lazyload, placeholder,
formats, playback, a video's poster and the like. The asset an editor chose
(the picture, video, gallery or file) always stays.

| Ref type | Stays with the block |
| --- | --- |
| `picture` | `title` (the caption), `credits`, `alt`, `link` |
| `video` | `title` (the caption), `cover_image_id` (the cover image) |
| `gallery` | `gallery_object_overrides` (each object's caption, credits, alt text and playback) |
| `file` | `title`, `label`, `description` |
| `header`, `text`, `markdown`, `comment` | `text` |
| `html` | `text`, `params`, `values` |
| `input` | `value` |
| `svg` | `code` |
| `map` | `embed_url`, `source` (the address an editor pasted) |
| `markdown_source` | `source_id`, `policy`, `version_id` |

A picture, video, gallery or file in a `media` ref keeps the same fields, and
takes the rest from the media ref's template for its type. Vars keep their
values and take the rest of their definition from the module.

## Entries open during a module save

A module save, or **Reset to shared** and **Accept update** on the shared
library screen, syncs the blocks in the database while an editor may have one
of their entries open, with the blocks as the form loaded them. When the
entry is saved, each block whose refs or vars the save writes is compared
with its saved rows (`module_version`, refs and vars). A block whose saved
rows differ from what the form loaded is rebuilt from the saved rows, with
the save's own changes on top, in the save's transaction
(`Brando.Content.Blocks.sync_written_blocks/1`): it keeps the module's new
refs and vars and the ref and var settings the module save wrote, what the
editor changed, settings included, and what other saves wrote to the refs
this save did not change. The form rendered the page from its own copy of
the blocks, so such a save queues the entry's render once it has committed,
and the page shows what was saved. The form shows the saved block after the
save. A block the form holds as it is saved is written as the form sends it.

## Blocks left on an older version

A module save migrates every block that uses it, but never deletes what the
editor typed: a ref or var the new version no longer defines (a renamed or
removed one) stays in the block, and so does a ref whose type changed. Such a
block keeps its old `module_version` and stays stale, which `mix brando.doctor`
counts. A refresh re-renders it; it cannot bring it up to date.

The Legacy Content Wrapper, the module the 0.51 upgrade puts free-standing
blocks in (class `legacy-content`), is the exception for one ref: its `content`
ref holds a ref of any type, so a wrapped picture, video, HTML or comment is
never a leftover. Anything else its blocks hold that the wrapper does not
define is.

Resolve the leftovers in the admin, from the module's screen (Block modules →
the module → **Resolve blocks**, or the system check's link), or with the
`resolve` command. Each leftover is dropped or mapped onto a ref or var the
module defines now, in every block at once, with exceptions per block in the
admin. A var keeps its value when it moves to the same type, from string to
text, from single-line text to string, or from string or text to rich text; a select
value must be one of the target's options. A ref moves to a ref of a compatible
type. Anything else is refused, with the reason.

```sh
# what the blocks hold (a dry run)
mix brando.modules resolve --uid kulturslider --user 1
# drop `link`, move the old `title` ref onto `heading`
mix brando.modules resolve --uid kulturslider --user 1 --drop link --map title=heading
mix brando.modules resolve --uid kulturslider --user 1 --drop link --map title=heading --apply
```

Write `ref:KEY` or `var:KEY` when a ref and a var share a key. On the
command line, a block whose target already holds a value of its own keeps
both, and the command lists it for **Resolve blocks**, where you choose per
block; a key no block holds as a leftover any more is named and skipped.
Resolving stores
a revision of every entry it changes first (History can restore it), re-syncs
the blocks with the module, stamps their version, renders them and their
entries, records the change in Activity, and moves editors who have an entry
open onto the new rows. It needs the right to update the module and every
entry. Entries in the trash count as entries: they are listed, marked as in
the trash, and get their revisions, so restoring one brings its content back
through History. An entry whose schema keeps no revisions, such as a
template, gets none; the review names it. A resolve is refused when anything
the blocks hold changed after the review, even where the shortened value it
shows did not. `Brando.Content.StaleBlocks` is the API both use.

## Calling the API

```elixir
alias Brando.Content.Definitions

{:ok, exported} = Definitions.export("priv/modules", user, uids: ["acme-hero"])
{:ok, bundle} = Definitions.read(exported.directory)
{:ok, plan} = Definitions.plan(bundle, user)

if Brando.Content.Definition.Plan.applicable?(plan) do
  {{:ok, result}, run} = Definitions.track_refresh(fn -> Definitions.apply(plan, user) end)
  {:ok, :ok} = Definitions.write_baseline(exported.directory, result)
  result.refresh

  %{rendered: rendered, failed: failed, pending: pending, timed_out: timed_out} =
    Definitions.await_refresh(run, timeout: :timer.minutes(10))
end
```

`track_refresh/1` runs an apply or a refresh (`Definitions.refresh/2`) and
returns its result with a run id that names the render and cascade jobs it
queued. `await_refresh/2` follows those jobs on whichever node runs them, by
polling the jobs table, until each entry has rendered or failed or the timeout
passes. `failed` and `pending` hold the schema, entry ID, tenant prefix, job
state and last error of each; a render whose block template failed is
`"cancelled"`, its error naming each block, its module and the template's error. `refresh_status/1` returns the same without
waiting. Call them right after the apply: they know the jobs by their rows,
which Oban's Pruner deletes a few minutes after they finish. The node that calls them needs no Oban queues of its own, but some
node must run the `default` queue for the renders to finish.

For compiled Spark definitions, call
`Definitions.from_modules([MySite.Definitions.Hero], root: "priv/modules")`.
Pass every referenced child and table-template module in that list. Compiled
modules are trusted application code; the literal-only restriction belongs to
`read/1`. Both paths produce the same canonical bundle.

API callers select a tenant with `Brando.Tenant.with_prefix/2` using a resolved
server-side site/environment. The actor's authorization scope must match that
target. Trusted maintenance callers may explicitly pass `:system`; planning
then also requires `creator: user_id` for newly inserted var/table records.

The importer does not publish to the shared library or manage its overrides,
pull or apply through Florist, run destructive migrations automatically, or
install or activate frontend assets. It does not change shared-source
provenance.
