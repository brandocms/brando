- An entry's page no longer goes down when a colleague saves a row its editor has just added, takes it out and saves again while the page is busy.

- A caption or an alt text for a picture that a colleague has just taken out of the entry's gallery is shown to copy, as text in any other row that is gone.

- The pending version of a synchronized translation is no longer computed again at each look at it when its content type has a gallery as a `belongs_to` relation without `cast`.

- A caption in a block's gallery that somebody else has saved, or the assistant has written, stays when an editor has an unsaved caption for another picture there, in the entry or in a working copy. The editor's page put the older one back before, and its save stored that.

- A text that somebody has typed and taken back no longer stays over the source's new one, or that of a revision that is activated, and is no longer stored over it by their next save.

- What a recovery copy still has after you have restored it, such as a text in a row that is gone, is no longer lost when the connection to the other editors begins again while you type on in the same block.

- A container block that is brought back in a working copy of a synchronized translation shows the blocks it has from the stored one at once, also when one save has put another container in the place of the one you typed in.
