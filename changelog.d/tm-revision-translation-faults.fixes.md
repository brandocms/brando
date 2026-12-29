- Saving a synchronized translation, in its form or through a proposal, keeps the status, publishing dates, place in the listing, and relations and assets of its own it was given after its pending version was computed.

- Saving a form writes what was saved elsewhere since it was opened, such as a new title or a publish in the listing, to the entry's identifier and new revision as well.

- A translation whose pending version cannot be read, or lacks a relation its content type has, opens with the version computed again from its source, instead of crashing the form or losing its blocks.

- Restoring a revision while the purge runs no longer leaves the entry without an active revision.

- An entry or a revision whose schedule is moved or cancelled just as its job, or the sweep for lost jobs, starts is not published, and an entry whose expiry is moved then stays published.

- Deleting an old job on the Scheduled Publishing screen no longer clears the schedule of a revision that was scheduled again since.

- Two updates of an entry at the same moment, or a status set in the listing beside a save, no longer leave old content in its active revision or identifier.
  An update by params (`update_project(id, params, user)`) now runs in one transaction without group authorization too: a `mutation :update` callback that returns `{:error, reason}` undoes the update, as it does for a save of a changeset.
