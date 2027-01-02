---
name: brando-admin-forms
description: Change Brando admin form state collection, transformer delivery, save coordination, or reconnect recovery. Use for cross-component lifecycle bugs, not ordinary Blueprint form declarations or isolated input styling.
user-invocable: true
---

# Admin form state coordination

Paths are repository-relative. The parent changeset lives in
`lib/brando_admin/components/form.ex`; the public
`lib/brando_admin/live_view/form.ex` facade installs hooks through its compiler.
For form declarations, use `guides/blueprint_forms.md` instead.

`components/form.ex` is several thousand lines. Before reading it, find the
area in [the section map](form-map.md) and grep for the names it lists.

## Find the state owner before changing delivery

- Ordinary subforms update the parent changeset. BlockFields own the
  ops store and materialize it for save/preview; read
  [blocks](../brando-blocks/SKILL.md) before changing that boundary. Do not
  reintroduce child-component block gathering.
- A transformer (`lib/brando_admin/components/form/transformer.ex`) is a view
  of the form's rows, like an inline subform. It draws them in a stream and
  sends the form what its editor did (`SubformHelpers.edit_rows/3`). It keeps
  only what is no row yet: a card for a running upload (`waiting`), a file on
  its way to replace another (`replacing`). That is never saved, and a card
  removed while its file uploads leaves a removed row behind in the session
  (`EntryRows.upload_key/1`), so the file adds nothing when it lands, also in
  a form that came back meanwhile. A file that would replace an asset is given
  up when its editor picks another, and stays in the library when the card
  shows another by the time it lands. The form tells it that a save begins, for
  the warning about uploads still running (`"saving"`), and when a restored
  copy ends them (`"drop_uploads"`).
  Changing an assign alone does not update the streamed DOM: a card is drawn
  again when what it shows has changed (`drawn_fields`).
- Match delivery IDs to the rendered component: transformer IDs use the HTML
  form ID (`form.id`), not the enclosing Form component ID. Provider webhooks
  enter through `lib/brando_admin/live_view/form/hooks.ex`; local uploads alone
  do not exercise this path. The regression in
  `test/brando_admin/live_view/form/transformer_routing_test.exs` demonstrates the
  silent delivery failure when those IDs diverge.
- Top-level asset ids become server-owned once Form writes them
  (`own_asset/4`): the cast (`cast_entry_edit/6`, which `cast_entry_params/4`
  wraps for save) keeps their current value when params arrive, because the hidden inputs lag one render behind delivery. New writers
  of those fields must go through Form and mark ownership. Do not read them back
  from `validate` params. A writer that changes the key (`:meta_image_id`)
  also puts the record in the changeset's data (`put_loaded_asset`): a field
  written as `@form[:meta_image]` is change-tracked by the relation alone, so
  with only the key changed it keeps showing the old asset. Coverage lives in
  `test/brando_admin/live/stale_validate_asset_race_test.exs`. A field the user
  may not change (`LockedFields`) is owned only with a value the server built
  (a translation's, a revision's working copy's, recovered or handed over
  too), and every writer checks
  `locked_field?/3` (`edit_asset_locked?/2` for a drawer) before writing it;
  a new writer does the same. Nor does a locked field's value go to the edit
  session, from which another editor could save it
  (`locked_media_deliveries_test.exs`). A locked input in a subform's row is
  not refused by its writers: the save casts the browser's rows with the
  server's values (`LockedFields.lock_row_params/5`), so the rows'
  validations see them, and puts them back on the changeset it writes
  (`LockedFields.lock_rows/4`, `locked_rows_test.exs`). A restored revision's
  rows are cast the same way (`LockedFields.hold_rows/4`,
  `revision_locked_rows_test.exs`).
- An entry form joins the local `Brando.EditSession` even without blocks
  or shared text. `Form.SharedText.Inputs` resolves writable fields for each
  named form, including each offered language. `validate` sends the raw
  target and a generated slug to `SharedText.accept/3`. Use
  `put_local_form/2` for writes made by Form, `put_written_form/2` when no
  browser event follows, and `:update_changeset` for a custom input's
  explicit change to a hidden sibling. Never publish the whole changeset.
  Invalid dates and clears are edits. Passwords, redacted fields and rich
  text the form refused stay out of both the session and recovery.
- A form shows one document for as long as it lives, and the address says which
  (`Form.WorkingCopy`): the entry, or `?revision=12&copy=<uuid>` a working copy of a
  revision. The way from one to the other is a navigation, for the form too
  (`lead_to/3`, which gets what the page holds first). Never change the document of an
  open form; a saved copy is the one exception, as it is the entry then
  (`leave_saved_copy/1`).
- A new entry and a working copy are in a session of their own
  (`:private_session`): ask `SharedText.session_ref/1` for the form's session,
  never `EditSession.ref_for/1`, and the `:copy` assign for whether the others see what
  the form shows.
- What a copy is goes in its session once, by the first form to ask
  (`EditSession.seed/3`): the drafts that are open, over the entry's rows as they are
  now, or else the revision. The form does it in `join_copy/1` and each block field in
  `BlockField.join/2`, whoever comes and when: a page that opens or is back, a tab
  beside another, a session that began again. Put nothing else in when a copy opens,
  and nothing before that session has been asked.
- A copy's session goes on over what is saved in the entry. Whoever writes the entry
  tells the copies (`EditSession.tell_copies/2`, a carry), also those no page is on for
  the moment. A copy nobody has changed is stored nowhere (`Flush.worked_on/1`).
- The entry's session notes which of its operations a copy replaces, without those in
  what it leaves as the entry has it (`EditSession.Replaced`). `EntryDocument.says?/2`
  tells for the address of each: in the fields and rows from the params that restore the
  revision (`Revisions.restore_params/4`, which leaves out what is locked, the expiry and
  so on, so drop a key there and nothing else has to know), in a block from the
  revision. `SharedText.settle_copy/3` takes them out there, by the copy's editor and ID:
  right after the write, as nobody comes back to a copy that is over, and again when a form
  finds that its copy is. The names of the rows it added go along to the entry's
  session, as a new entry's do, so what is open on them stays open. See
  `working_copy_session_test.exs`, `working_copy_documents_test.exs` (random sequences
  over the entry and a copy side by side) and `creation_session_test.exs`. Two editors
  in every place of one entry, in any order, are in `entry_places_sweep_test.exs`.
- A working copy is written over the entry once. Its ID is in its drafts
  (`RecoveryDraft.copy_id`) and in the address. The save, or
  the activation of a revision from it, ends it in its own transaction
  (`Drafts.Store.end_copy/2`): the receipt it leaves refuses another (`:copy_over`), and
  decides what a write that comes late is of, the entry's after a save and nothing
  after an activation. The write learns from the form's assigns which copy it is of
  (`SharedText.shown_copy/1`), never from the copy's session: that one can be gone or
  busy, and no answer is no permission. The processes that show it are told (`EditSession.copy_over/1`),
  but never rely on that message.
- A block field without a session (`edit_session: :failed`) takes nothing, is
  inert, and stops a save. It tries again when something is to go in it or it is to
  be saved (`BlockField.open_again/1`). The form acknowledges no push of its blocks
  meanwhile (`:closed_fields`), and keeps what the page sends in a draft.
- `EditSession.Entry` orders whole-field edits and accepted Yjs updates
  on the same field. A validation overlays the session's values except
  for its own new inputs. A save takes only currently permitted versions.
  `announce_save/3` verifies the returned values against the database
  before retiring an edit. Keep a later edit even if it equals an older
  saved value. A joining or restarted form gets the current operations,
  including the author and identity of each, from the session. See
  `ordered_entry_test.exs` and
  `shared_text_test.exs` under `test/brando_admin/live`.
- Rows are registers in the same session, whatever holds and draws them:
  embeds, `has_many`, `has_one`, `many_to_many`, picks over a join, related
  entries, and the lists in a row (`Form.Rows.Grants.lists/2` says which). A
  row's membership, a list's order and each input are one register each
  (`Brando.EditSession.Rows` has the keys and the row names). A posted list
  never reaches the cast. Follow one change through:
  1. `Form.EntryRows.take_event/4`, `take_changeset/4` or `edit/3` turns it
     into edits (`Form.Rows.Changes`). An event names one input, told by the row key
     posted at that index, and has only the rows that input is in
     (`assets/src/hooks/Form/oneInput.js`; a move has every row's identity, and which
     rows were dragged since the page drew the list (`hooks/shared/sorted.js`), and
     an event without a target has everything). The form's `phx-change` stays
     `"validate"`: LiveView recovers only a form whose `phx-change` is what it
     was, also over an upgrade. An event without a target, and a component's
     changeset, are compared with what their sender last drew: the event names
     the revision (`_rows_rev`, `Form.Rows.shown/2`), the changeset carries it
     (`Form.Rows.base/1`), however old the component's copy is. So a new
     writer keeps the changeset it was given, params included, or sends its
     operation (`SubformHelpers.send_op/3`, `edit_rows/3`). One built on an
     entry of its own can only add rows and change values
     (`Changes.unbased/3`). A component or hook that writes an input follows
     the form's value and dispatches `input` on each input it writes. Without
     the event the value waits for the save, which takes it as this editor's
     change, however old it is. A published input (`Brando.PublishInput`, a
     select's) sends nothing when it shows what its form has
     (`data-published`): a colleague's page draws the pick too.
  2. `Form.Rows.Grants.access/2` decides whether an edit goes to the session,
     stays private in this form, or is refused.
  3. `Form.Rows.project/3` puts the stored rows and the registers together.
     The cast, the form, the preview, the blocks, a save and a recovery copy
     all read that. Never patch rows into the form's changeset afterwards:
     the next cast starts from the projection. `Fields.send_edit/5` sends the
     form to the rows an edit changed, and to the fields around them when
     those show another thing. Each row of a subform is a LiveComponent
     (`Subform.Row`) that draws again when `drawn/1` differs, so what a row
     shows of the form is compared there. The revision goes last (`Rows.Page`):
     the browser can post between two of these patches, and rows that are older
     than their revision would be its editor's own edits. Rows ahead of it are
     told by what the form has shown since (`Rows.shown_since/2`). A seed (`fields_seed`)
     draws all of it, and an edit from before the seed is dropped by its `:drawn`.
  4. A save collects what `EntryRows.collectable/2` allows and casts it
     (`cast_save/3` in Form). If that writes a list, the save takes the
     session's turn (`EditSession.take_turn/2`), reads the entry again and
     collects again, then reserves the new rows' ids (`EntryRows.reserve/2`:
     a UUID, or the next number of the table's sequence; any other key is
     learned from the write, `learn_ids/3`).
     A turn goes with its session: a save whose session has died by the write
     is refused (`SharedText.holds_turn?/1`), and the next one collects anew.
     Never decide on the turn from the form's replica: the collection can
     hold rows it hasn't heard of. A new row with a value the saver may not
     write is left out whole.
  Restored rows and the notice about text whose row is gone go through
  `Form.UnsavedRows`. A path with an index
  (`["quotes", 0]`) is a place, only right for the form as drawn: open drawers
  follow their row (`follow_rows/2` in Form), and a delivery names the row's key
  (`EntryRows.row_path/3`). The inputs in a subform Brando draws have the
  row's number there instead (`SubformHelpers.row_forms/1`), which stays when
  rows move, so an edit redraws no other row. The row's `index` is its place.
  Each form numbers its rows itself. What an input sends the form has its
  `row_key` beside the path, a name for this browser is made by
  `EntryRows.input_path/2`, and one for the other editors by
  `EntryRows.shared_name/2`. What is stored has the row's key, as a note does
  (`assets/src/Notes/fieldPath.js`). A processing job has the number, so what it
  processed is found by its id (`EntryRows.refresh_media/3`). A row's name is
  its own only in its list (`EntryRows.saved_keys/2`).
  An association whose rows have no `:id` can be none of these lists, so a form
  that draws one doesn't open (`Forms.Verifier.require_row_ids!/2`). Don't make a
  way for one beside the registers.
  Coverage: `embedded_row_sequences_test.exs`,
  `association_row_sequences_test.exs`, `embed_row_sync_test.exs` and
  `embedded_rows_saved_elsewhere_test.exs` under `test/brando_admin/live`,
  `test/brando/edit_session_rows_test.exs`.
- What an association adds to that:
  - A pick is told by what it points to (`:pick` in `Rows.Grants`), so two
    editors' picks of one thing are one row. Send the pick itself (`{:pick,
    row}`, `{:unpick, keys}`), never the whole selection. A click says which
    of them it is, by what the browser showed (`SubformHelpers.pick?/2`): the
    other editor's pick can be there before it.
  - The form isn't posted the inputs on a transformer's card. A picker there
    sends its operations by the card's row (`SubformHelpers.edit_list/2`,
    `row`), also for a removal and a drag, which are drop and sort params
    elsewhere.
  - A row the entry's query didn't load is `:unloaded`, not absent. Such a
    list takes no edits and gives the cast no params.
  - Ecto needs the stored `has_one` in the changeset's data to delete it, so
    `Rows.base_entry/2` prepares embeds alone.
  - The owner's key, `:sequence` of a sequenced relation, and what Brando
    stamps on a stored row are no columns of the document. The sequence is
    the row's place in the cast.
  - A relation without `cast: true` that a form draws is cast by the form
    (`Rows.cast_rest/4`), unless the changeset has cast it by then.
- A gallery field, on the entry or in a row, is a list of at most one row (the
  `Gallery`), and its pictures are the rows of the list in it. So
  `[:photos, "id-3", :gallery_objects]` holds a row per use of an image, and
  an image used twice is two rows. A gallery without a record yet has the key
  `new-only`, the same in every form, so the first pictures two editors add
  meet in one gallery.
  - The image or video is a leaf of its picture, and so is each key of
    `config` (`{:config, "alt"}`). `{:put, key, %{config: map}}` has the
    settings that changed alone, nil for one that is removed.
  - `Input.Gallery` draws from the form and holds no pictures of its own. It
    sends the form operations, which name a picture by its key: `{:click, row,
    params}` (in the picker), `{:insert, row, :last}`, `{:remove, key}`, `{:reorder, keys}`
    and `{:put, key, values}`. An upload's picture is named by the upload
    (`{:upload, ref, object}`), so it is added once, whichever form it lands in.
  - The first save of a row gives it another key, also when a colleague saves.
    What is open on it, or waits for an answer, goes by its name
    (`SubformHelpers.row_name/1`), which stays.
  - Whoever put a picture in is its creator, whoever saves it. A browser can't
    say who.
  - The field keeps its own gallery record whatever pictures it is given (a
    revision, a translation), and a gallery that something else shows, another
    field of the entry too, is unlinked, not deleted. The write decides that,
    with the gallery locked (`Brando.Galleries.keep_shared/2`).
  - An embedded row can't hold a gallery: Ecto doesn't write associations of
    an embed.
  Coverage: `gallery_placements_test.exs` under `test/brando_admin/live`.
- The entry's `field_sync` topic carries no value: only that an editor has
  come, and that the entry is saved.
- A save reaches the other forms of the entry as `{:entry_saved, …}`
  ("Saves by other editors" in Form): each reads the entry back without its
  blocks and rebuilds on it, applying pending operations.
  The saved rows are the form's new base, and the session's pending edits go
  over them again (`SharedText.after_save/2`). A save that arrives while the
  form saves is taken once that save fails (`take_after_save`). A server-side value set at
  save reaches the others only this way. Coverage
  lives in `test/brando_admin/live/entry_saved_elsewhere_test.exs` and
  `transformer_saved_elsewhere_test.exs`.
- A synchronized translation's form is made of the stored entry, the changes of the pending
  version there is now, and what somebody has unsaved, in that order (`rebuild/2`, `unedited/2`),
  as its blocks are (the `brando-blocks` skill). The version's changes are nobody's: never
  submit them to the edit session, or keep one from an earlier version. The form is made again at
  mount, when the entry is written and on `{:edit_session_version, …}`, which the job that
  computed the version sends to every node (`EditSession.version_computed/2`) and the session
  when it moves; never on a parent update. A session that didn't hear of a version is on it with
  the next join, save or write.
  - Nothing waits for the field its editor is in. The page shows what comes there when they
    haven't typed in it (`assets/src/Presence/theirs.js`).
  - What came in is told in one line (`Translation.source_changes/1`): the new items of the work
    list by name, and in words that blocks or rows have moved. Nothing waits for a click.
  - A save resolves only what its page was drawn with (`translation_review[version_id]`), not
    what the form has. A text is a translation of what the source had in the version its
    author's form stood on: the edit session keeps that with the operation
    (`EditSession.stands_on/2`, `Form.TypedOn`), so it makes no difference who saves. Work that
    comes back, from a draft or a page that was away, is from an unknown one, and is to review.
    The input its editor is in stands on the version from before until they leave it, through
    a save and a new session too (`stand_on_new/1`): the form doesn't know whether they had
    typed in it when the new one came.
  - What a form stands on, the entry and the version's fields and rows, is read in one go
    (`take_ground/2`), for a translation's save too. Another entry's save reads only its
    rows again (`read_rows_again/1`). A register that a save settled says nothing once it is
    read again: ask `EntryRows.newer?/2`, and don't compare values. Ask it of the operations
    that came with the values: what the form has heard of can be older.
  - A version's move of the session is no save (`EditSession.rebase/5`, `:version`), and a form
    that saves leaves the session alone until it is over.
  - A row the source has added is named by its `uid`, so that it is the same row in the next
    version.
  Coverage lives in the "pending version" describe of
  `test/brando_admin/live/translation_form_test.exs`, and in the sequences with `{:source, _}` of
  `working_copy_documents_test.exs`.
- Read pending subform associations through the helpers in
  `lib/brando_admin/components/form/input/subform_helpers.ex`. Applying child
  changesets before rewriting the association loses pending edits. Use the
  append-changeset pattern in [brando-changesets](../brando-changesets/SKILL.md) and the
  component identity rules in AGENTS.md rather than inventing a second
  nested-form protocol.

## Unsaved work

The edit session is the only writer of unsaved work, for every form. Nothing
collects a form to keep it, and a new kind of input needs no recovery code if
its changes reach the session as registers or block ops.

1. `Brando.EditSession.Recovery` (pure) compares what the session holds with
   what was saved, per account and named form, and gives each edit an address:
   `["title"]`, `["title", "en"]`, `["rows", "leaf", "links", key, "url"]`,
   `["blocks", "blocks", uid]`.
   `Brando.EditSession.Flush` writes what changed, about a second after it
   did, through `Brando.Drafts.Store`, in a transaction per account. It runs at
   once when an editor leaves, a tab hands over or a save has settled, and
   `terminate` waits for it. An address missing from the work empties its row, so
   what is gone without a save has to stay in the work, or be kept
   (`Recovery.keep/3`): a block a colleague took out, say. What a closed or taken
   draft refuses goes to another draft. A value the database can't hold is
   `unread`, and an account whose write failed waits by itself.
2. The page holds an input from its first keystroke (`assets/src/Presence/unstored.js`),
   by its address and never by its element. The address is the input's name,
   which has to start with the entry's or the block's, and the keys of the rows
   it is in (`SubformHelpers.row_attrs/2` on the element around a row's inputs),
   for which `TypedInput.place/3` finds the registers. A row without a key is
   told by nothing, so its typing is kept apart, as is that in an item of a list
   that is one value. An option of a form builder's field is told by the value it
   had, so its value and label go as one input (`TypedInput.in_order/2`). A card's
   inputs, all
   named `transformer_item[…]`, go by the list and the row the card is of
   (`data-list`, `data-card`). Any other input isn't held. Each push has a
   number (`__entry_push`); `b:recovery` says up to which one everything is
   stored. A page that is back is drawn with what was saved first, so until the server
   has answered about an input the page keeps what it has in it, whatever is drawn
   (`unheard`, asked by `pendingInputs.js`), and a shared text isn't asked for before that
   (`brando:heard`). A widget with a face of its own, as a date or code, goes on showing what
   was done in it until that is stored (`keeps`), and then what is drawn: the form can be drawn
   with an earlier change after a later one, also on a line that is only slow. The code field knows the texts it
   has had itself too, as it is also used where the page holds no typing (`CodeEditor`). Don't decide by the time that
   has gone since the typing. That something is stored is no answer: a colleague can have
   changed it since. Whoever takes the inputs answers in the same diff as taking them
   (`TypedInput.answers/3`): of each only whether it has gone in, and not when it can't tell.
   Don't send what is there instead: LiveView has drawn it, and the page shows what it drew
   last. A widget in a `phx-update="ignore"` draws that from its own data
   (`brando:heard`, `detail.instead`). What is typed
   until a shared text is there goes in it then (`plainText.js`, `TipTap/carryOver.js`): keep
   the old editor in the page for so long, and let no save go before the new one has the text.
   After a change that a push brought, send the form `push_received` with
   its number, after the messages the change itself goes by, or the page holds it
   forever, or lets go of it before the session has it: a hook that sends typing in an event of its own
   takes the number from `brandoPush` on the form's element, as
   `TransformerFields` does. Passwords and files are never held. A value the
   server keeps nowhere (refused rich text, a redacted field) is named back in
   `keep`. Typing that can't go into the form is kept apart in a draft
   (`Drafts.keep_apart/2`). The page lets go of what that stored (`forget`, with
   the `stamps` it had, as it can have been typed in since), and gets the rest
   back to `hold`, which it sends again after a while: never tell it to let go of
   anything else. A push that isn't all it holds says `part`. Don't lead the page
   anywhere on one: ask for the rest (`release: true`).
3. A page that is back names its draft (`__entry_draft`, `Drafts.token/1`) in
   `"recover_form"`, which takes nothing else from the form but review
   ticks, and sends what it holds as `"unstored"`
   (`take_waiting/1` takes them as they come). Its own draft comes back
   unasked, without what somebody has changed since (`Drafts.unasked/2`). A
   fresh visit is asked, but not about a draft a session with somebody in it
   works on (`EditSession.writes?/2`). Each input it sends has the name its form
   had when that was typed (`draft`), as the page can hold one from before a
   working copy was saved. The name says which content the page was opened on. When an environment copy has replaced that, what the page typed is
   kept for review and applied nowhere (`Drafts.content_of/2`). It says which
   working copy the page showed, too. Typing from a
   copy goes in nothing else, and an entry's in no copy: ask `Drafts.shows?/2`
   before you put any in, as `take_typing/3` does. An input that was
   typed in another entry than the form shows, as a settings screen's in another
   language, says so (`entry`), and is kept for that one. Each input says what
   it showed as its editor began (`was`, a long text by size and checksum). When a
   colleague has changed the field since, theirs stays, and what was typed is kept
   apart: `changed_since/3` in `SharedText`, `EntryRows` and `BlockField` tells
   (`Entry.changed_since/4`). What was shown is what the server has
   (`assets/src/Presence/drawn.js`): a widget says it of its hidden input (`draw`,
   `write`), and its wrapper has `data-stored` where it shows something else, as a
   default. Of one that says nothing, only what a colleague has unsaved stays.
   What the page had sent of an input before its connection went is its editor's own,
   though it never heard of it: the input says so (`pushed`, by stamp), and the last of
   it that the draft's streams have is what was shown (`TypedInput.shown/2`).
   A text says the same with each push (`__entry_typed`, or `typed` beside a card's), with
   long ones by size and checksum (`says` in `unstored.js`): what is typed over a
   colleague's change that its editor hasn't seen isn't made. For the entry's fields and
   rows the form tells (`take_typed/3`), and for a block's op the session, which answers
   `:unseen` (`Flush.unseen/5`). A save is no end to that: the session remembers who
   made what it stored (`settled` in `EditSession.Data`). The text goes the way of what
   comes late, in one draft however much is typed on. Each push makes that again, so the
   input sends what is typed on after a second's pause. It goes on showing it
   until its editor leaves it, also with the window or when the connection is lost. One they
   haven't typed in since they came to it shows the colleague's at once; on a page that is
   back once the server has answered, as what was saved is drawn first. So a hook that
   writes in an input from a script has to tell of it with an `input` event.
   What was there before the first letter stays with the text that is held, whatever is
   drawn in its input since. A push says it of its own input alone, and a block's form goes
   whole: whatever sends that while its editor writes sends their text first
   (`flushFocused`).
   In a value with several inputs, as hours are, a colleague's part is looked up before
   any of them goes in (`with_theirs/3`): the register is this editor's after that.
   Such a draft says `"over"`, as one from `Drafts.keep_late/3` does, and has a
   notice of its own (`Form.TypedOver`). The form and each block field say of its
   edits what is there now, so ask `Drafts.look_again/1` after a change to the
   form. Looking only reads: the editor's own new edit is what settles one, once
   (`Drafts.settle/2`). **Use mine** goes in the place of what the notice showed
   and of nothing else: what stood beside each part goes along to where the
   session takes it, and is told again there (`TypedOver.in_place/2`).
4. Restoring makes the edits again as ordinary changes by the editor
   (`restore_draft/3`), never by patching the changeset. The draft is taken for
   the session first (`Brando.Drafts.take/2`), and each edit leaves it when the
   session stores it. The draft is offered again only once that has happened
   (`Drafts.taken/3`): what could not be made again is still in it.
5. `Form.RecoveryAccess` decides what of it the editor may have now, on every
   path: review, restore, download, discard, and the page's own typing. Don't
   check a permission beside it.
6. A save marks what it collected in the authors' drafts in its own
   transaction (`Drafts.collect/4`), and the session settles what the entry then
   holds. A first save leaves its receipt the same way, so a repeated one finds
   the entry (`:already_saved`).

Log a category, never a value or a changeset: both can quote what was typed.
The whole copies earlier releases wrote (`Brando.Drafts.EntryDraft`, `Restore`,
`Modules`, `Content`) are only read. `Form.OldPages` answers a page that was
opened before the upgrade.

In a test, `page_returns/4` and `typed_input/3` in `Brando.LiveCase` play the
page, and `Brando.Test.EditSessionFlushes` waits for the store. Coverage:
`draft_recovery_live_test.exs`, `unsaved_blocks_test.exs`,
`creation_session_test.exs`, `one_tab_per_user_test.exs`,
`test/brando/edit_session_flush_test.exs` and `edit_session_recovery_test.exs`.

## When the line is lost

While the page holds something its editor did, nothing takes it away without asking. LiveView
would: its own load of a new page after an unanswered push or a refused join, and a redirect
at the join, both take the hooks down first, and what is written goes with them.
`assets/src/line.js` has the one place for all of it (`reloadWithJitter`, `redirect`,
`historyRedirect`, `unload`, `beforeunload`). The connection is broken off and made again.
The page is loaded anew only when it isn't in again after 5 to 10 seconds, holds nothing
(`holdsAny` in `unstored.js`, and `BrandoUploads.pending`), and the application itself
answers a `HEAD`.

Every way out of a page is asked at in one place too, `mayLeave(to, stays)` in `line.js`:
links, Back and Forward (`phx:before-navigate`), `JS.navigate` and what the server sends
(`historyRedirect`, `redirect`). The browser asks at its own (`beforeunload`). Only typing
that isn't stored is asked about, and a yes lets go of it. A no to the server makes the page
connect again, as its process is gone by then.

Nobody is asked on a good line: `goes` has the server store now (`brando:store`, the form's
`store` event), and the page goes where it was last told to once the form has heard that it is
stored. It asks at once without a line or about what is stored nowhere, as a secret, and after
two seconds. The browser's own ways and where the server sends the page can't wait.

- A server that leads the page on with what is typed in it says so first (`leads_to` in
  `b:recovery`, `lead_on/2`, `lead_to/3`): nobody is asked then. One that leaves after a
  save says that too (`Drafts.leaves/1`), and the page lets go of all that it held when it
  asked for the save. Don't count on the numbers that are `stored` there: a push is counted
  by a message of its own, which comes after a save that is right behind it.
- A button that the server answers by leading away has `data-leaves-form`, so that it is
  asked before the server acts.
- Ask `lineIsLost()` and `pageIsOver()` before something that needs the server and would
  look as if it was done, as a save. The second is for a server that answers and won't have
  the page back. `brando:line` says when either changes, and, sent by you, says it once more.
- Don't do again by itself what an editor did that isn't typing, as a drag: a colleague can
  have done something there since, and the server can have had it. Say that it isn't done.
- Refuse the join of a page that is back (`_mounts` above 0) rather than draw it without its
  form: the page is left as it is then.
- A form whose process is gone for good keeps its page with `keepPage(form)`.
- A test holds the line with `hangingLine` (`test-support/latency.js`): nothing is closed
  and nobody is told, but a `HEAD` is answered. `dropConnection` closes it.

## Rich text, reconnects and verification

Rich-text inputs keep their hidden `.tiptap-text` input mounted from the start.
Ordinary form rich text mounts its editor immediately. Block-owned rich text
(text refs, block HTML vars/table cells, and block-slot content) initially renders
a sanitized display copy and creates the editor on click or keyboard activation. Never write that display copy back
to the input: untouched HTML must survive save and recovery exactly. Incoming
replacements update dormant previews and their inputs as well as active
editors. An entry form's rich text (a field, a subform row's field, a page
variable; not a block's) shows what its hidden input holds after each patch,
so a server write reaches a row's editor wherever the row has moved: write the
form, not an event addressed to the editor, whose DOM id has a number only
this form gave the row. Only an input in a form with `phx-change` is followed (a gallery
caption's popover input names no form; such an input is read on Save, so
after a patch it gets the editor's text back), and not during a rejoin: from
`disconnected()` the input keeps the editor's text, and `reconnected()` puts
in what the recovered form's patch left in it, changed or not (a text another
editor saved meanwhile is in the join patch, which renders the saved entry,
and the recovery keeps it), and follows that once. The recovery draws no
input it leaves as the join patch had it, so it also pushes
`b:form_recovered`. With only the join patch in, nothing is put in: a recovered form that comes later is followed as any
patch. Of a text that was kept apart as typed over, the editor goes on showing its
own until it is left. Once activated, an editor stays mounted to retain undo history.
Open a dormant editor programmatically with `brando:tiptap:activate` on its hook
element, rather than assuming a `contenteditable=true` node already exists.

The main form and preview recovery form reconnect independently. Follow
`maybe_finish_live_preview_recovery/1` in Form and the
[live-preview skill](../brando-live-preview/SKILL.md) when both are involved.

Choose the regression matching the changed boundary:
the ones above for reconnects,
`test/brando_admin/live/embedded_row_sequences_test.exs` and
`association_row_sequences_test.exs` for rows, `row_edit_cost_test.exs` and
`e2e/playwright/tests/projects/row-edit-patches.spec.js` for what an edit in one costs,
`test/brando_admin/components/form/input/subform_helpers_test.exs` for pending
nested edits, and the transformer routing test above for asynchronous delivery.
For browser verification, exercise an edit followed by an unrelated update,
save, and reload; a successful initial render cannot detect lost state. Follow
AGENTS.md for the consumer build and test commands, and
[uploads](../brando-uploads/SKILL.md) for media intake/delivery.
