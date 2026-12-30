- A change to a block that your context leaves out of a save, or that the saving editor may not make, stays unsaved in every open form as the work of whoever made it, instead of disappearing with the save. So does one your context turns back into the stored value, such as a trailing space it trims.

- Saving or activating a revision that is open as a working copy drops the unsaved changes there were when it was opened and keeps what other editors have changed since, also after a reload. After a server restart, a block change that another editor's open page sends again counts as made since, and stays.

- A page for a new entry gets its blocks back from the server after a lost connection, with their place, nesting and picked media, and with what was typed while it was offline.

- Undo of a block that was removed while a save was running brings the saved block back, instead of adding a second one.

- A change to a block by someone who may not edit the entry goes back on their page with a message, instead of showing as if it had been taken.

- When two variables of a new block share a key, picking or typing in one while the block is saved for the first time no longer removes the second.
