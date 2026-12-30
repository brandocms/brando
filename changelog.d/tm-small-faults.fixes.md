- "Reset", "Reset all block refs" and "Fetch missing refs" on a block no longer make the entry fail to save with "uid has already been taken". The refs come back in the order the module has them, and once also when two editors ask for them at the same moment.

- With group authorization, a revision of a content type without a trash or a publishing date can be activated and scheduled, and a proposal applied to it undone. It takes the permissions a save of the same change does; before, it was refused for everyone, superusers included.

- A page, list or fragment read while a save was being written can no longer stay in the query cache as it was before the save.

- A `:color`, `:date` or `:datetime` input with a `default:` stays empty once its value is cleared, also when the entry is opened anew. The default is for a new entry or row, and no longer shown in, and stored by, one that was saved without a value. One exception: when the cleared value is all that a one-to-one subform without a primary key held, the default shows again once the entry is opened anew.

- The color picker shows whole in a short inline table, where the table's frame cut it off, and stays within the screen.

- Activating a revision, by hand or on a schedule, or undoing a proposal no longer lets anyone but a superuser change an input that is locked (`readonly:` or `disabled:`) in a subform's rows. The drawer and Activity name the locked fields a revision had another value for.

- A content proposal by anyone but a superuser that sets a locked input in a subform's row is refused, as one that sets a locked field of the entry is. A proposal prepared before the upgrade is checked when it is applied.

- Approving, previewing or applying a content proposal names the module and the block when the module has been put in the trash since. It said that a module had changed.
