# Groups and authorization

<!-- llms-description: Groups, scopes and resource policies, the move from legacy roles, and enforcing permissions in application code. -->

Brando supports an explicit transition from legacy roles to configurable groups.
Authentication uses the application's Phoenix session tokens. Authorization decides
which resources and actions that authenticated account may use in a specific scope.

For account creation, restricted-editor setup, login/session behavior, deactivation,
and content transfer, see [User accounts and sessions](users.md).

## Enable for an existing application

1. Run `mix brando.gen.migrations`, review migration 170, and run `mix brando.migrate`.
   Rebuild the application's backend assets to include the scope-aware channels.
   Security tables live in `public`; they are never copied with site content.
2. As a Superuser, open **Configuration → Utilities** and run the migration
   report. Review the accounts, site assignments, and application rules. The
   operator equivalent is `mix brando.authorization.migrate --dry-run`.
3. Choose **Prepare groups** (or run `mix brando.authorization.migrate`). Follow
   **Review groups** to review seeded groups and permission keys
   before the configuration switch. Map custom/conditional application rules to
   explicit permissions and resource policies. The old rule DSL is not translated
   silently and is not combined with the new resolver. The groups are made now,
   from today's presets: every site's Editor group has View, Build and Deploy on
   builds and deployments, so the editors of a static site can publish it, which
   legacy mode does not let them. Untick those for Editor to keep it as it was.
4. Configure `config :brando, authorization_mode: :groups` and restart the application.
   Add `Brando.Test.seed_preset_groups()` to `test/test_helper.exs`, so the tests
   that make role users run concurrently ([Testing](testing.md#users-and-rights)).
5. Test with representative accounts on every site and environment, including
   direct URLs and denied writes. Review `/admin/groups` for each scope.

<!-- usage-rules:start topic="tenancy" -->

The default mode remains `:legacy` until that explicit switch
(`authorization_mode: :groups`). Old
`MyApp.Authorization.Can.can?/3` calls retain their original tuple return contract
and consult group authority after cutover. Replace broad `:manage` calls with
explicit actions and move administration code to `Brando.Authorization`. Reverting
the configuration reactivates old role rules, which can restore access previously
revoked in groups. Treat this as an authority migration, not a routine rollback.

<!-- usage-rules:end -->

The import is retry-safe: it preserves edited preset grants and records each
legacy assignment it imports. Re-running does not resurrect memberships removed
through the group editor. New capabilities require an explicit group edit.

[Editing an entry together](blueprint_forms.md#editing-an-entry-together)
uses the entry's read and update permissions in either mode. Only the
editing tab can send changes. The form checks access to each input both
when sharing edits and when collecting them for a save. A title-only
form can save another editor's title while leaving their pending subtitle
alone. Publishing and scheduling still require their own permissions.
In groups mode, shared edits and deliveries check the current record
against the policy. An ownership transfer can revoke access while the
form is open.

## Preparing and moving configuration

**Configuration → Utilities** exposes authorization tools only to active
Superusers. In legacy mode this means the freshly loaded legacy role; in groups
mode it means protected installation membership. An ordinary administrator with
Utilities permissions cannot invoke these operations. Backfill is installation-wide,
idempotent, audited, and does not change `authorization_mode`.

The report inspects `__rules__/1` for each built-in role and shows its actions,
subjects, conditions and inverted (Cannot) rules. Missing or unreadable rules are
shown explicitly. This is a review inventory, not an automatic translation or a
claim that the new permissions are equivalent. Map application-specific restrictions
to policies in application code before deploying the switch.

Legacy Superusers can open **Configuration → Permissions**, edit prepared groups,
and review memberships before cutover. This exception is confined to group
administration; application access continues to use the legacy resolver.

The **Import / export** panel operates on the scope named in the panel. Use its
installation link to manage installation configuration, or select the appropriate
site in the admin before exporting/importing site groups. Site permissions are
shared across that site's environments. Importing within the same installation
and site therefore changes the same groups used by both staging and production.

Exports are private JSON downloads containing a format identifier, version,
scope type, stable group keys, display names, descriptions, preset identifiers,
and sorted permission keys. They contain no accounts, memberships, database IDs,
or protected Superuser configuration. Keep a reviewed export in version control
or move it to another installation using the same permission catalog.

Choose a JSON file (up to 1 MB / 500 groups), then **Preview import**. Review the
new, updated and unchanged groups, grant additions/removals, detail changes, and
number of affected existing members. **Apply configuration** merges by stable key
into the selected scope and replaces the listed groups' grants. Unlisted groups
and all memberships are preserved. The whole import and its audit entries commit
atomically. A concurrent group or membership edit invalidates the preview; choose
the file again to review the current changes. Unknown permissions, different scope
types, duplicate or reserved keys, and protected-group data reject the whole file.

Importing tuned presets before running backfill is supported: the backfill uses
them without resetting their grants. In legacy mode imported grants take effect
only after cutover; in group mode changes apply immediately.

The same reviewed workflow is available to trusted application code:

```elixir
alias Brando.Authorization.Configuration

{:ok, json} = Configuration.export(scope)
{:ok, preview} = Configuration.preview(target_scope, json)
{:ok, result} = Configuration.apply(target_scope, json, preview.revision)
```

## Scopes and defaults

| Mode / scope | Membership source on migration | Defaults |
| --- | --- | --- |
| Standalone | Each account's legacy role | User, Editor, Admin |
| Single site | Legacy roles mapped to the configured site | User, Editor, Admin |
| Multiple sites | Explicit `user_sites` assignments only | User, Editor, Admin per site |
| Installation | Legacy global Superusers | Protected Superuser |

An unassigned global Editor/Admin is not given every site's access. Site groups
apply across that site's environments, while the selected environment controls
which schema is queried. Installation permissions do not inherit from a site's
Admin group. Suspended sites and disabled/deleted accounts are denied, including
for Superusers.

User starts without backend access. Editor receives content/media capabilities,
including publishing and scheduling entries, read access to reusable
definitions, and filling in global values. Admin adds site settings,
builds and deployments, and group administration. Superuser is a protected installation group;
its members have all supported capabilities across active sites. It cannot be
renamed into an ordinary group, deleted, or stripped of its permissions. At least
one active member must remain. Naming a custom group “Superuser” grants nothing.

Module and container templates are code: a HEEx template compiles and runs
in the server, which every site shares. Creating, changing, duplicating,
importing or deleting a module or container therefore takes a Superuser, in
both authorization modes, and no group can be granted it. The presets, the
group editor and configuration imports leave these permissions out. A group
that held one before 0.55 gains nothing from it, and saving the group drops it.
Reading and exporting modules and containers are ordinary permissions.

A fragment's wrapper is markup printed around it as it is, so the same rule
holds for that one field: only a Superuser sets or changes it, in both modes,
whatever the save (the form, a content import, a proposal). Anyone who may edit
the fragment edits the rest of it; copying a fragment copies its wrapper, and
restoring a revision restores the rest and keeps the wrapper the fragment has.
The form shows the wrapper only to users with the `:superuser` role.

Global sets have two write permissions. **Edit values**
(`brando.sites_global_sets.update_values`) fills in the values on the Globals
screen. **Edit** (`brando.sites_global_sets.update`) also sets the sets up at
`/admin/config/global_sets`: adding, removing and retyping globals, and their
keys, options and labels. Edit includes Edit values, and a group administrator
who holds Edit may grant Edit values. A save with Edit values alone changes
values only, whatever the request carries; anything else is refused. A
group with only View sees the values without a Save button.

Builds and deployments of a static site (`brando.publishing`) has five
actions. **View** opens the Publishing screen. **Build** makes a build to
preview, **Schedule** makes one at a set time, and **Deploy** puts a build
online, rolls back to an earlier one, and lets a build deploy as soon as it is
ready. **Configure** opens the Delivery setup screen, which sets where and
how the site deploys: the strategy, target and port, the options (public URL,
webhook URL, automatic deployment, builds to keep, the Apache option), the
site's SSH key and the host keys it accepts, and what a deploy may delete on
the target (its review and keep list). Build, Deploy and Schedule do not
include Configure. Deleting the files a review left on the target takes
Configure and Deploy, as it deploys. Without Configure, Publishing shows the
builds and which setup step deploys still wait for, and none of the target,
its host, the setup or a build's log, which names the server and its paths.

Without groups, configuring publishing is a Superuser's, by the role stored
now and on a site that may be entered: a site's Admin builds, deploys and
rolls back, and sees a failed build's pages but not its log.

Build and Deploy together show the **Publish** button in the navigation,
under the site switcher, on a static site with a deploy target: it builds
and deploys the environment the site publishes from in one step, and asks
for no password ([The Publish button](tenancy_and_environments.md#the-publish-button)).
Each of its actions checks the permissions it needs when it runs.

A site made since 0.55 gives its Editor group View, Build and Deploy, so its
editors publish their changes, and leaves Configure to Admin. Presets are
seeded once, so an existing site's Editor group keeps the grants it has: tick
Build and Deploy for it on the group screen. Groups prepared for the switch
from legacy mode are seeded then, so there Editor has View, Build and Deploy
on every site: untick them to keep a static site's editors from publishing,
as in legacy mode. A configuration exported before
Configure existed imports as written: a group in it with Build or Deploy and
no Configure gets no Configure.

Membership in several groups combines their grants. There are no group hierarchies,
implicit priority, or explicit-deny rules in v1. Missing and unknown permissions
are denied. Removing one membership leaves access granted by other groups intact.

## Working with the group editor

Open **Configuration → Permissions** to manage access. The editor shows the current
workspace or installation scope explicitly. Select a
group to inspect its permissions, members, and recent activity. Permission tables
align supported actions across resources; unavailable actions are shown separately
from unchecked grants. Search filters the table without dropping hidden selections.
The checkbox beside a resource selects or clears the permissions you can change
in that row. A dash indicates a partial selection; search limits row selection to
visible permissions. On narrow screens, each resource becomes a labeled set of
checkboxes.

Group details and permissions are saved together. Review shows the final name and
description, grants added and removed, and affected member count before committing.
Switching tabs keeps the draft. Leaving the page or choosing another group prompts
before discarding it. A concurrent edit preserves the draft and offers an explicit
reload of the latest version. The protected Superuser group explains its full access
without displaying an editable permission table.

Membership changes apply immediately and preserve any unsaved permission draft.
The person picker excludes current members. View access combines a member's grants
from all groups in the selected scope and identifies the contributing groups.

<!-- usage-rules:start topic="tenancy" -->

## Application code

Build the scope from the authenticated account and server-resolved context:

```elixir
alias Brando.Authorization
alias Brando.Authorization.Scope

scope = Scope.site(current_user, current_site, current_environment)

# A presentation snapshot avoids repeated queries in a render.
permissions = Authorization.snapshot(scope)
Authorization.can?(permissions, :update, MyApp.Projects.Project)

# Writes always reload current authority, even when given an old snapshot.
with :ok <- Authorization.authorize(scope, :update, project) do
  MyApp.Projects.update_project(project, params, scope)
end

# Apply resource policies and the environment prefix before counts/pagination.
query = Authorization.scope(scope, :read, MyApp.Projects.Project)
```

`authorize/3` returns `:ok | {:error, :forbidden}`. `can?/3` returns a boolean.
`explain/3` returns the permission key, scope, result/reason, and contributing groups.
Do not expose explanations for arbitrary users or scopes from a public endpoint;
`Groups.effective/2` provides the authorized administration wrapper.

Generated context mutations accept an authenticated user or `Scope` and enforce
permissions when group mode is enabled. In legacy mode they enforce what the
roles mean in Brando itself, reading the user's role afresh: only a
Superuser writes modules and containers, a User-role account changes nothing
but its own profile, and an account deactivates, deletes, restores or
re-enables only accounts at or below its own role (User, Editor, Admin,
Superuser, in that order): an Editor another Editor, but not an Admin. The
application's legacy rules are not consulted. In both modes,
only a Superuser changes another account's email or password (the email is
where a password reset link goes).

A User-role account in legacy mode reads every listing, entry form and history,
exports, and changes its own profile, security settings and private saved views.
It keeps its own recovery drafts and live previews. Everything else it sends is
refused before it reaches the code behind it, whether from a LiveView, a hook or
a LiveComponent, and its role is read afresh, so a demotion holds on a socket
already open. Its typing in another entry's form stays in that form: nothing
reaches the other editors, and it still sees theirs. To refuse by default,
`BrandoAdmin.Authorization.Events` lists each of Brando's admin events by what it
does, and a test fails on an event missing from the list. An event of your own
admin LiveView or LiveComponent is refused to this role too, until it declares
those that only read:

```elixir
def __read_only_events__, do: ~w(open_tab toggle_row)
```

Outside a scoped administration request,
ordinary frontend queries are not filtered by permissions. Custom administration
reads should use `Authorization.scope/3` or `Boundary.with_scope/2`. Query caches
are bypassed for scoped admin reads to prevent public cached results from escaping
resource filters.

With groups, scoped identifier lookups and admin search read metadata from the
environment in the scope, even when the process has another tenant selected.
They apply the source entries' read policies before counting and paging results.
In a site scope, pass the resolved environment to `Scope.site/3`. A site scope
without a valid environment and an installation scope return no identifiers.

A screen about one thing that names another entry (a link picker, where an image
is used) asks `Boundary.readable_entries/1` which of them the viewer may read,
and shows that the others exist without naming them. `Brando.Content.Usage.list/2`
does this for asset usage, and ends its list with `%{hidden: count}`.
A superuser is told of entries a scope is merely not the place for, such as a
user in a site scope; a record read policy still applies.

Authority is read when it is used, so a change reaches a view that is already open.
With groups every event, patch and message checks the view's requirement again. In
legacy mode every event, patch and `authorization_changed` broadcast reads the
account and its site: a lowered role ends the view's process, so it rejoins at the
stored role and its forms recover what was typed, and a site no longer enterable
sends the view to the access-denied page. An entry's form stays on the screen in both
modes when its editor may not change the entry any more: what they have written can be
text that is nowhere else. It says so and is closed, its text can be copied, and its
process ends: the page stays as it is until its editor leaves it. The navigation and the
other views around a page take nothing more, and leave it to the page's own view to send it
away. Compiling a HEEx
template while planning a module import takes a Superuser read at that moment, in
both modes. In a custom view, decide with `Boundary.authorize/3`, or the helpers
built on it such as `Brando.Users.superuser?/1`, rather than an assign set at mount.
`BrandoAdmin.Authorization.allowed?/2` is for presentation: in legacy mode it answers
for the role the view holds, with no read.

`:system` is an explicit trusted maintenance actor. Never derive it from a browser
parameter or use it as a fallback for a missing account. Do not store a resolved
permission snapshot in an Oban job. Retain the initiating account and tenant,
and authorize again when the operation executes. Scheduled publishing does: a
publication its user may no longer carry out, or whose account is gone, is
cancelled and its date cleared rather than run as `:system`, while an expiry
is still carried out on time, as `:system`, with Activity saying why (see the
scheduled publishing guide). Setting an entry to pending takes the publish
right when it is set, because the sweep later publishes it as `:system`.
Scheduled environment copies and live switches
authorize again too: one whose creator may no longer promote the site's
environments is cancelled, with a warning in the log.

<!-- usage-rules:end -->

<!-- usage-rules:start topic="tenancy" -->

### Resource metadata and policies

Blueprint permissions use stable keys based on application, schema source, and
operation, for example `brando.pages.update`. An entry type has a **Publish**
permission (`brando.pages.publish`) when its `status` attribute is of the
`:status` type, from `trait :status` or declared in the Blueprint: publishing an
entry, setting it to pending, and changing or unpublishing a published one take
it as well as **Update**. Labels and group names are display
text. The catalog is code-owned; database values cannot introduce executable
operations or modules. Declare a stable key before renaming a resource:

```elixir
authorization key: "my_app.projects",
  section: "Content",
  actions: [:approve],
  policy: MyApp.ProjectPolicy
```

A policy implements `authorize(scope, action, subject)` returning `:ok`/`true`
for allowed operations. It must accept schema modules for resource-level checks
and records for target checks. For read policies, implement `scope/3` to add the
same constraints to the Ecto query. A policy without a query scope fails closed
for scoped reads. It must preserve the input query and tenant prefix.

<!-- usage-rules:end -->

Read and export policies may differ; implement both in `scope/3` when exports
need stricter filtering. Listing exports use this scope and return a download in
the authenticated LiveView response.

<!-- usage-rules:start topic="tenancy" -->

```elixir
defmodule MyApp.ProjectPolicy do
  import Ecto.Query, only: [where: 3]

  def authorize(_scope, _action, MyApp.Projects.Project), do: :ok
  def authorize(scope, _action, project), do: project.creator_id == scope.user_id

  def scope(scope, _action, query),
    do: where(query, [project], project.creator_id == ^scope.user_id)
end
```

Custom capabilities require server-side enforcement at their operation boundary;
adding a checkbox to the catalog alone cannot protect a custom operation. Direct
`Repo` and SQL calls remain trusted low-level primitives and must never be exposed
as unguarded administration actions.

Generated listing/form LiveViews declare their resource automatically. Custom
admin views implement `__authorization__/0` returning `{action, resource}`. Unknown
views fail closed in group mode. The router hook runs after tenant resolution and
before the view loads its data, then rechecks current authority on navigation,
events, and authorization broadcasts. LiveComponents must still use guarded
context operations because parent LiveView event hooks do not intercept their
events.

<!-- usage-rules:end -->

### Managing groups from code

```elixir
alias Brando.Authorization.Groups

{:ok, group} = Groups.create(scope, %{name: "Campaign editors"}, [
  "brando.admin.access", "brando.pages.read", "brando.pages.update"
])
{:ok, :ok} = Groups.add_member(scope, group.id, existing_user.id)
{:ok, saved} = Groups.update(scope, group.id, %{description: "Seasonal campaigns"},
  reviewed_permission_keys, group.lock_version)
```

Writes reload authority inside a transaction. An administrator can delegate only
supported, delegable permissions already held in the same scope. Group updates
require the version that was reviewed; a stale version returns `{:error, :stale}`.
Group/membership changes and their audit events commit atomically. Revocation
broadcasts occur after commit. Account changes and protected-group membership
changes share an administration lock to preserve the last-active-Superuser rule.

Site administrators can select existing accounts already associated with their
site. Installation administrators handle new site assignments. Account credentials
are not included in the site membership directory.

## Uploads and recovery

The upload bridge captures a signed account/site/environment scope at enqueue time.
Intake verifies that scope before transfer or presigning; finalization verifies
it again before writing. A sticky upload manager cannot silently adopt a different
site after navigation. Configuration targets and delivery destinations pass
through `Brando.Uploads.AssetIntent` and the canonical delivery adapters.

If all administrator access is lost, an operator with application-shell/database
access can run `mix brando.authorization.recover admin@example.com`. It restores
protected membership for that existing active account and records an audit event.
It does not create an account, enable a disabled one, or reset a password.

## Live previews and activity

Unsaved live previews are private to the editor who opened them. Their cached
content and channel are bound to that account, resource, site, and environment.
Reads, recovery, and streamed updates check current access and record policies;
revoking access stops subsequent updates and denies the preview URL. A preview
from another form or environment cannot be reused to overwrite its content.

**Share preview** creates a separate, expiring link and requires the resource's
Export permission as well as edit/create access. Shared links are accessible
without signing in until they expire. Expiry is checked when reading
the link, even if background cleanup is delayed. The link is shown once, when
it is created: Brando keeps only a hash of its key.

The activity panel shows colleagues with backend access in the selected workspace.
Live URLs are limited to its environment. Global last-seen timestamps are omitted
in site workspaces because they can reveal activity elsewhere. Mutation notices
also check the selected environment and permission to read the affected record.
Field and block collaboration is isolated by resource type, record, and environment;
identical record IDs in different resources or environments do not share edits.

## Testing application permissions

Run the ordinary unit suite with `mix test`. The authorization tests include
real PostgreSQL schemas with identical IDs in multiple sites/environments,
revocation, record policies, delegation, and concurrent Superuser removal.
`test/brando_admin/live/authorization_sites_live_test.exs` drives the admin
as a site editor in both tenancy modes.

The repository's browser checks use its isolated E2E consumer:

```sh
cd e2e
source .envrc
pnpm --dir assets/backend build
BRANDO_AUTHORIZATION_MODE=groups ./test_e2e.sh --reset tests/users/groups.spec.js
BRANDO_AUTHORIZATION_MODE=groups BRANDO_TENANCY_MODE=multi ./test_e2e.sh tests/users/authorization-sites.spec.js
BRANDO_AUTHORIZATION_MODE=groups BRANDO_TENANCY_MODE=single ./test_e2e.sh tests/users/authorization-sites.spec.js
```

Keep application-specific resource-policy tests alongside their Blueprints.
Use different permissions in each site and test denied requests directly,
including already connected sessions and queued work after revocation.
