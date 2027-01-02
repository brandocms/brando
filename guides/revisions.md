# Revisions

A revision is a numbered snapshot of an entry, including its block associations.
It lets an editor keep a working version, inspect an older version, or restore a
specific saved state. It is different from an [unsaved live preview](live_preview.md)
and from a [scheduled publication](scheduled_publishing.md).

Pages and fragments already use `trait :revisioned`. For a custom Blueprint,
add that trait and apply the current Brando migrations before using this guide.
Revision operations run in the entry's environment and obey the entry's
[authorization policy](authorization.md).

## Store, preview, and activate

1. Create a page with a heading block and save it. Revisions require a persisted
   entry ID; a brand-new unsaved page has no history yet.
2. Change its title and heading without saving the entry. Open **History**,
   switch to **Revisions** and choose **Store current editor state**. Brando
   collects the editor's current fields and blocks, validates them, and stores
   an **inactive** revision.
   The public entry is unchanged.
3. Give the revision a useful description, such as **Autumn launch**. Make another
   temporary edit, then select the number of the stored revision and confirm. The
   revision opens as a **working copy**, on [a page of its own](#working-copies).
   Opening it has not changed the entry, and your temporary edit is kept.
4. Inspect that working copy with live preview. Choose **Activate revision** when
   you want to restore it to the entry. Reload the editor and check both its
   scalar fields and block content.

Activation restores the revision's status as well as its content. Activating an
old draft can therefore make a currently published entry a draft. Use scheduled
revision publication when the intended operation is explicitly “restore this
snapshot and publish it.”

With group authorization, activating a revision takes the permissions a save of the same change does:
`update`, and `publish` or `schedule` when it changes what is online. A content type with a trash has a
`restore` permission, which activating takes too. Scheduling a revision takes `publish` and `schedule`,
or `update` in place of the one the type doesn't have. Activating a scheduled revision drops its
schedule, which takes `schedule` as well.

An activated revision's blocks are synced to their modules as they are now, so none shows a module's
old settings while counting as up to date. A block holding a ref or var its module has retired since
keeps it, and shows as behind its module until it is resolved. A revision that would bring back a
block of a module in the trash is not activated: the message names the module and the block. Neither
is one holding a block that is gone, or that belongs to another entry by now.

For anyone but a superuser, a field the form locks, and a locked input in a subform's row, keeps its
value when a revision is activated or opened as a working copy, whatever the snapshot holds; the rest of
the revision restores. A row that has been removed since comes back as a new one: its locked inputs get
what they do in a row added in the form. When one of them is required and gets nothing, the revision is
not activated, and a superuser has to do it. A scheduled revision goes by the rights of whoever scheduled
it, as they are when it is activated. The editor is told what was not restored when the revision is
activated or opened, and **Activity** when it is activated, also on a schedule.

Ordinary successful context saves capture revisions synchronously. There is one active revision per entry; storing
an inactive working copy leaves the active marker where it was.

## Working copies

A working copy is an older revision that you have opened to look at, change, and save
over the entry or store as a revision of its own. It has a page of its own beside the
entry's: a line above the form says which revision it is and where a save goes, with
**Back to the entry**. The form's tab and live preview stay as you had them on the way
there and back. You are asked before it opens only while you have unsaved changes in the
entry, which stay there.

The address says which copy it is, `?revision=12&copy=…` after the entry's own. It
opens the same copy after a reload, in another tab and on another day, for as long as
the copy is there. For anybody else the address opens a copy of their own of that
revision. The entry and a working copy can be open side by side in two tabs.

**What you see.** Other editors keep working in the entry and do not see what you change
in the working copy until you save it. What they save meanwhile shows in your copy too,
wherever it has the same as the entry: the blocks they add, move or remove, and their
text. What you have entered yourself stays, also where the entry had the same. When you
open the copy again it starts from the revision and the entry as they are then, so a block
that a colleague has removed since can be back in it. A field, a list or a block field the content type got after the
revision was stored shows what the entry has now, and the line above the form names
those fields. A field that a list's rows, or the blocks, got since stays as it is too,
without being named, and so do the expiry date and what is locked for you. A
synchronized translation's pending version is not loaded in a working copy. It comes back
in the entry when the copy is saved (see [Synchronized translations](i18n.md#synchronized-translations)).

**Saving it.** **Save to the entry** makes the copy the entry, and the page goes on as the
entry's. If the entry is published, so is what you save. That
discards the unsaved changes there were in the entry when you opened the copy, and
keeps what others have changed since. A row, or a text or variable in a block, that the
revision doesn't have is taken out, with what was unsaved in it. Unsaved changes in what
the revision says nothing of, such as a field from after it, are kept, yours and
others'. If the server restarts while the copy is open, nothing unsaved in the entry is
discarded: what others have changed stays, and what you had changed too.

**Once.** A working copy is saved over the entry once. When it is saved in another tab,
or a revision is activated from it there, this page goes to the entry, and a save from
it is refused. What you typed after a save is on offer as a recovery copy. Activating a
revision from a working copy discards what you have changed in the copy; the question
says so when there is something.

**Leaving it.** What you have changed in a working copy is kept as other unsaved work is
([Draft recovery](#draft-recovery)): it is there when you open its address again, and the
entry offers it on your next visit. One you have only looked at is not kept, and isn't
asked about.

When an environment copy has replaced the content since you opened the working copy, it
is neither saved nor activated. Its address leads to the entry then, where what you changed is
there to compare and copy.

## Compare versions

In **History → Revisions**, choose **Compare** on a revision. The saved
entry and that revision open side by side in the
[review dialog](live_preview.md#review-an-edit-before-saving). Use **Before**
and **After** to compare any two revisions, your unsaved changes, or the
saved entry. Scheduled revisions carry a **Scheduled** label. Changing the
selection leaves the form, the active revision and the schedule intact.

A field, a list or a block field the schema got after a revision was stored is
left out: the revision doesn't say what it held. A value its field no longer
accepts, such as a removed option, is shown as it was stored. An image, video or
related entry that is gone, or that you may not read, is listed as unavailable
with its ID.

Brando renders the stored revision with today's preview template, styles
and associated assets. The comparison cannot recreate a past frontend
release or simulate what publishing will do at a future date. Return to
**Revisions** to open the chosen version as a working copy or activate it.

## Work with a numbered snapshot

Use metadata listing for history screens rather than loading every snapshot blob:

```elixir
alias Brando.Pages.Page
alias Brando.Revisions

{:ok, history} = Revisions.list_revision_metadata(Page, page.id, limit: 20, offset: 0)

# `revision` is the entry-local revision number, not a revision row's database ID.
selected = Enum.find(history, &(not &1.active))

if selected do
  {:ok, {_metadata, {_number, snapshot}}} =
    Revisions.get_revision(Page, page.id, selected.revision)

  {:ok, restored} =
    Revisions.set_entry_to_revision(Page, page.id, selected.revision, current_user)

  restored.title == snapshot.title
end
```

The snapshot is the entry's struct as it was stored. A field or an association
the schema has got since is no key in it, so read those with `Map.get/2`. The
records it refers to (images, other entries, a block's module) are loaded as
they are now: one that is gone, or that the current user may not read, is `nil`
beside its ID.

`get_revision/3` returns `:error` for a number that doesn't exist, and
`{:error, {:revision, reason}}` for a snapshot it can't read. The reason is
`:invalid_snapshot` for damaged data or another entry's, `:foreign` for a
revision that came with a [site moved from another installation](tenancy_and_environments.md#move-a-standalone-site-onto-a-multi-site-installation)
and couldn't be read then, and `{:newer_format, version}` for one a newer Brando
release stored, which is intact and opens in that release.

The metadata page is newest first, defaults to 50 rows, and caps its limit at
200. An entry with no inactive history makes `selected` nil; show an empty state
instead of assuming that a previous version exists.

To deliberately store a validated working copy in application code, use:

```elixir
with {:ok, working_copy} <-
       page
       |> Page.changeset(%{title: "Autumn launch"}, current_user)
       |> Ecto.Changeset.apply_action(:update) do
  Revisions.create_revision(working_copy, current_user, false)
end
```

Pass `false` to keep it inactive. `create_revision/3` preserves supplied loaded
associations and loads missing ones; it does not validate arbitrary structs for
you. The form path performs authorization and validation before calling it.
Do not build a custom public endpoint around raw snapshot functions without the
same entry access checks.

## Restore failures and schema changes

Restoration is transactional. It rebuilds missing historical block links,
applies the current schema changeset, refreshes the identifier, and moves the
active marker together. Afterwards it invalidates query caches, schedules
content rendering/cascades, and notifies open editors.

The drawer labels snapshots from a different schema version and asks the editor
to review compatibility. What the schema has gained or lost since decides what
is restored:

| The snapshot holds | The restore |
| --- | --- |
| Nothing about a field, list or block field added since | Leaves it as the entry has it |
| An empty value or list | Clears it |
| A field or list that has been removed | Ignores it |
| A value its field no longer accepts, such as a removed option | Is refused, naming the field |

A version mismatch is not a promise that restoration will succeed: changed
validation, missing assets, or corrupt snapshot data may prevent it too. Handle
`{:error, reason}` and retain the current entry on failure. A snapshot belonging
to another entry is rejected. Inspect
older snapshots in a non-live environment after a schema migration before
relying on them for a release.

Invalid editor changes do not create a revision: field errors remain in the
form. If loading history fails, the drawer offers **Try again**. Reloading the
editor discards unsaved editor state. Your edits can be brought back through
[draft recovery](#draft-recovery), but a recovery copy is not a stored revision. Store a revision when you need a
reliable, named snapshot.

## The stored format

A revision, a synchronized translation's pending version and what an applied proposal replaced
are stored versions of an entry. By default Brando writes a revision or a pending version with a
copy of every record the entry refers to: its modules, images and related entries. It can write
**documents** instead:

```elixir
# config/config.exs
config :brando, store_entry_documents: true
```

A document holds what the entry itself consists of, and only the IDs of the rest. That gives you:

- **Smaller rows.** A revision of an entry with 40 or 115 blocks takes about half the space.
- **A checksum and a format version.** A row that has been damaged is reported as damaged, and one a
  newer Brando release wrote as that release's, instead of either failing as an unknown error.

Editors notice no difference. Rows stored before stay as they are, and are read and restored as before,
beside the new ones. There is no migration, and turning the setting off again leaves the documents
readable.

> #### Every release that reads the database first {: .warning}
>
> A Brando release from before documents refuses one as unreadable. Leave the setting off until
> everything that opens your stored versions runs a release that reads them: each web node, each node
> that only runs Oban jobs, the inactive colour of a blue/green deployment you may switch back to, and
> an installation that
> [imports this site](tenancy_and_environments.md#move-a-standalone-site-onto-a-multi-site-installation).
> Deploy the release first, and the setting in a later deploy.

**Rolling back** to a release that reads documents costs nothing, also with the setting off again. Going
back further, to one that doesn't:

- Revisions stored since the setting was on can't be opened, compared or activated, and a scheduled one
  fails. They are intact, and work again once you upgrade. Older revisions work.
- A synchronized translation with a pending version stored since can't be opened: its form crashes on the
  version it can't read. Run `Brando.Translations.queue_syncs()` from a remote console, which works there:
  each translation opens again once its pending version has been computed anew.
- A proposal applied since can't be undone. A prepared one can still be applied.

To avoid that, go back to a release that reads documents, or restore the database backup from before the
deploy with the release it belongs to.

## Draft recovery

Forms store what an editor has typed and not saved, in new and existing
entries, as a **recovery copy** (`Brando.Drafts`). A recovery copy is not a
revision: it never changes the entry, never publishes, and does not appear in
the revision history. Only a normal Save writes recovered content to the entry
(and, on a revisioned schema, captures a revision as usual).

The server stores an edit within about a second. The form says when the last
copy was stored, says so when storing fails and tries again, and warns before
you leave with changes that aren't stored. A value the database can't hold is
left out of the copy, and the form goes on saying so until you change it. What
you type while disconnected stays in the page, and is sent when the connection is
back. If some of it can go neither in the form nor in a copy, the form says so and
the page goes on holding it: keep it open. It is sent again from time to time,
and the message closes when all of it is stored. A save that closes the form asks
first.

A copy names its entry by a number, so an entry with `primary_key :uuid` has none.
A page that is open gets back what was typed while it was disconnected, and
closing it lets go of the rest. What a colleague has changed in the same place
meanwhile stays, and yours is kept. A notice above the form says who changed what:
**Use mine** puts yours in, **Keep theirs** puts it away among the recovery copies,
and **Compare** shows both, where you can choose field by field. When something else
has come there by the time you answer, that stays, and you are asked again.
The same goes for a row you took out while you were offline: it stays when a
colleague has changed something in it, and **Use mine** takes it out.
In an entry that has no recovery copies, the form shows your text instead, for you
to copy.

A copy holds your own changes: the fields, rows and blocks you edited, added,
moved or removed, values that failed validation included. What a colleague
changed is in theirs. When a colleague removes a block or a row you have unsaved
changes in, your copy keeps them. If you both typed in one text with
collaborative text enabled, both copies have the merged text. Passwords, fields
marked as sensitive, files, uploads that haven't finished and unsaved edits in
the asset drawers are left out.

What you have set back to what is saved is no change, and isn't in your copy. When
you open an entry that has some of your copy already, as a colleague has saved the
same, that is taken out of the copy. One with nothing left in it is not offered.

**After a lost connection** or a server restart, a page that is still open gets
its changes back by itself, also in blocks and rows it doesn't show, and in a
revision that is open as a working copy. A change
that no longer fits stays on offer: a colleague has changed the same field, say,
or removed the block. If you have switched the content language in another tab
meanwhile, a settings screen comes back in the new language, and offers what you
typed when you switch back.

**When you open the entry again** and there is a copy, the form shows **Pick up
where you left off**. **Have a look** lists the copies, compares each
with the saved entry and names the fields that have been saved since you changed
them. You can copy its text or download it as JSON. **Bring it back**
makes your changes in the editor again and leaves everything else as it is now.
For changes you made in a [working copy](#working-copies) it opens the page of that
copy. Text you typed in a revision that was open as a working copy, and that isn't any
more, says which version it was typed in: restoring puts it in the entry itself.
**Continue without it** closes the prompt; the copies stay under
**Recovery copies** until you save, restore or discard them. Work that is open in
another tab or for a colleague isn't offered: it is in that form already. A new
entry you have started on is offered when you create another: **Continue** puts it right
in the form, and **Start over** leaves you an empty one.

**When a colleague deletes the block you are writing in**, a line over the form says who
did it. **Put it back** brings the block back where it was, with what you had written until it
went, for everybody, also when the deletion is saved by then. If your colleague undoes the
deletion, your last words go in the block by themselves. **Discard** answers for that block
alone, and it is not asked about again. It is the same when the entry is saved without the
block in another way: a revision is activated, or a proposal applied. When that is undone, the
block is there as it was saved, and **Put it back** puts what you had written in it. Your text is
in your copy until you have answered. If you load the page again before that, there is
nothing left to put the text in, and **Have a look** shows it, for you to copy. So it is
when a colleague has put the block back without all that you had written in it. In a
[working copy](#working-copies) the block stays where it is. The form says so too when a
colleague saves without a row you had changes in, once you have nothing else unsaved.

**What is on your screen and isn't saved** can be a colleague's: the status by the save
button says whose, "Ann has unsaved changes". When the entry itself is deleted, a line under
the form's bar says by whom. You can go on writing and save, and the entry is restored from
the list's **Deleted** filter.

A copy is yours alone. It opens only while you may edit the entry, and leaves
out a field, language or row your form no longer lets you edit.

A save clears what it wrote from the copy of each editor whose changes it
included. If the server stops before it has confirmed a save, the copy says that
some of the changes may be saved already. Saving a new entry again after a lost
reply opens the entry the first save made.

A copy with unsaved work does not expire. It stays until an editor saves or
discards it, also after the prompt was dismissed and while the entry is in the
trash, and an image, video or file it holds counts as in use. It is deleted with
its entry once that is deleted permanently, with its editor's account when that
is purged, and with its environment or site. When an environment is copied over
another, work on entries the copy doesn't have is kept for 30 more days, and
other work on the old content can be read but not restored. So can what a page
that was asleep meanwhile had typed for the old content.

If an image, file, video or gallery selected in the copy is in the trash or
has been deleted, the recovery panel lists where it was used. Each affected
field keeps its saved value, even if you moved its row or block, or reordered
the table rows in a moved block. New rows and blocks stay in the form with
that field empty. Gallery items with no media left are omitted. A variable
that selects a library gallery keeps its saved selection if the new gallery
contains unavailable media. The gallery itself stays unchanged. Positions in
the notice refer to the order in the recovery copy.

### One tab per user

An editor edits an entry in one of their browser tabs at a time, and so it is for a
[working copy](#working-copies) of a revision, which is a page beside it. A second tab
on the same entry opens read-only with **You have this entry open in another
tab**, saying when that tab was opened, and **Edit here** and **Close**. Edit
here moves editing to it: the first tab stops editing and shows a banner with
**Take editing back**. The tab that takes over goes on with the other tab's
unsaved changes, the last keystroke included. When the editing tab closes, the
other tab says so and waits: it does not start editing by itself. The closed tab's
unsaved changes are still in the form. When a working copy is saved, its tab goes on
editing the entry, and another tab of yours that did stops. Close closes the tab
where the browser lets a script do so, and goes to the listing where it doesn't.

A tab that doesn't edit still follows the entry, and its live preview and
notes stay available. It saves nothing, and an upload that finishes in it
stays in the media library without being attached. A tab that reconnects
with edits made offline after another tab took over does not apply them:
they become a recovery copy, which the editing tab offers. Other editors'
tabs are unaffected; several editors work on one entry together as before.

The `DraftPurger` Oban job runs daily at 04:15 UTC. It deletes recovery copies
90 days after they were saved or discarded, and unsaved ones whose entry no
longer exists.

## Retention

Protection, activity, and scheduling are separate flags. Automatic cleanup keeps
active, protected, and scheduled revisions and purges other revisions older than
**30 days**. The default revision-purger cron runs at 04:00 UTC across active
sites' environments. Application Oban overrides must preserve that job if wanted.

**Purge inactive versions** is broader than nightly cleanup: it removes every
inactive, unprotected, unscheduled revision for that entry, without an age gate.
Individual deletion has the same flag protections. Protect a milestone you need
to retain, and keep database backups for recovery beyond the revision lifecycle.

Manual activation cancels the selected revision's pending publication job.
Cancelling a schedule clears its scheduled retention flag; it does not delete
the revision. See [Scheduled publishing](scheduled_publishing.md) for the full
schedule/cancel/execute workflow.
