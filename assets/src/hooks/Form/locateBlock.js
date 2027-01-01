// "Open in the full editor" from frontend edit mode links to the entry's
// form with `?block=<uid>` or `?field=<name>`: go there and mark it for a
// moment. A long entry's later blocks are drawn after its first. The class goes
// through `hook.js()` so a patch does not strip it.
import visitBlock, { visitField } from './visitBlock'

const MARK_MS = 2600

export default function locateBlock(hook) {
  const params = new URLSearchParams(window.location.search)
  const uid = params.get('block')
  const field = params.get('field')

  const reveal = el => {
    if (!el) return
    hook.js().addClass(el, 'is-deep-linked')
    setTimeout(() => el.isConnected && hook.js().removeClass(el, 'is-deep-linked'), MARK_MS)

    // Once found, a reload or a later patch should not jump there again.
    const url = new URL(window.location.href)
    url.searchParams.delete('block')
    url.searchParams.delete('field')
    window.history.replaceState(window.history.state, '', url)
    return { align: 'center' }
  }

  if (uid) return visitBlock(uid, reveal)

  const input = field && hook.el.querySelector(`form.main-form [name$="[${CSS.escape(field)}]"]`)
  return input ? visitField(input.closest('.field-wrapper') || input, reveal) : () => {}
}
