// The hook of an entry form's empty element (`data-push-source`), for pushes
// that would otherwise lock the blocks.
//
// A hook's push locks its element until the server answers: LiveView patches a
// copy of it meanwhile, and puts the copy in the page then. An entry moved to
// another row in that time is drawn there without its fields. The components
// in it (a variable, a picture) are the ones it had in the first row, which is
// still on the page, so LiveView takes their fields for drawn already.
//
// So a push from a hook whose element has blocks in it goes from here, with
// nothing to lock. `data-draft-capture` and `data-save-source` are the same for
// what is pushed to the form (`Form/draftRecovery.js`, `Form/saveForm.js`).
export default () => ({
  mounted() {
    this.el.brandoHook = this
  },
})

// The form's empty element, for something in the form or around it. An editor
// outside an entry form has none.
const FORM = '[phx-hook="Brando.Form"]'
export const besideBlocks = el => (el.closest(FORM) || el.querySelector(FORM))?.querySelector(':scope > [data-push-source]')

// The hook to push from in place of `hook`
export const beside = hook => besideBlocks(hook.el)?.brandoHook || hook
