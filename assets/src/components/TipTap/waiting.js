// What is in the texts of the blocks that are not on the page yet, from what
// stands in for them (`BlockField.Placeholder`). Code that reads the page for
// anchors or notes reads these too.
const waiting = (scope, what) => [...scope?.querySelectorAll(`[data-block-placeholder][data-${what}]`) || []]

export const waitingAnchors = scope => waiting(scope, 'anchors').flatMap(el => JSON.parse(el.dataset.anchors))
export const waitingNotes = scope => waiting(scope, 'notes').flatMap(el => el.dataset.notes.split(' '))
