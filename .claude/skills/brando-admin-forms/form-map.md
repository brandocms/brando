# Map of `lib/brando_admin/components/form.ex`

The Form LiveComponent is one large file. Find an area here, then grep for the
names listed and read only that region. Names, not line numbers: the file
moves daily. A `def update(%{action: :name}` or `def update(%{event: "name"}`
clause is a message from a child component, `send_update/3` or the LiveView;
a `def handle_event("name"` clause is a browser event.

## Mount and load

`mount/1`, the catch-all `update(assigns, socket)`, `finish_form_update`
(`finish_form_fields` then `finish_form_blocks`), `open_entry` (read before
the first render; `@light_block_limit` decides whether the blocks come with
it), `run_load` (`start_async`, in-process on a sandboxed E2E server),
`handle_async` (`:blocks_load`, `:entry_load`), `put_loaded_blocks`,
`entry_not_found`, `action: :render_blocks`. `blocks_ready?` false: fields
read-only, Save and recovery copies wait. Fixed per mount:
`assign_addon_statuses`, `assign_header`, `assign_default_params`.

## Params to changeset, and the form assign

`cast_entry_edit` is the one place params become a changeset (from `validate/3`,
which `"validate"`, `"commit_tiptap"` and `"recover_form"` all run;
`cast_entry_params` wraps it for the save paths). Server-owned asset fields:
the `-- Server-owned asset fields --` comment, `own_asset`,
`own_changed_assets`, `owned_params`, `reapply_owned_assets`; locked media
inputs: the `-- Locked media inputs --` comment, `locked_field?`,
`edit_asset_locked?`. Writing the form:
`put_form` (every write; also sets `hidden_block_fields` and calls
`assign_header_status`), `assign_form`, `assign_refreshed_form`,
`maybe_assign_block_map` (on load) and `assign_block_map` (after a save, and on
`event: "set_block_map"`, when the entry was read again: `start_block_fields_over`).
Drawing it: `assign_fields_seed` (all of the fields, with a new `ref`) and
`update_fields` (an edit, through `Fields.send_edit`).

## Entry field sync between editors

Ordinary input goes through `validate`, `cast_entry_edit`,
`SharedText.overlay` and `SharedText.accept`. The form's grants are in
`SharedText.Inputs`, field versions in `Brando.EditSession.Entry` and
`Brando.EditSession.Text`. Follow `event: "edit_text"` through
`apply_remote` and `cast_remote` on the receiving form. For a save, see
`SharedText.with_row_ids`, `record_written_rows` and `announce_text_save`.

The `## Other editors` comment in form.ex: `announce_join` and `follow_saves`
(the entry's `field_sync` topic, which carries no value), `join_text`. The
form's own writes: `put_local_form`, `put_written_form`. A value the server
gave a field outside the session, and the browser's older one: `replaced_values`,
`take_local_edit`, `drop_echoes`, `keep_field`. Dirty markers: `broadcast_dirty_fields`, `clear_dirty_fields`. Focus locks:
`handle_event("focus"`, `"blur"`, `event: "reship_active_field"`.
Another tab's save: `announce_save`, `event: "take_saved_entry"`,
`take_saved_entry`, `unsaved_edits`, `carry_edit`, `rebase_on_blocks`; a save
during this form's save: `take_after_save`.

## Working copies

The `## Working copies` comment in form.ex: `find_copy` (what the address named),
`join_copy` (what the first form puts in the copy's session), `put_copy`,
`put_revision`, `show_revision` (what is locked), `seed_draft`; the way to it from the
entry: `open_copy`, `leave_when_taken` (its typing in, the note, stored, away); the way out:
`leave_copy` and `event: "copy_over"`, `lead_to`, `lead_away`; a saved copy:
`leave_saved_copy`. The address and the notice are in `Form.WorkingCopy`, what the
session is told in `Form.SharedText` (`note_copy`, `settle_copy`, `seeding`).

## Rows

`take_row_event` (a browser event), `action: :edit_rows` (what a transformer,
a picker or a gallery did), `take_rows` in `put_local_form` (a changeset the server
made), `put_rows` in
`cast_entry_edit`, `put_row_lists` and `cast_remote` (into the form),
`follow_changed_rows` (blocks and preview), `follow_focused_row` and
`follow_rows` (the focus, drawers and uploads), `input_path` and `in_its_row`
(where the row an input names is), `field_name` (an input's name in the page), `cast_save` and
`read_rows_again` (before a write), `record_written_rows` (after it),
`"dismiss_loose_row"`, `tell_transformers` (before a save or a restore). The
rest is in `Form.EntryRows`, `Form.UnsavedRows` and `Form.Rows`.

## Messages from children (`update/2` clauses)

- Relations and whole-changeset writes: `action: :update_entry_relation`,
  `:update_changeset`, `:update_entry`, `:update_entry_hard_reset`,
  `:refresh_entry`, `event: "append_embed"`, subform ops (`action: :update_entries`,
  `SubformHelpers.apply_op`).
- Translations: `event: "session_version"` (another pending version), `"block_focused"`,
  `"take_along"` (block fields the form hasn't). How the form is made again: `rebuild`,
  `unedited`, `leave_in_hand`. A recovery copy: `apply_recovery_copy`. A block field
  without a session: `event: "block_session"`.
- Asset delivery from the UploadManager: `event: "entry_field_upload_complete"`,
  `deliver_entry_field_asset`, `commit_entry_field_asset`, `commit_selected_asset`,
  `event: "clear_entry_field_asset"`; processing finished:
  `event: "entry_field_asset_processed"`, `"gallery_media_processed"`;
  galleries: `edit_rows`, and `put_pictures` for a locked one the server
  built.
- Drawers: `action: :update_edit_image` / `:update_edit_file` / `:update_edit_video`
  (`update_drawer`, `open_drawer`, `reset_drawer_field`, `restore_drawer`: one for each type),
  `:open_image_editor_from_picker`, `:open_video_drawer`, video upload actions
  (`:get_video_upload_url`, `:video_upload_progress`, `:video_upload_complete`).
- Unsaved work: `event: "draft_dirty"`, `"edits_restored"`, `"block_inputs_taken"`,
  `handle_event("draft_`; what the session says of its writes is
  `event: "edit_text"` with `{:recovery, _}`.
- What the editor may read changed (`BrandoAdmin.Authorization`, or the entry read again):
  `event: "recheck_reads"`, `assign_read_entry`; `read_generation` draws the fields again,
  passed through `Fieldset` and `Subform` to a subform's rows, and to the frontend editor's field.

## Blocks, save collection and live preview

`event_tag_received` (every clause: block roots, preview updates),
`event: "provide_root_blocks"`,
`fetch_root_blocks`, `collect_for_save`, `recollect_blocks`,
`event: "entry_blocks_reloaded"`, `reload_all_blocks`. Preview:
`initialize_block_live_preview`, `render_preview_update`,
`event: "update_live_preview"` / `"update_live_preview_block"` / `"flush_live_preview"`,
`handle_event("open_live_preview"`, `"recover_live_preview_state"`,
`maybe_finish_live_preview_recovery`. Blocks reading entry fields:
`event: "register_block_wanting_entry"`, `assign_entry_for_blocks`,
`send_updated_entry_field_to_blocks`.

## Unsaved work that comes back

`handle_event("recover_form"`, `"unstored"`, `take_waiting` (both have to be
there, and the blocks), `ask_for_typing`, `take_typing`, `in_lists` (what was typed
in one list is cast once), `take_input`, `change_rows`, `apart`, `typing_taken`,
`keep_typing_apart`, `forget_typing`; `restore_draft`, `restore_rows`,
`make_again`, `available_fields`; another tab: `hand_over_tab`, `take_handed`. The rest is in `Form.Drafts`,
`Form.DraftOffer`, `Form.TypedInput` and `Form.RecoveryAccess`.

## Save

`write_entry`, `open_saved_entry` (a first save that had gone through),
`handle_event("save_form"`, the `handle_event("save"` clauses, `save_entry`,
`mutation_opts`, `saved_entry_with_blocks`, `refresh_saved_entry_with_blocks`,
`redirect_after_save`, `assoc_all_block_fields`, `push_errors`,
`announce_save`, `blocks_left` and `left_in_session` (what the save did not
store of the blocks),
`group_constraint_items`, `store_revision`, `maybe_offer_permalink_redirect`,
`after_translation_save`.

## Image, video and file drawers

`handle_event("open_image_editor"`, `"validate_image"`, `"save_image"`,
`"validate_video"`, `"save_video"`, `"validate_file"`, `"save_file"`,
`"recover_drawer_state"`, `restore_image_drawer` (and video, file),
`assign_drawer_recovery_state`, `handle_image_editor_upload_progress`,
`start_provider_video_upload`, `requeue_processing?`, `build_crop_groups`.

## Render

`render/1` (four clauses: skeletons while `entry_loading?`, frontend edit,
the form; `EntrySkeleton` draws the loading states), `toolbar_more`, `form_presences`, `follow_frame`, `form_tabs`,
`tab_fields`, `live_preview/1`.

## AI

`handle_event("tiptap_ai_generate"`, `"suggest_alt_text"`, `"suggest_entry_alt_text"`,
`"run_field_action"`, `field_action_run`, `ai_context_fun`; from blocks and suggestion panels:
`event: "suggest_ref_alt_text"`, `"accept_field_action"`, `"accept_alt_suggestion"`.
Block fields a request reads are collected first: `with_ai_blocks`, `collect`
(tag `{:rows, ref}`, as for a preview or a review).
