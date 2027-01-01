// An entry and the working copies of its revisions are pages of their own. What an
// editor has open beside the fields comes along from one to the other: the form's tab,
// the history drawer and live preview. Only the history that a copy is opened from closes:
// it would lie over the copy.
let open = null

export default function carryOpen(hook) {
  const drawer = `${hook.el.dataset.draftFormId}-revisions-drawer`
  const find = selector => hook.el.querySelector(selector)
  let { tab, history, preview } = open || {}
  open = null

  // Back and Forward have changed the address by the time they say so
  let path = window.location.pathname
  const onLeaving = ({ detail }) => {
    const to = detail?.kind === 'redirect' ? detail.to : detail?.pop && !detail.patch && detail.href
    if (!to || new URL(to).pathname !== path) return
    const toCopy = new URL(to).searchParams.has('copy')
    open = {
      tab: find('[data-form-tab][aria-pressed="true"]')?.dataset.formTab,
      history: !toCopy && find(`[aria-controls="${drawer}"][aria-expanded="true"]`) &&
        find(`#${drawer} [role="tab"][aria-selected="true"]`)?.id,
      preview: !!find('.form-content.with-live-preview'),
    }
  }
  const leaving = ['phx:page-loading-start', 'phx:navigate']
  leaving.forEach(event => window.addEventListener(event, onLeaving))

  // Once the drawer's own hook is there
  queueMicrotask(() => {
    if (tab) find(`[data-form-tab="${CSS.escape(tab)}"]`)?.click()
    if (!history) return
    find(`[aria-controls="${drawer}"]`)?.click()
    document.getElementById(history)?.click()
  })

  // Live preview waits for the blocks, as its button does
  const showPreview = () => {
    const button = preview && find('[data-toggle-preview]:not(:disabled)')
    if (!button) return
    preview = false
    hook.js().exec(button.dataset.togglePreview)
  }
  showPreview()

  return {
    updated: () => {
      path = window.location.pathname
      showPreview()
    },
    destroy: () => leaving.forEach(event => window.removeEventListener(event, onLeaving)),
  }
}
