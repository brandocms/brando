- Duplicating a block inside a container or a multi block puts the copy below it, as for a block at the root: a copy of one without blocks of its own used to land above it.

- A container or multi block switched off and on again shows the unsaved changes of the blocks in it in the live preview.

- The block editor says when a footnote can't be found, when a module set has no module for a new one, and when a collection doesn't take the module picked for it: these messages were never shown.

- The module picker offers Container and Fragment only for a place at the root: picked for a place inside another block, they did nothing.

- Picking or pasting a block into one another editor has just removed says so, instead of doing nothing.

- Moving a block to another container or multi block keeps what another editor changed in it just before or at the same time: the move put the block back as the editor who moved it had seen it.

- A duplicated or pasted block keeps the gallery of a gallery variable: it was saved without one.

- A duplicated or pasted block's gallery holds the images and videos added to the original and not saved yet, and is saved with the block: one that was never saved, or refused, used to leave its gallery behind.

- "Delete" on an unused footnote keeps it when another editor has just pointed to it again.

- A block picked in the module picker lands above the block the picker was opened from, also when another editor has added or removed blocks before it meanwhile.

- A gallery block moved to another container shows its images again before it is saved, and keeps them when something else in the block is changed: the save emptied the gallery, or kept only an image added since.

- A gallery changed both before and after its block is moved is saved as it is shown: images came back, or were saved twice.

- A new, copied or moved block keeps the refs its module shows only in an `{% if %}` when something in it is changed before it is saved, or during that save: they were gone after the first change.

- Typing in a block at the moment its refs are reset, by the same editor or by another, no longer brings back what was reset, or stops the save.

- A gallery in a copied or moved block keeps the settings of its images when an image is added, removed or moved.

- Saving a restored recovery copy with a moved gallery block, or one whose gallery was emptied, no longer fails when the block has been removed from the entry since.

- With groups, a block copied by an editor whose groups may not read galleries gets a gallery variable of its own: the copy shared the original's gallery.

- An entry saved for the first time and edited on in the same form shares the text of the blocks it was made with, and a copy of one holds the last of it.

- An image one editor removes from a block's gallery stays removed when another editor drags or removes one of the others at the same time.
