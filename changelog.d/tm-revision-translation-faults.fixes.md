- Saving a synchronized translation, in its form or through a proposal, keeps the status, publishing dates and place in the listing it was given after its pending version was computed.

- Saving a form whose entry was published in the listing since it was opened no longer marks the entry's identifier and new revision as unpublished.

- A translation whose pending version cannot be read opens, with the version computed again from its source, instead of crashing the form.

- Restoring a revision while the purge runs no longer leaves the entry without an active revision.

- A scheduled revision that is moved or cancelled just as its job starts is not published.

- Two updates of an entry at the same moment no longer leave the first one's content as the active revision.
  An update by params (`update_project(id, params, user)`) now runs in one transaction without group authorization too: a `mutation :update` callback that returns `{:error, reason}` undoes the update, as it does for a save of a changeset.
