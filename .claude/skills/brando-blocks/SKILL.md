---
name: brando-blocks
description: >
  Reference for Brando's block system. Use when working with blocks, modules,
  refs, vars, containers, fragments, block_field, block recovery, reordering,
  duplication, live preview, or block changesets.
user-invocable: true
---

# Brando Blocks System Reference

## 1. Architecture Overview

### Component Hierarchy
```
Form (LiveView) → BlockField (LiveComponent) → Block (LiveComponent, recursive)
```

### Data Model
```
Entry → EntryBlock (join table) → Block → vars/refs/children/table_rows/block_identifiers
```

- **EntryBlock** is auto-generated per `module: :blocks` relation by `Brando.Blueprint.maybe_build_blocks_modules/3`, named after the relation (e.g. `Brando.Pages.Page.Blocks` for `relation :blocks`). It joins an entry to a `Block` and holds `sequence` and `entry_id`.
- **Block** holds the actual content: type, module/container/fragment references, vars, refs, children (recursive), table_rows. Slots (`type: :slot`) are children too.
- Blocks live **OUTSIDE** the main `<.form>` tag for performance — avoids sending all block data on every keystroke in the main form.
- Each block has its own `<.form phx-change="validate_block" phx-target={@target}>`.
- Changing footnotes, named block regions or `type: :slot` blocks: read [footnotes.md](footnotes.md) first.

---

## 2. Key File Paths

### Schemas
| File | Description |
|------|-------------|
| `lib/brando/content/block.ex` | Block schema (Blueprint): attributes, relations, `block_changeset`, `recursive_block_changeset` |
| `lib/brando/content/var.ex` | Var schema: typed variables (boolean, string, text, rich_text, image, video, gallery, color, select, file, link, form, date, datetime) |
| `lib/brando/content/ref.ex` | Ref schema: polymorphic embed `data` field + media associations (image, video, gallery, file) |
| `lib/brando/content/container.ex` | Container schema |
| `lib/brando/content/module.ex` | Module schema: defines block templates with vars/refs |
| `lib/brando/content/table_row.ex` | TableRow schema for tabular data in blocks |
| `lib/brando/content/block_identifier.ex` | Join table between blocks and identifiers |
| `lib/brando/content/var/option.ex` | Options for select-type vars |
| `lib/brando/content/template.ex` | Block template schema |
| `lib/brando/content/table_template.ex` | Table template schema |
| `lib/brando/pages/fragment.ex` | Fragment schema |
| `lib/brando/content/blocks.ex` | `Brando.Content.Blocks`: build, duplicate, module sync, render fan-out |
| `lib/brando/content/block_slots.ex` | Slot policy (regions, footnotes); see [footnotes.md](footnotes.md) |

### LiveView Components
| File | Description |
|------|-------------|
| `lib/brando_admin/components/form/block_field.ex` | BlockField component: manages root entry_blocks, builds blocks/containers/fragments, takes restored edits and a returning page's typing, reposition, save cascade |
| `lib/brando_admin/components/form/block.ex` | Block component: renders individual blocks, manages children, validate_block, refs, live preview |
| `lib/brando_admin/components/form/block/events.ex` | Event handlers: validate_block, duplicate, delete, reposition, table_row, identifier events |
| `lib/brando_admin/components/form/block/render.ex` | `Block.Render`: block markup, `block/1` with its `carried_config` |
| `lib/brando_admin/components/form/block_field/ops.ex` | `BlockField.Ops`: the pure op reducer and materialization |
| `lib/brando_admin/components/form/block_field/replica.ex` | `BlockField.Replica`: the field's replica of the edit session |
| `lib/brando_admin/components/form/block_field/settlement.ex` | `BlockField.Settlement`: what a save left unsaved, made again |
| `lib/brando_admin/components/form/block_field/own_work.ex` | `BlockField.OwnWork`: one account's part of an added block, or of a value several have changed |
| `lib/brando/edit_session.ex` | `Brando.EditSession`: one process per open entry, orders and broadcasts ops |
| `lib/brando_admin/components/form/block_field/module_picker.ex` | Module picker modal |

### Block Input Components (Ref Renderers)
| File | Description |
|------|-------------|
| `lib/brando_admin/components/form/input/blocks/picture_block.ex` | Picture ref block input |
| `lib/brando_admin/components/form/input/blocks/video_block.ex` | Video ref block input |
| `lib/brando_admin/components/form/input/blocks/media_block.ex` | Media ref block input |
| `lib/brando_admin/components/form/input/blocks/gallery_block.ex` | Gallery ref block input |
| `lib/brando_admin/components/form/input/blocks/svg_block.ex` | SVG ref block input |
| `lib/brando_admin/components/form/input/blocks/map_block.ex` | Map ref block input |
| `lib/brando_admin/components/form/input/render_var.ex` | Var rendering component |
| `lib/brando_admin/components/form/input/blocks/utils.ex` | Block rendering utilities |

**Ref config fields must be listed in `carried_config`.** A ref's config
values have to reach every `validate_block`, but while the modal is closed
only the fields listed in the type's `carried_config` (on
`Block.Render.block/1`) are sent, as bare hidden inputs. Adding a field to a
`<:config>` slot without listing it drops its value on the next validate.
Use the kind its widget submits as: plain (`""` when nil), `{:radio, f}`,
`{:checkbox, f}` (`Input.toggle`) or `{:override, f}`
(`Input.override_toggle_group`). Hidden-only config that is a list or a nested
form belongs in the block body, not the slot.
`test/brando_admin/live/block_config_persistence_test.exs` compares what each
ref type posts with its config closed and open; add new ref types there.

### Villain (Rendering & Block Types)
| File | Description |
|------|-------------|
| `lib/brando/villain.ex` | Rendering engine (`parse/3`, `render_block/3`); block data management lives in `Brando.Content.Blocks` |
| `lib/brando/villain/parser.ex` | Parser behaviour: per-type render callbacks, `process_refs`, `render_block_slot/2` |
| `lib/brando/villain/block.ex` | Base block behaviour and macros |
| `lib/brando/villain/blocks.ex` | Block type registry (lists all available block types) |
| `lib/brando/villain/blocks/*.ex` | Individual block type implementations (text, picture, video, header, gallery, etc.) |

### Context & Traits
| File | Description |
|------|-------------|
| `lib/brando/content.ex` | Content context: CRUD for Block, Container, Module, etc. |
| `lib/brando/traits/blocks.ex` | Blocks trait for Blueprint schemas |
| `lib/brando/traits/blocks/prevent_circular_references.ex` | Stops a fragment from embedding itself |
| `lib/brando/blueprint/villain.ex` | Blueprint villain integration |

### JS Hooks
| File | Description |
|------|-------------|
| `assets/src/hooks/BlockField/index.js` | Reports settled uploads of dropped files; renumbers footnotes on update |
| `assets/src/hooks/Block/index.js` | Autosize textareas via `autosize` library; block-level field presence; `brando:block-mounted` |
| `assets/src/hooks/Form/visitBlock.js` | The one way to a block: opens what hides it, scrolls, moves the focus |
| `assets/src/hooks/SortableBlocks/index.js` | Drag-and-drop via SortableJS, fires `reposition` event; holds the dropped order until it is answered |
| `assets/src/hooks/PushSource/index.js` | The form's empty element that pushes go from when the hook's own element has blocks in it |

**Don't push from an element with blocks in it.** A hook's push (and `execJS` with a `JS.push`)
locks its element until the reply, and LiveView patches a copy of it meanwhile. A block that
moves to another row in that time is drawn without its fields: the live components in it
(`RenderVar`, a ref's) keep their ids and so their CIDs, and LiveView skips what it thinks
is still on the page. Push with `beside(hook).pushEvent(…)` instead. One push locks blocks on
purpose: a visit asks a collection to open from its own drawer (`BlockSlot`), whose lock keeps a
late answer from opening it. The guard is `test-support/blockLocks.js`, used in
`block-remount-work.spec.js`, `block-region-preview.spec.js` and `frontend-edit.spec.js`.

### Tests
| File | Description |
|------|-------------|
| `test/brando/content_test.exs` | Content context tests |
| `test/brando/villain/villain_test.exs` | Villain rendering tests |
| `test/brando/villain/blocks/ref_apply_test.exs` | Ref apply_ref tests |
| `test/brando_admin/components/form/block_field/` | Ops reducer, field ops, preview root, reload after save |
| `test/brando_admin/live/moved_block_content_test.exs` | Every kind of content a block holds, moved, edited and saved: add a new kind there |
| `e2e/playwright/tests/blocks/` | E2E tests (recovery, reorder, copy/paste, live preview, edit session, footnotes, media, …) |
| `test/support/edit_session_rejoin.ex` | Edit-session crash and rejoin through two real block fields (late rejoiner, unconfirmed ops, rows fixture); a rejoin test goes through it, never `EditSession.join/4` with built state |

---

## 3. Block Types

| Type | Description |
|------|-------------|
| `:module` | Standard block backed by a Module (template + vars + refs). Most common type. |
| `:container` | Groups child blocks. Has a container_id pointing to a Container record that defines allowed children and layout. |
| `:fragment` | References a shared Fragment. Read-only embed — edits happen on the Fragment itself. |
| `:module_entry` | Module block used within multi-blocks (when `multi: true`). Children of a `:module` block. |
| `:slot` | Owned collection under a module block or a rich-text field: a named region or a footnote. See [footnotes.md](footnotes.md). |

---

## 4. Schema Quick Reference

### Block Fields
```
uid, type (:module/:container/:fragment/:module_entry/:slot), active, collapsed,
description, anchor, multi, datasource, rendered_html, rendered_at,
source (Brando.Type.Module), identifier_metas (JSON), module_version, sync_uid,
slot_name, slot_kind (:region/:footnote), slot_module_set, slot_remap (virtual),
sequence, creator_id, module_id, container_id, fragment_id, parent_id, palette_id,
module_origin, container_origin, palette_origin (:local/:shared)
```

`module_version` and `sync_uid` are server-controlled and deliberately absent from
`@block_attrs` — see section 14.

`uid` goes into the marker comments of edit-mode pages. A new uid format, derived ones
included, has to pass `Block.valid_uid?/1`, which the changeset, proposals, recovery and
the markers all use. `Block.uid_sql_pattern/0` is the same shape for the doctor's query.

### Block Relations
```
belongs_to: container, fragment, module, palette, parent (self-ref)
has_many: children (self-ref), vars, refs, table_rows, block_identifiers
has_many through: identifiers (via block_identifiers)
```

### Var Types
`:boolean`, `:string`, `:text`, `:rich_text` (read from the pre-0.55 name `html`), `:image`, `:video`, `:gallery`, `:datetime`, `:color`, `:select`, `:file`, `:link`, `:form`, `:date`

### Ref Structure
- `name` (text) — matches `{% ref refs.name %}` in Liquex templates
- `data` — PolymorphicEmbed (types from `Brando.Villain.Blocks.list_blocks()`: text, picture, video, header, media, gallery, svg, map, etc.)
- Media associations: `image`, `video`, `gallery`, `file` (each belongs_to with `on_replace: :nilify`)
- Standard preloads: `Brando.Content.Ref.preloads()` → `[:image, :file, video: [:thumbnail, :file], gallery: [gallery_objects: [:image, video: [:thumbnail, :file]]]]`

### EntryBlock Structure (auto-generated)
```elixir
# e.g. Brando.Pages.Page.Blocks — table "<owner table>_<relation>"
schema "pages_blocks" do
  belongs_to :entry, Brando.Pages.Page  # or whichever schema
  belongs_to :block, Brando.Content.Block, on_replace: :update
  field :sequence, :integer
  field :marked_as_deleted, :boolean, default: false, virtual: true
end
# changeset(entry_block, attrs, user, recursive? \\ false)
```

---

## 5. Component Lifecycle

### BlockField
1. `mount/1` — assigns defaults (`outline_items`, `undo_stack`, slot drawer state, `live_preview_active?: false`)
2. `update(assigns, socket)` — catch-all: `initialize_blocks/2` (guarded by `blocks_initialized` so it runs once), then joins the edit session
3. `initialize_blocks` — builds `@seed_forms` (a uid-keyed map of mount-time seeds) and
   the op store via `assign_ops(Ops.from_entry_blocks(entry_blocks))`. `@root_order` is the
   store's render projection and is assigned **only** through `assign_ops/2`.
4. A long entry is **drawn in turn**: seeds for its first 12 blocks only, and the page asks
   for the others ("more_blocks", six at a time, after it has painted; all up to one it goes
   to). Only for a page that says it asks (`Form.Tabs.asks_for_blocks?/0`, from the script's
   connect params): any other, a test's too, gets all at once. Every root has its shell and
   its component from the start. One that waits has no form and gets no seed (`drawn?/2`): it
   renders `[data-block-waits]` and ignores every message but "draw", which brings the form
   the store makes then. So a message to a block must carry nothing that isn't in the store, and "is this block here?" in the page goes by an id only a drawn block has
   (`base-block-<uid>`), not by its shell's `data-uid`. Keep it that a step patches the
   block's own element: LiveView walks through everything in the element it patches, and the
   field's has all the blocks in it (55 ms per patch at 40 blocks, 139 at 115).

### Block
1. `mount/1` — attaches `Events.attach_block_events/1`
2. `update(assigns, socket)` — catch-all, runs on every parent re-render:
   - After first mount it **drops `:form` and `:children`** from incoming assigns — the
     block owns its form exclusively from then on. It also drops `:entry` for blocks whose
     module never reads it (`may_read_entry?/2`), so a replaced entry struct does not
     re-render the whole tree. One with another id comes through: the first save of a new
     entry gives it the id its edit session is found by.
   - `assign_new` for uid/type/multi/has_vars? etc — set once, never overwritten
   - `maybe_assign_children` → `maybe_assign_module` → `maybe_parse_module`
   - Parent updates do not render preview HTML; validation selects the required
     preview transport before rendering.
   - Sets `block_initialized: true`

**Key guard**: `assign_new` plus the `Map.drop` above are what stop a parent re-render from
clobbering local editing state (the clobber/FK-wipe class of bug).

---

## 6. Form & Changeset Patterns

### `to_change_form` vs `to_form`
- **`to_change_form(block_module, entry_block_or_cs, params, user_id)`** — runs `block_module.changeset(entry_block, params, user_id)` before wrapping in `to_form`. Used when you want the changeset pipeline to run (casting, validation).
- **`to_form(changeset, as: ..., id: ...)`** — wraps an existing changeset directly. Used when you've already built the changeset manually (e.g. after `build_block`).

### Building New Blocks
```elixir
BlockField.build_block(module_reference, user_id, parent_id, source, type)   # :module or :module_entry
BlockField.build_container(user_id, parent_id, source)
BlockField.build_fragment(user_id, parent_id, source)
```
`build_block/5` delegates to `Brando.Content.Blocks.build_module_block/5` (`module_reference`
is a module id or `{origin, id}`) and returns a changeset with `action: :insert`, stamped with
the module's current version. `build_container/3` and `build_fragment/3` return a plain
`Changeset.change/2` (no action); the caller sets `:insert` on the entry-block wrapper.

### Changeset Pipeline
```
block_module.changeset(entry_block, params, user_id)
  └─ cast_assoc(:block, with: &block_changeset/3 or &recursive_block_changeset/3)
       └─ Block.block_changeset(block, attrs, user)
            ├─ cast(attrs, @block_attrs)
            ├─ RefGuard.hold_module(user)
            ├─ cast_table_rows(user, definitions)
            ├─ cast_block_identifiers(user)
            ├─ cast_assoc(:vars, with: &block_var_changeset/5)
            ├─ VarGuard.drop_refused(:vars) |> VarGuard.follow_module()
            ├─ cast_assoc(:refs, with: &ref_changeset/3)
            └─ RefGuard.guard(user)
  at the write (prepare_changes): VarGuard.name_vars/1
```

`VarGuard.name_vars/1` stores two variables, or two cells of a row, with one key under a key
each: the last keeps it, as it is the one that prints, and the others get `key__2` and on
(`own_keys/3`, the names `brando_262` gave the stored ones). So an old revision, import or
recovery copy needs nothing of its own. A module and a table template with two are refused. A
write past the changeset can still store two: they print as the last one, and the block's next
save names them.

`recursive_block_changeset/4` adds `cast_assoc(:children)` (recursive) and
`BlockSlots.validate/2`. Both first drop row params that name a saved row the block no
longer has (`drop_vanished_rows/3`). For new blocks (nil ID): filters out `:replace` action
from refs/vars, sets `sync_uid`, forces `:insert` action.

### Table rows

A table row is named by its `sync_uid` from the moment it is added
(`add_table_row`), before any save and in every editor's form. The row posts it as
a hidden input, and the cast keeps it for a row without an id
(`Block.table_row_changeset/5`), each once per block; a saved row's is its own.
So params for a duplicate of a block have to leave it out
(`Blocks.duplicate_table_row/2`). A block that is brought back keeps them.

- `Block.TableRows` has the rows of a block's form and their keys (`keys/1`,
  `row-<sync uid>`), which name them to uploads, pickers and `owned_row_media`,
  and in the id of the `RenderVar` in each cell. None of it changes when a save
  gives the row an id. Read the rows with `entries/1`, never as
  `form[:table_rows].value`: with no change in any row that is what the browser
  posted, a map by index.
- Three lists are settled in `validate_block` params before the cast: a table's rows
  (`TableRows.settle/3`), a gallery's pictures with their captions
  (`GalleryPictures.settle/3`) and a selection (`settle_selection/3` in `Block.Events`).
  The browser posts every row it shows, so what differs from the form's rows happened
  since it was rendered. What its editor did is the difference from the order the server
  numbered the rows in, and is done to the rows the form has (`Block.PostedList`, with
  `Ops.merge_list/4`). The rows and the event's `_target` get new indexes. What a picture
  is, and who put it in, comes from the form: the page has no say in it.
- A gallery's form has inputs for a caption of every picture. A caption is stored once
  somebody writes something in one: the empty ones that are made to be shown
  (`GalleryObjectOverride.for_objects/3`) are in no op. The inputs have the caption's name
  where other lists have an index, so they stay the same ones when another is stored.
- Every DOM ID in a row of these lists has the row's name, down to the inputs in a table's
  cells (`inputs_for`'s `id`), and none its place. LiveView goes on with an element by its
  ID and leaves the text in the one with the focus alone: with a place in the ID, a row that
  a colleague drags past the one somebody types in gets the input, and their text.
- With `:collaborative_text` a page sends what is typed as a change of a shared text, with the
  names it has for the rows the text is in (`Ops.text_field/3`): another can have moved them
  since it was drawn. A change that is answered with an error, as its row is gone or the text
  is another one by now, goes once more as typing (`sentBack` in `Presence/unstored.js`).
- What is typed in a row, for a picture or for a picked entry that is gone by then has no
  place. Its author gets it as a draft, on offer with the text to copy
  (`keep_typed_in_gone/3` in `BlockField`): told by the block's form when that knows the row
  is gone (`keep_typed/3` in `Block.Events`), else when the op comes back from the session
  (`Ops.set_in_gone_rows/2`). It is set nowhere. Typed again, it takes the place of the offer
  before (`Drafts.typed_again/3`).
- A page posts the inputs for a list's order and for a removal with everything else. They say
  what its editor does when the event names them (`PostedList.order/5`).
- The notes of a picked entry (`identifier_metas`) go with it, and one that is picked starts
  without any (`follow_picks/3` in `Block.Events`). They are named by the entry and not by its
  row, so a draft has what was in one that is gone as something in that row
  (`Ops.in_row_of/2`): it has a place as long as the entry is picked.
- In the op store a removal wins (`Ops.put_table_rows/4`): `removed_rows` keeps
  the name of a removed row, so a cell edit, a move or a browser's old list
  that still has it changes nothing, in either arrival order, after a save and
  after a rejoin.
- A list op merges table rows cell by cell, and a row's `"sequence"` is its place
  in the list, not a change to it.

### validate_block — Two Variants

**Child block** (`"child_block"` params):
1. `apply_changes(changeset)` to get struct with in-memory modifications
2. Take table_rows as they are saved, removed ones included; new rows come from the params, by `sync_uid`
3. Restore `original_block_identifiers` from socket assigns
4. Clear vars/refs for new blocks (nil ID) to avoid duplicate PK warnings
5. `Block.block_changeset(block_for_changeset, params, user_id)`
6. `should_force_live_preview_update?/3` (see below)
7. `render_and_update_block_changeset` → `Block.assign_block_form/3` with `target:` (assigns `:form`, emits the field op)

**Entry block** (`"entry_block"` params):
1. Use `changeset.data` (original DB values) as base — NOT `apply_changes`
2. Same filtering: persisted table_rows, original block_identifiers, clear vars/refs for new
3. `block_module.changeset(block_for_changeset, params, user_id)` — runs full pipeline including `cast_assoc(:block)`
4. `should_force_live_preview_update?/3`: a block that owns children (container, slot, multi, or one with children) flipping `active: false` → `true` has its root rendered from the store
5. `render_and_update_entry_block_changeset` → `Block.assign_block_form/3` with `target:` (assigns `:form`, emits the field op)

**A row without an id** (in a block that is new, a copy or moved) is made from the posted
params alone, where a saved one keeps what was not posted. So what the page has no field
for has to come from somewhere else: a hidden variable posts all it holds (`carried_var/1`),
and the server puts back a ref's from the block's form (`restore_unposted_refs/2`: a ref in
an `{% if %}`). So it does when the page sent the block before
it heard of the save that gave the refs their ids: they are found by name and get them. The
form says which refs there are. One posted by an id the form does not have was reset, here or
by another editor, and stays away.

**Critical difference**: entry_block uses `changeset.data` as base; child_block uses `apply_changes`. This is because `cast_assoc` for entry_blocks compares params against `data` — using `apply_changes` would bake in previous edits and `cast_assoc` wouldn't detect them.

---

## 7. Event Flows

### Validation Flow
```
User types in a block form
  → phx-change="validate_block" (target: the block's @myself)
  → Events.handle_block_event("validate_block", params, socket)
  → build the changeset from params
  → Block.assign_block_form/3   ← the chokepoint: assigns :form AND emits
                                   the changed fields as an op to BlockField's reducer
  → maybe_update_live_preview_block()
```
There is no form handoff to the parent. The block keeps its form; the parent gets a param
diff. See "Block Editor: single-owner state & ops" at the end of this file for why.

### Save Flow
```
Form sends: send_update(BlockField, event: "fetch_root_blocks", tag: :save)
  → BlockField materializes every root from the op store in ONE pass
    (Ops.materialize_root/2) — no messages to blocks, no collection cascade
  → send_update(form_cid, event: "provide_root_blocks", ...)
```
After the save completes, `reload_all_blocks/3` hands mounted roots a fresh form via
the `replace_form` cascade, so blocks stop diffing against pre-save nil-id data. It skips
a root only when `holds_persisted?/2` proves its mounted form already equals the saved row
(no store diff in its subtree, seeded row and materialized state both snapshot-equal to the
reload); everything else is re-seeded. Other reloads (hard reset) re-seed every root.

### What an editor does with a block
```
Block event ("duplicate_block", "copy_block", "paste_block", "paste_child_block", "delete_block"),
the module picker's pick, the outline, the field's own menu
  → BlockField, naming blocks by uid
  → content and place read from the store (`stored_block/2`, `Ops`), the change applied to it
  → the mounted parent or block is told what to show
```
An action never asks a component for its changeset: the block, the blocks in it and its
parent need not be mounted. A new action follows the same shape: the uid to the field, the
store first, then a message a missing component can lose.

What was handled before a click is not always in the store when the click gets there. A
form's edit goes block → field, like the click, and is. A ref's or a variable's change
(`commit_ref_data/2`, `update_block_var`) goes component → block → field, one message more.
Shared text being typed and a colleague's change are in the session first, and come to the
field by a broadcast and a message. So what copies or removes a block goes with
`Block.send_action/2`: once the session has answered, one turn through the LiveView, as a
save does (`Form.ask_for_rows/4`). With more turns than that, a save clicked right after a
delete would not have it. `test/brando_admin/live/block_actions_store_test.exs` runs each
with the components taken out (`unmount_block/2`, `unmount_children/2` in `Brando.LiveCase`);
add yours there.

### Copy / Paste Flow
Copy stores the block as the store holds it, `%{block, type, parent_module_id, label}`, in
**`Brando.Cache` under `{:block_clipboard, user_id}`** (4h TTL, tenant-scoped) — never in the
socket. That is what
makes paste work **across entries and across schemas**: any BlockField the same user mounts
reads the same clipboard.

* `initialize_blocks/2` hydrates `clipboard_meta` + `paste_multi_module_id` from the cache.
  Root and container paste buttons are shown by CSS from `data-paste-allow`, which is
  rendered from `clipboard_meta`, so without that hydration a freshly opened entry shows
  no paste buttons.
* **A paste never consumes the clipboard** — one copy pastes into as many spots and as many
  entries as the user likes. The only way out is the block field's actions dropdown
  (`clear_clipboard` → `Brando.Cache.del/1` + `assign_clipboard_meta(socket, nil)`), which
  names what it holds from the `label` snapshotted at copy time. Because a clipboard can
  legitimately sit there for hours, the pills are faded out until their `.block-plus-wrapper`
  is hovered (opacity only — `pointer-events: none` would take them out of Playwright's
  hit-target check).
* Paste forces `source:` to the **target** field's `block_module` (`duplicate_block/2`'s
  `:source` opt, applied recursively) — `source` names the join table `list_orphaned_blocks/0`
  reaches a block through, so a cross-schema paste must re-source.
* A copy has **galleries of its own**: images/videos/files are library assets and stay
  shared, but a gallery is owned by its ref or var, so sharing the row would make the copy's
  edits hit the original. In the editor a ref's is a change of the new ref, written by the save
  that writes the copy (`galleries: :unsaved`), and holds media not saved yet. A var saves only
  a gallery's id, so its copy is a real DB insert (`Galleries.duplicate_gallery/2`): duplicate
  and paste ask first whether the editor may change the entry and the parent is there
  (`if_allowed/3`). Proposals write both at once. The original is read as part of its block,
  whatever the editor's groups may do with galleries.

### Insert / Delete / Reorder
All are **ops applied to the store** (`Ops.apply_op/2`), not list surgery:
`{:insert, uid, at, diff}`, `{:insert_child, parent, uid, at, diff}`, `{:move, uid, to}`,
`{:reorder, uids}`, `{:reorder_children, parent, uids}`, `{:move_to_parent, uid, parent, at, names}`,
`{:remap_slot, uid, destination, params}`, `{:delete, uid}`. BlockField applies them itself,
at any level. A mounted block changes its own list first, and sends the op through
`Block.emit_block_op/2`, only for a drag or "Move up"/"Move down" of the blocks in it
(`reposition`), files dropped on it (`insert_media_drop_children/2`) and a region or footnote
it opens for the first time (`add_collection/6`). A block put in meanwhile is not in the
order such a block sends, so the field answers with the store's when the two differ. Blocks
read their position from the `list_index` prop supplied by the keyed `:for` — never from a
form's `sequence` field, which is stale by design. A place that is used later, as the module
picker's, names the block it is above, or `:end` (`find_place/3`): its number can be another
block's by then.

A move to another parent carries the place and **nothing in the block**: what a colleague
changed in it stays, whichever op the session gets first. Its diff stays one against its saved
row, and `BlockField.fill_moved/3` makes it whole when a root's params are cast
(`root_params/3`; `Ops.materialize_root/2` alone has only its changes), since under the new
parent it is a new row (`moved_child_changeset/2`). So the moved block mounts as new rows, without
their ids.

**A row has one name for life, and no other** (`Ops.identity/2`): a ref its `uid`, a variable or a
cell its `key`, a table row its `sync_uid` (`TableRow.name/1`: `r<id>` for one stored without), a
link its `identifier_id`, a picture its `uid` (`GalleryObject.name/1`: `g<id>` for one stored
without). Ops, authors, drafts and what a page sends name rows so, and never by an id, which is
another one once a block that moved is saved. So an edit from before a save or a move lands on the
row, and nothing is renamed. The ids are put in when the params are cast (`Ops.with_saved_ids/2`, in
`fill_moved/3`), through the one lookup there is (`Ops.saved_rows/3`): the row with the id, else the
one of the name, and a saved row for one param alone. An id in an op (`Ops.identity_only/2`) says
that the row is saved, and nothing else, so BlockField gives those of a moved block theirs
(`Ops.with_ids_of/2`). Two saved ones with one name are each named by their id: a variable or a cell
by a `twin_id` beside its key, a table row as one stored without a sync uid, and go on so when the
other one is taken out. Whatever writes a picture as a new row (a moved block, a copy, a
translation, a restore, a proposal) gives the row the name it had, before its id is dropped. A name
counts within its gallery alone, as a copy keeps those of the original. A ref keeps its gallery,
unless something in it changes, by `gallery_id`, which is all it has in the save's changeset. Its
form has what the gallery holds too (`show_galleries/2`), so make every form of a stored block with
`as_shown/3`. An edit its old component sends after the move (an upload delivered to
it) is shown by a refresh. Another editor's move is shown with the parent it was shown under
letting go first (`release_moved_away/1`), since a child shown in two places in one render
arrives in the new one as LiveView skip markers (empty boxes). Text typed into the old element
and not yet sent is carried to the new one by `Presence/pendingInputs.js` (`went`/`came`): only the
block's own inputs, since its children's inputs inside its element have the same names.

---

## 8. Parent-Child Communication

### Upward (Child → Parent)
- **`block_op`** — the main channel. Carries a named op with **param diffs, never changesets
  or forms** (`Ops.block_diff_params/1`).
- **The block's own actions, by uid**: duplicate, copy, paste and delete with
  `Block.send_action/2`; `move_child`, region remaps, `preview_root` and `media_drop_pending`
  with `Block.send_to_block_field/2`. So does `open_footnote` for a note the block's own list
  lacks. One it shows opens at once: a visit to a block in it waits for the answer to the click.
- **`register_block_wanting_entry`** — sent to the Form, not the parent: a block whose module
  reads `entry.*` registers for the targeted entry fan-out.

### Downward (Parent → Child)
- **`replace_form`** — the ONLY sanctioned form handoff after mount. Used post-save and on
  applying other editors' ops, and it cascades down the tree. Anything else re-introduces the clobber
  class.
- **What the store already took**: `insert_child`, `release_children`, `reorder_children`,
  `show_collapsed`, `open_slot`. The component shows it and emits nothing; one that is not
  mounted loses nothing.
- Edits and news for a mounted block: `update_ref`, `update_ref_data`, `update_block_var`,
  `update_entry_field`, `replace_entry`, `module_updated`.

> Blocks never hand forms upward and never confirm positions: position comes from the
> `list_index` prop. See "Block Editor: single-owner state & ops" at the end of this file.

---

## 9. Recovery

The edit session stores each account's unsaved blocks with the rest of its unsaved
work, and nothing else does: see "Unsaved work" in
[brando-admin-forms](../brando-admin-forms/SKILL.md) for the whole path. For blocks:

- `BlockField.Recovery` is pure. `work/4` gives an account's edits, one per block at
  `["blocks", field, uid]`: a new block whole (its children are edits of their own, with
  `parent`, `after` and `at`), else the fields, the place and the removal that are the
  account's, each field with the checksum of what was saved. `restore/4` turns them into
  ops on what the field holds now, and says which blocks have no place any more. What of
  an added block, or of a value, is whose is `BlockField.OwnWork`'s to say.
- A block that is taken out goes on holding what others had in it: `Ops.taken_out/1`
  gives those blocks from `bins` with the account that took each out, and their edits
  are `gone?`, which no save counts as stored. When the rows are written without the
  block, `Flush.rows_written/4` keeps the edits until a `-kept` copy has them.
- The session has no rows. A block field tells it what was saved where a block is first
  changed (`EditSession.saved_parts/3`), before the op that changes it.
- Block forms carry `phx-auto-recover="ignore"`: a block's form is never posted again
  after a reconnect. The page sends the inputs it holds by address (the block's uid, the
  names of the rows around the input, its name), and `"take_inputs"` in BlockField puts
  each into the store. No Block component is asked, so a block needn't be mounted. A new
  kind of input in a block needs nothing here if its name says where it is; a list in a
  block that is sorted or dropped by position does (`TypedInput.rows_left/1` for table
  rows).
- A restored edit is an op like any other. Don't put a block back by building a
  changeset from params, and don't send a Block component its text.
- One block whose copy can't be made is left out and logged by the kind of error
  (`EditSession.Recovery.unread/1`). The others are stored.

Tests: `unsaved_blocks_test.exs` and `table_row_upload_test.exs` under
`test/brando_admin/live`, `block_field/recovery_test.exs`, and
`e2e/playwright/tests/blocks/offline-typing.spec.js`.

---

## 10. Live Preview

### Enable/Disable
`live_preview_active?` and `live_preview_cache_key` are attributes, rendered down
the tree in one pass:
```
Form (assigns) → BlockField attrs → root Block attrs → child Block attrs
  → no local HTML render; the initial full-page render already supplies it
```
Do not reintroduce a `send_update` per block for this: each one is its own
render and diff frame, which made opening the preview at 115 roots take 115
frames over ~0.8 s. A newly mounted block receives the attributes like any
other, so it needs no status query.

### Rendering
- **`render_and_update_block_changeset(changeset, entry, has_vars?, has_table_rows?, render_html? \\ true)`** — renders a child block's template, puts `rendered_html` and `rendered_at` into changeset
- **`render_and_update_entry_block_changeset(...)`** — same arguments, but navigates through the entry_block wrapper to the nested block
- They render a placeholder for the blocks inside, which the preview keeps as it shows them.
  A block's own form has them as they were when it mounted, so a render that must include them
  (`should_force_live_preview_update?/3`: a block that owns children is switched on again) is
  the root's, from the store: `maybe_update_live_preview_block(socket, true)`.
- The final `render_html?` argument comes from `render_live_preview_block?/1`.
  Slots, blocks in slots and single modules with children have their root
  rendered from the store and patched instead (`BlockField` "preview_root"), so
  their local validation skips HTML rendering. Media ref changes skip it before a reload.
  Entry-field updates refresh editor splits; Form renders the full preview.

### Update Trigger
After validate_block: `maybe_update_live_preview_block()` sends incremental HTML
or requests a full refresh. Form coalesces full refreshes before collecting
BlockField state; save/share collection remains separate.

### Reorder and preview
Reorder is a store mutation the BlockField applies in one place, so a preview
update after it waits on nothing: blocks do not confirm their new positions.

---

## 11. Common Pitfalls

### Duplicate PK Warnings
When using `apply_changes()` followed by another changeset call, clear embedded associations with nil IDs for new records:
```elixir
if is_nil(block.id), do: Map.merge(block, %{vars: [], refs: []}), else: block
```

### NotLoaded Guards
Always check for `%Ecto.Association.NotLoaded{}` before passing to `put_assoc` or `Enum`:
```elixir
case block_cs.data.block_identifiers do
  %Ecto.Association.NotLoaded{} -> []
  nil -> []
  identifiers -> identifiers
end
```

### Filter `:replace`/`:delete` Actions
Changesets from `get_assoc` after `cast_assoc` may have `action: :replace` or `:delete`. Filter them out before reusing in `put_assoc`:
```elixir
|> Enum.reject(fn cs -> cs.action in [:replace, :delete] end)
```

### Use `changeset.data` as Base for validate_block (Entry Blocks)
Using `apply_changes` as base causes `cast_assoc` to not detect changes (they're already baked in). Use `changeset.data` (original DB values) and let params drive change detection.

### Store `original_block_identifiers`
Stored at mount via `assign_new`. Used in validate_block so `cast_assoc` can match existing records by ID instead of seeing nil-ID duplicates.

### New Records in `put_assoc`
Use **maps** (not nil-ID changesets/structs) for multiple new records. Ecto creates distinct insert changesets for each map.

### Drop Association Keys When Converting Structs to Maps
When building maps for `put_assoc`, drop association keys (`:block`, `:module`, `:parent`) that might contain `NotLoaded` values.

### Blocks From Stored Versions
Only `Brando.EntryDocument` decodes a stored entry (a revision, a pending translation, what a receipt keeps for undo). It holds blocks, vars and table rows as they were stored: fields added since (`module_version`, `sync_uid`) are missing keys, and `block.sync_uid` raises `KeyError`. Read them with `Map.get/2`, and ask `held?/2` before you take a missing or unloaded relation for an empty one. A module, image or identifier is in it by id alone (`with_references/1`). What each kind of key means to a restore and a comparison is in its moduledoc.

---

## 12. DOM ID Conventions

| Element | ID Pattern |
|---------|------------|
| Block component | `"block-#{uid}"` |
| Child block component | `"#{parent_id}-child-#{child_uid}"` |
| Entry block form | `"entry_block_form-#{uid}"` |
| Child block form | `"child_block_form-#{uid}"` |
| Entry block wrapper | `"base-block-#{uid}"` |
| Child block wrapper | `"child-#{uid}"` |
| Block field container | `"block-field-#{block_field}"` |
| Module picker | `"block-field-#{block_field}-module-picker"` |
| BlockField wrapper | `"#{id}-wrapper"` (with `phx-hook="Brando.BlockField"`) |

**Rule**: Never use database IDs for DOM identification — always use UIDs. New records don't have database IDs yet, and using nil IDs causes component remounting.

---

## 13. JS Hooks

### `Brando.BlockField` (`assets/src/hooks/BlockField/index.js`)
- Tells the field when an upload into a block made for a dropped file has settled
  (`MediaDrop`), and renumbers footnotes on update. What the page holds of unsaved typing is in
  `assets/src/Presence/unstored.js` (§9)

### `Brando.Block` (`assets/src/hooks/Block/index.js`)
- **Purpose**: Auto-resize textareas, and block-level field presence for root blocks
- Uses `autosize` library on elements with `[data-autosize]` attribute
- Re-runs on `mounted()` and `updated()`
- Pushes `block_focused` (`{uid, field, label}`) on focusin/pointerdown and `block_blurred`
  (`{uid, still_inside}`) once focus settles; `.ref_block` elements skip both
- Sends `brando:block-mounted` (`{uid}`, bubbles) whenever a block is drawn, as the BlockSlot hook
  does for a collection. Whatever marks a
  block (presence in `fieldPresence.js`, note counts, translation work) or waits for one listens
  for it, never a timer or a scan. It comes in the middle of the patch, before the hooks inside
  the block have mounted

### Going to a block (`assets/src/hooks/Form/visitBlock.js`)
- `visitBlock(uid, then, options)` is the only code that scrolls to a block or waits for one. It
  opens the form tab, collapsed blocks and closed drawers around it; the caller's `then(block)`
  marks and says where to go (`to`, `align`, `instant`, `focus`). `then(null)` is a block that is
  not on the page: the visit stands until it is drawn
- A collapsed block it opens is open in this editor's own view (`data-visit-open`, sticky,
  `uiCommands.js`), never through the checkbox: that would be an edit, for every editor. The class
  `collapsed` says what is shown here, the checkbox what is stored
- One visit at a time: the next one, or the editor's own wheel, touch, pointer or key, ends it.
  With `focus: true` typing does not, except in a text field: it has nowhere else to go yet
  Anything asynchronous on the way (a drawer, a reply, a text that binds) checks its signal
- The server sends `b:visit_block` (`{uid}`) for a block it added, moved or put back; markup
  dispatches `brando:visit-block`. `b:scroll_to` is for entry fields
- A visit that answers a push takes its place in the order when the push leaves (`expectVisit`),
  and its answer is dropped if the editor has moved on since. The Form hook knows those pushes by
  name (`NAMES_A_BLOCK`): add a new event that ends in `b:visit_block` there

### `Brando.SortableBlocks` (`assets/src/hooks/SortableBlocks/index.js`)
- **Purpose**: Drag-and-drop reordering via SortableJS
- Config: `handle` from `data-sortable-handle` (default `'.sort-handle'`), `animation: 150`, `forceFallback: true`
- **`onEnd`**: Pushes the `data-drop` event (default `reposition`) with `{old: oldIndex, new: newIndex, to: to.dataset, from: from.dataset, ...item.dataset}`, then renumbers footnotes
- Prevents `phx-blur` from firing during drag (`focusout` stopImmediatePropagation)
- Optional grouping via `data-blocks-wrapper-type` for cross-container drag
- While a row of any sortable list is held, `hooks/shared/heldRow.js` gives each patch the
  lists as the one before drew them, and the editor the order they saw again after it. The
  drop is done to the order the server has

---

## 14. Module Saves Are Site-Wide Migrations

Saving a module re-syncs **every block that uses it, in every entry**:

`Content.update_module` (generated by `mutation :update, Module`) → `Blocks.render_entries_with_module_id/2`
→ `list_block_ids_using_module/2` → `sync_blocks/3` → `Blocks.sync_module/2`
(one `Repo.update/1` per block, all of them locked before they are read), then the entries holding those
blocks are queued for re-render.

### Rules

- **Nothing is deleted.** Refs and vars the module no longer defines are
  retained. A removal cannot be told apart from a rename here, and the data
  belongs to the editor. Orphans lie dormant — the template does not reference
  them — until an explicit upgrade resolves them.
- **`Module.version` counts definition revisions**, bumped by
  `Brando.Trait.ModuleVersioned` when `Brando.Content.ModuleDiff` says the change
  was effective. It is also an optimistic lock: a save over a revision the editor
  never saw raises `Ecto.StaleEntryError`.
- **`Block.module_version` is how far that block got.** `sync_module/2` stamps it
  only when every ref and var the block holds still has a definition of a
  compatible type behind it. Anything else — an orphan, a retyped ref, or a
  failed write — leaves the block behind, findable via
  `Blocks.list_stale_block_ids/2` and `count_stale_blocks/2`.
- **A `media` module ref is a slot, not a type.** It legitimately drives
  picture / video / gallery / svg / file block refs, each of which has a `MediaBlock`
  clause in `apply_ref/3`. Use `Brando.Villain.Blocks.ref_types_compatible?/2`
  rather than comparing structs — treating that as a retype puts a warning in
  front of every media module edit.
- **Never trust `module_version` from params.** It is not in `@block_attrs`. An
  entry editor opened before a migration must not be able to save its way to
  claiming it is current.
- **An entry save writes onto the saved rows of the blocks whose form copy is stale.**
  `Blocks.sync_written_blocks/1` runs in `Brando.Query.Mutations`'
  `create_with_changeset`/`update_with_changeset`, after authorization and with
  the entry locked. It locks the saved blocks that the save changes, moves or
  deletes, in the order of their ids: whoever locks several rows takes the entry
  first, then its blocks by id, or two saves end each other. A
  saved block whose refs or vars the save writes is stale when its saved
  `module_version`, refs or vars differ from the changeset's data (timestamps
  aside); the stamp against the module's version is not the test (equal
  counters hide a Reset or Accept, a settings-only module save keeps the
  version, and an unstampable block would sync on every save). A stale block
  is rebuilt from the saved rows with the save's changes on top (per ref,
  the settings it changed; a var or ref the form adds that is saved under
  the same key or name is that row). No `sync_module/2` and no module read:
  a module save, Reset and Accept have synced the saved rows, and a sync
  would put the module's settings over another editor's (a picture's
  classes, a video's playback). The form rendered its stale copy, so
  `update_with_changeset` queues the entry's render after commit when the
  sync changed the changeset. A current block is written as the form sends
  it. Left alone: new blocks, blocks only moved, and blocks whose
  `module_version` the save sets (a revision's working copy). One query to lock
  when a saved block is changed, moved or deleted, and two more when refs or
  vars are written.

### Classifying a pending module change

`ModuleDiff.diff(old_module, new_module_or_changeset)` returns a `%ModuleDiff{}`;
`classify/1` gives `:none` | `:metadata` | `:render` | `:compatible` | `:destructive`
(most severe wins) and `effective?/1` is `classify/1 != :none`. `destructive?/1`
gates the module editor's confirmation dialog; `summary/1` gives the lines it
shows.

`Module.uid` is lineage identity for definition imports and saved-content
transfers. Configuration → Content transfer resolves lineage to a
destination-local ID and stamps new blocks with the destination module version.
The module list's own Import / export (copy/paste of definitions) mints fresh UIDs
at version 1.
See [Content import and export](../../../guides/content_transfer.md) for the
archive, dependency, permission and recovery contracts.

---

## Block Editor: single-owner state & ops

Each block is its own `live_component` and **owns its editing state exclusively** —
after first mount, a parent re-render can never overwrite a block's form (`Block.update/2`
drops incoming `:form`/`:children` assigns once initialized). Forms never travel between
components. The parent (`BlockField`) owns **order + structure + a uid-keyed param-diff
store** (`BlockField.Ops` — a pure, unit-tested reducer over
`{order, parents, child_order, diffs, statuses, db_ids, row_order, keys, deleted}`).

- **Every mutation is a named op applied by the reducer.** Children emit
  `{:update, uid, params_diff}`, `{:insert_child, parent, uid, at, params}`,
  `{:set_field, uid, path, value, rev}`, `{:reorder_children, parent, uids}`, `{:delete, uid}` etc.
  via `Block.emit_block_op/2`;
  BlockField applies its own ops for root-level structure. Ops carry **param diffs, never
  changesets or forms** (`Ops.block_diff_params/1`: persisted records diff by changes, NEW
  records snapshot full applied state — builders pre-populate changeset *data*, so a
  changes-only diff would drop `module_id`/vars/refs).
- **The chokepoint: `Block.assign_block_form/2,3`.** Every handler that rebuilds a block's
  form MUST assign it through this helper — it assigns `:form` AND emits the op for the
  fields that changed (see "An event sends the fields it changed" below), keeping the
  store save-complete. Assigning `:form` directly
  is reserved for render-artifact stamping (`rendered_html`/`rendered_at`).
- **Save/preview/share materialize from the store** (`Ops.materialize_root/2`): sequence
  derives from list order (never from diff `"sequence"` keys), db ids re-attach so
  `cast_assoc` matches rows, untouched blocks reduce to id-only params (no SQL), render
  artifacts are stripped. There is NO gather protocol, NO propagate flag, NO position-ack
  handshake — do not reintroduce them.
- **Blocks receive their position as the `list_index` prop** from the keyed `:for`
  (`:key` on uid) — never a form's `sequence` field (stale by design). An action names the
  block it goes by, and the field finds the position in the store.
- **Rendering derives from the store, seed forms are maps.** BlockField's keyed `:for`
  iterates `@root_order` (the store's projection, assigned ONLY via `assign_ops/2`);
  parent blocks iterate their `@block_list`. `@seed_forms`/`@children_forms` are
  uid-keyed maps read once at a component's first mount — put on insert, drop on
  delete, never reordered, never reconciled. There is no parallel ordered form list —
  do not reintroduce one. In the editor on the website a block mounts whenever the
  selection moves to it: its root's seed is made anew from the store then, and each
  block on the way hands on what it is given (`follow_focus` in both components).
- **A form has errors to show only when a save has refused its block** (`@refused`, from
  the Form's "show_refused"): `as_shown/3` then keeps the params of the refused fields,
  and `Block.child_form/2` makes a refused child's form of its changes. Every other form
  is made without params, of the rows.
- **The ONLY sanctioned parent→child form handoff after mount is `replace_form`**
  (cascades down the tree): used post-save (re-seed with fresh db ids) and when other
  editors' ops arrive. Anything else re-introduces the clobber/FK-wipe class.
- **Media commits: use `Block.commit_ref_data/2`** for one-shot ref commits
  (picker select / reset / upload-complete / image-editor) — never raw
  `send_update(..., event: "update_ref_data", ...)`. Not for per-keystroke updates.
  Related helpers: `Block.current_block_data_map/3` (ref_data payloads),
  `Block.resolve_ref_association/4` (display-media resolution),
  `Block.push_image_editor_init/3` (image editor from blocks).
- **Multi-user editing goes through the entry's edit session** (`Brando.EditSession`,
  one process per open entry, Livebook's model). No block is edited outside a session: a
  new entry and a revision's working copy have one of their own (`:private_session` on the
  Form, `SharedText.session_ref/1`), whose key names the creation or the copy. Each BlockField's store is a replica
  (`BlockField.Replica`): BlockField's `apply_block_op/3` applies a local op at once, records
  it as pending (`Replica.local/2`) and casts it to the session, which applies it with the SAME reducer, gives it a revision and broadcasts it;
  other editors' ops arrive as `{:edit_session, field, message}` (routed by the form
  hooks) and go onto the replica's confirmed state with this editor's unconfirmed ops
  replayed on top, so everyone converges on the session's order. There is no snapshot
  shipping and no late-joiner request: a joiner gets the session's state. Remote changes
  refresh affected roots through `replace_form` (coalesced); a root the local user works
  in (`@local_focus`) is refreshed without re-booting the focused input
  (`remount_js: :skip_focused`) and once more when they leave the field. Save, preview, share and recovery copies
  read `EditSession.fetch/3`; after a save the BlockField hands the saved rows to
  `EditSession.rebase/5`, which replays the ops that arrived during the save, over what the
  save left (below), and moves every replica onto the new rows. A first save does the same in the
  creation's session and then joins the entry's with what is left (`reload_state/4`). A working copy of a revision is a
  page and a session of its own (`Form.WorkingCopy`), and what it has is unsaved CHANGES on top of
  the current rows. The first BlockField to come to the session puts them in as it joins
  (`join/2` → `EditSession.seed/3`, `copied/2`): what the copy's drafts say, or the revision's
  blocks through `Ground.replace/5` (blocks the entry lost come back with new uids, the same each
  time). A block field the
  revision is from before comes as nil, and keeps the entry's rows: an empty list empties it. A copy's diffs hold only what
  the revision has otherwise than the rows (`whole: true`): a whole block would put the rest
  back over what a colleague saves there. Whoever writes the entry tells its session and those of its
  copies (`EditSession.tell_copies/2`, a carry). A saved copy is over for every form that shows it
  (`EditSession.copy_over/1`), also when a revision is activated from it. What the copy replaces in
  the entry's session is noted there by the copy's session (`EditSession.copy_ref/3`: the ID is
  in an address anybody can follow, and gives each a copy of their own) (`EditSession.note_copy/3`,
  `EditSession.Replaced`), as the ids of those operations: a reload or another tab taking over has the
  same boundary, and a session that has died since took the note along, so nothing is replaced. Operations on what
  the revision says nothing of aren't replaced: a block field, a column of a block or of its rows,
  a key in a ref's data (`EntryDocument.says?/2`). Nor are those on markup when the copy is of
  somebody whose save puts it back (`RefGuard.without_markup/1`). In a block, ref or variable it lacks they are, as
  the copy takes that out. When the copy is saved, or its revision activated,
  `EditSession.sync_saved/2` drops exactly those operations from the entry's session, by the
  copy's note (`SharedText.settle_copy/3`), and what others have done since stays, on the rows
  the copy wrote. It goes right after the write, before any callback, which can fail. What the
  save left in the copy is in drafts of the entry's from then on (`Drafts.Store.end_copy/2`).
  Anything that replaces the editor's blocks
  wholesale must go through the session as ops or get a private session like this — never
  leave the session holding work the editor no longer shows. Writes outside the editor (Assistant apply, revision
  activation in `Revisions.set_entry_to_revision`, content transfer, stale-block upgrades in
  `Brando.Content.StaleBlocks`) call
  `EditSession.sync_saved/2` (`Settlement.unsaved/5`), which waits for the surrounding
  `Brando.Repo.transaction/2` to commit (`Brando.Repo.after_commit/1`) and is dropped on
  rollback — never sync from uncommitted rows. A rebase that reloads the Form's rows while a
  save has collected its blocks but not written them makes the Form collect again
  (`recollect_blocks/2`): blocks collected from the old rows would delete what the other
  write added. A block's lists of rows (refs, vars, table rows, picked entries, and the
  pictures of a gallery) merge by row in such a carry, and a field op made before it takes the saved rows as its list, not the names its
  editor saw: either way a row the write added stays. If the session
  dies, each replica rejoins with what it holds. The session takes all of it for a field
  nobody has begun on (`Data.begun?/2`): a page that only follows, or was opened just then,
  seeds it with the bare rows. Once somebody has, or the entry has been saved since, the
  joiner is LATE (`:late` in the join and its reply): what it holds of the others' is older
  than what they have, and the session takes nothing of it. The field brings its editor's own work after the join
  (`BlockField.LateWork`), and a change made without having seen what it would replace
  doesn't replace it: one no session had confirmed goes in, but not over what somebody
  has done since the replica's last state, and one this session has had is earlier than
  whatever is there instead (`Replica.seen/1`, `Data.began/2`). All of it goes in part by part,
  as a draft does (`Recovery.restore_parts/4`), but for a block out of the bin or into a slot.
  Comparing and writing are one step: `EditSession.submit_late/5` takes the ops when nobody else
  has touched the blocks they are about since the revision they were compared with
  (`Data.changed_since/5`), or answers with what there is by then, and they are compared again.
  What stays out goes to a draft of its editor's, offered at once (`Form.Drafts.keep_late/2`).
  A rejoin reads the rows again: a save of a text doesn't
  show in what the join compares. A field that can't join (`edit_session: :failed`) applies no op,
  is inert and stops a save. `open_again/1` tries the same rejoin when something is to go in it
  or it is to be saved. The session keeps the row names of the blocks a
  joiner can still name as they were, for events made before the join: those its first
  save wrote (`:wrote`), and those it had loaded with other rows than the session's. The
  session tracks the last op seq it handled per client and returns it with every
  state/rebase, so `Replica.reset/2` drops pending ops it already folded in. A carry
  conflict (another save removed a block this editor had unsaved work in) comes back to
  that editor as a new block (`<uid>-kept`, or `-kept-2` and on when taken, with a sum of
  the copy's name after it in a working copy; its refs with new uids) with a toast — keep
  conflicts explicit, never drop work silently. The session groups the conflicts by the
  top-most block the write removed (`group`) and asks ONE editor per group to bring back
  everything under it as one copy, `<group>-kept` (`rescues` in the rebase message): an
  editor here whose work is in them (`Ops.authors`), else any editor here (`orphan?`). The
  copy keeps everybody's authorship, whoever inserts it. Excluded: a dead process, a read-only
  editor, and the caller whose replica moves on with the reply (a join, the replica's own
  `EditSession.rebase(..., replica: true)`) — but NOT the process behind `sync_saved/2`,
  whose block fields see the broadcast (activating a revision from one's own drawer).
  Every replica computes its payload; the rescuer inserts, then calls
  `EditSession.rescued/3`; the session confirms from its state (the copy is there,
  whoever's insert put it there), broadcasts `:rescued`, and each editor toasts for its
  own work (`owners`) or, if it was there at the removal (`present`), an orphan's. No copy
  after the ack, no answer within `rescue_timeout`, or the rescuer leaving: the next is
  asked (`:rescue`); with nobody left the session waits once more for a late insert, then
  reports failure; with nobody able at all, failure is reported at once. A copy is never
  made twice (no fresh uids). Work only a rejoining editor held comes back from the join's
  reply (`rescues` in `info`). Only the top-most removed block this
  editor worked in comes back (a child added to a removed container brings the container
  back with it), and the toast says so only for blocks that did come back. A rescued child
  goes back under its nearest ancestor that is still there (`{:insert_child, ...}`); removed
  ancestors in between come back as `-kept` shells holding only the path to it, and with no
  surviving ancestor the top shell is a root — a child is never brought back as a root on
  its own. Restoring a whole copy from an earlier release is a `{:carry, carried, base}` op (two `Ops` states) over the
  session state, not a state replacement. Editors without `:update` on the entry (`:create`
  on the type while it is new, `Boundary.may_edit?/2`) join read-only: the session refuses
  their ops, the blocks go back to what it holds, and they are told. Ops must stay pure: the
  session and every replica must reach the same state from the same ops.
- **A synchronized translation's pending version** is put in the session beneath what editors have
  unsaved, never as somebody's work and never carried. A field is made by one rule: the rows that
  are stored, the changes of the version that is current, then what has an author
  (`BlockField.Ground`, `Settlement.unsaved/5`). The version's operations have no author
  (`Authors.operation(nil, …)`), and are made from the version each time: at a join, whoever
  brings it (`:over`), a save, an activation and any write that calls `sync_saved/2`, which reads
  the version with the rows when the session has one (`EditSession.version/1`). So a write that
  skips `sync_saved/2` leaves an old version on old rows. A block the source has added keeps its
  uid from version to version (`Sync.keep_new_uids/3`), or what somebody has typed in it would
  lose its place. Whatever has an author is made again with `Settlement.make_again/4`, which
  keeps what was in a row that is gone (`Ops.rows_out/1`) and gives back the blocks that are:
  never pass over the `:error` of an operation yourself. Work in a block that is gone goes to its
  author's draft: a translation has the blocks of its source, so nothing is brought back as a new one. A working copy, and an editor on
  the website alone, has no version.
- **A block that is brought back under another uid is the block it was** to the translations:
  one that a working copy has from its revision, and a `-kept` one. `Ops.sources` says by the
  sync uid which, and the save stores that, unless the block itself is there too
  (`restored_blocks/3` in `BlockField`). In a working copy of a synchronized translation it takes
  the place of the stored one, whichever comes first (`Ops.synced?`).
- **Every change has an author.** `Ops.authors` holds, per block, who last changed each
  field, its place, its insertion or its removal, and with which operation
  (`BlockField.Authors`: the account, the named form, and an id `<client stream>:<seq>`).
  The reducer writes them with the change (`Ops.apply_op/3`), so nothing beside the store can
  disagree with it, and delete and undo, moves, renames, a carry onto new rows and a rescue
  take them along. Pass `by` with every op: `nil` marks nothing, and is for replays that put
  the authors in themselves. A change nobody made (a pending translation that was loaded) has
  an operation without an account. Text the session merged names everyone who typed in it. Do
  not keep a second record of who changed what.
- **A save settles a change by proof** (`BlockField.Settlement`): the write asked for it, the
  context returned it, and the rows still have it once the callbacks have run. What a guard
  put back for this account, a context dropped or a callback replaced stays pending, with its
  authors, in the session and in each author's draft. Another
  value than the one asked for is the context's own, and settles it. Places are told as values
  are. A context that gives the entry back without its blocks says nothing: what the write asked
  for stands in for them. What stays pending is made
  again as the ops an editor sends. Variables of one block, or cells of one row, can share a key:
  they go by their ids alone, and without ids they are one value. Once the block's move is stored,
  a change to one of them that the save left out can't be placed, and is not made again.
  Whatever casts the state, a recovery copy too, fills a moved block from its saved row first
  (`BlockField.fill_moved/3`, `Settlement.snapshot/4`). A copy that failed to take some of the work
  (`Settlement.complete/1`) is stored beside the one there was, never over it, and the form says
  that its work is not kept. Work whose block, or the parent it was put
  in, is gone from the rows is a conflict of the rebase, and comes back as a kept copy (above).
- **What is as it is saved is no work** (`BlockField.Recovery.work/5`): a value that is set back,
  a list in its old order, a block between its old neighbours. Others see it as any edit; it is
  only nothing to store. `LateWork` asks for it all the same (`set_back: true`): where a colleague
  has something else by then, it is what this editor meant. When offers are looked at,
  `DraftOffer.split_saved/2` takes out of a draft what the entry has by now.
- **What goes in one account's draft is told leaf by leaf** (`BlockField.Recovery`), never by
  the op or the block it is in: nothing else may decide what of the unsaved work somebody gets to
  see. What is somebody else's comes along only where the account's own needs it: what says which
  block or row it is in and of what kind, the kind of a ref's data, the new block it was put in,
  and where a block went that was in one the account removed. New content in a block, or a new
  change to it, goes in `own_work_sweep_test.exs`, which checks every kind against every change by
  up to three accounts. Other tests: `test/brando_admin/live/block_settlement_test.exs`,
  `unsaved_block_moves_test.exs` and `working_copy_session_test.exs` there;
  `Brando.TwoArticleEditors` puts a test in the article's context.
- **An event sends the fields it changed**: `Block.assign_block_form/2` compares the
  block's form before and after (`Ops.field_op/5`) and emits `{:set_field, uid, path,
  value, rev}` for one changed leaf, `{:set_fields, uid, [{path, value}], rev}` for
  several, nothing for none — never the whole diff, so another editor's in-flight change
  to a different field survives. List items are named by `uid`/`key`/`sync_uid`
  (never by index). A list that gained, lost or reordered items goes as `{:list, before,
  after}`, which the reducer merges by identity with the list as it is now
  (`Ops.merge_list/4`), so two editors each adding an item both keep it; a list whose
  items have no identity, or two items named alike, is set whole, last arrival wins. Its doc has
  the rule for the order, which is that of an entry's lists: who moved none of the rows takes the
  order others gave them, and a new row stands beside its neighbour. A rejoin, a write from
  outside and a restored draft use it too. A select
  var's option, which is no row, goes by its `value`. In a gallery, the first picture goes into
  the gallery there is by then (`key_changes/6` for `"gallery"`). Two who pick one image at once
  get two pictures. Its texts (`gallery_object_overrides`) are merged field by
  field. What waits for an answer about an unsaved picture (a copy in the image editor, an open
  popover) goes by its override's `uid` (`GalleryBlock`'s `named`), never by its placement. A selection's metas (`identifier_metas`, one JSON map
  saved whole) go by leaf too: the diff holds `{:merge, changes}`, each
  changed value under its entry, and an entry or field that left the
  selection as `Brando.Content.IdentifierMetas.removed/0` (never nil: the
  JSON type cannot dump a nil entry). A value set in a removed entry is set nowhere. One that is
  picked again is `{:replace, fields}` (`IdentifierMetas.put/3`): it holds what was set
  since, never the stored values the editor no longer saw. The block's cast puts them over the
  stored map (`IdentifierMetas.cast_param/2` in `Block.cast_block`), so a
  save, a materialized form, preview and a recovery copy all get a whole,
  plain map; `Brando.Drafts.Params.snapshot/1` keeps every entry and field
  in it, whatever its name (a meta field may be called `updated_at`). A whole map in the diff (a new block's snapshot, an
  `{:update, ...}`, a child's too, whose other fields merge) replaces the
  stored one and the diff's. A meta value left empty, or a
  toggle left unchecked (`"false"`), where the entry or field is missing or
  blank is no change, but where it is the event's `_target`.
- **An event changes what its editor changed, however late it comes**: the form posts every
  input of the block, and the page can still have what an input it doesn't name showed before
  (`BlockField.Behind`). Every form the page didn't post, a `replace_form` or an
  `assign_block_form/3` without `target:`, notes what each input it changes showed: prints, by
  the names of the rows, the latest 100 for each. An input that has one of those
  is left out of the op (`Ops.field_op/5` answers `{:behind, op}`), as is a list in an order it
  had. The named input is always its editor's, a list's when its `sort_…_ids` or `drop_…_ids`
  is named, so the rows of a list have their sort input marked `data-sort-input`. The block's
  own form took what was left out: the field shows it from the store again (`"page_behind"`).
  An op says which form it was made in (`form_number`), and one from before the latest has the
  block shown again too. Neither goes by the time.
  `{:update, ...}` remains only for forms that cannot be compared. Last arrival wins per field,
  but for a text typed over a colleague's that its editor hasn't seen: its op says what the
  input showed (`:typed` in its stamp), and the session refuses it with `:unseen`
  (`Flush.unseen/5`). The block field takes it back like any refused op, and it is kept
  apart as what comes late is. The
  replica's pending ops keep this editor's value until the session confirms it. Other
  editors' changes refresh a root even while it is in use (`remount_js: :skip_focused`);
  the input with the focus shows them when nobody has typed in it
  (`Presence/theirs.js`). Otherwise it keeps its value (LiveView, and
  `Presence/pendingInputs.js` for rich text's hidden input) and takes another editor's
  value when the editor leaves it, if they did not type since. Server answers to this
  editor's own earlier keystrokes are never noted (`test/javascript/pending_inputs.test.mjs`).
- **Order is fractional keys in the session** (`BlockField.FractionalKey`, `Ops.keys`):
  local inserts and moves are rewritten to `{:key, key}` positions (`Ops.keyed/2`) so
  two inserts at one place both land there. Saves still write the integer `sequence`
  from list order; there is no key column.
- **Delete undo is store replay**: local deletes stash `Ops.bin_snapshot/2` (structure +
  diffs + statuses + db ids + keys + location) BEFORE the delete op; the state keeps its own
  (`Ops.bins`), which wins on a restore, as a save may have given the rows ids in between.
  Undo replays it as a `{:restore, snapshot}` op — restored roots mount fresh from a re-materialized seed form,
  restored children reach their mounted root via the `replace_form` cascade. The op reaches
  the other editors through the session (a uid left in a remote `deleted` list would kill
  the rows again on that editor's save); the bin clears on save (stashed db ids go stale).
