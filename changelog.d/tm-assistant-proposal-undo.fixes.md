- **Undo** on an applied proposal puts each entry back exactly as it was before the proposal, lists, references, variables and block order included, also when its active revision was older than the entry or has been purged since.
  Run `mix brando.gen.migrations` for `brando_260`, then `mix brando.migrate` before the new release starts.
  In a release, run `bin/my_app eval "MyApp.ReleaseTasks.migrate()"` from the new release.
  A proposal applied before the upgrade can still be undone when what its receipt holds is certain to be how the entry was. Otherwise undo is refused and names the entry: set it back by hand, or restore one of its revisions.
  After rolling back, the earlier release refuses to undo a proposal applied since when the entry's active revision was not how the entry was.

- Undoing a proposal is refused, and nothing changed, when an entry cannot come back as it was: another entry has taken its address, or an image or page it referred to is deleted. The message names the fields.

- Undoing a proposal that published an expired entry again puts its expiry back. An entry whose expiry has passed since comes back disabled, and a pending one whose publishing date has passed since comes back published.

- Undoing a proposal that translated a field its form locks takes the role that may change that field.

- Undoing a proposal that published an entry takes the permission to publish it, not to schedule it too. A refusal for want of a permission names the entry.

- Undoing a proposal no longer overwrites an edit saved while it ran: undo is refused and the edit stays.

- An editor with an entry open no longer sees a proposal's undo before all of its entries are put back, or one that failed.

- Restoring a revision of an entry with a many-to-many relation no longer fails validation.

- Applying or undoing a proposal that moves a page, restoring a revision that does, and importing content that does no longer fail when a page above it is deleted at the same moment.
