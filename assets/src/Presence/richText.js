import Collaboration, { isChangeOrigin } from '@tiptap/extension-collaboration'
import CollaborationCaret from '@tiptap/extension-collaboration-caret'
import { Awareness } from 'y-protocols/awareness'
import { getPresenceColorIndex } from './fieldPresence.js'

function identity({ id, name }) {
  const token = '--brando-presence-' + getPresenceColorIndex(id)
  return { id, name, color: getComputedStyle(document.documentElement).getPropertyValue(token).trim() }
}

function caret(user) {
  const cursor = document.createElement('span')
  cursor.className = 'collaboration-carets__caret'
  cursor.style.setProperty('--caret-color', user.color)
  cursor.setAttribute('aria-hidden', 'true')
  const label = document.createElement('span')
  label.textContent = user.name
  cursor.appendChild(label)
  // Keep the name inside the writing area near the right edge on phones.
  requestAnimationFrame(() => {
    const area = cursor.closest('.tiptap')
    if (!area) return
    const overflow = label.getBoundingClientRect().right - area.getBoundingClientRect().right
    if (overflow > 0) label.style.transform = `translateX(-${overflow}px)`
  })
  return cursor
}

export function richText(doc, reply, push) {
  const awareness = new Awareness(doc)
  let last = null
  const publish = () => {
    const cursor = awareness.getLocalState()?.cursor ?? null
    if (cursor === last) return
    last = cursor
    push({ name: reply.name, cursor })
  }
  awareness.on('change', publish)

  // The LiveView stamps identity. Only relative selections travel over
  // the wire. Remote states use a separate namespace from the local Y.Doc.
  function receive({ user, cursor }) {
    const id = -user.id
    if (cursor) awareness.states.set(id, { user: identity(user), cursor })
    else awareness.states.delete(id)
    const change = { added: [], updated: [id], removed: [] }
    awareness.emit('change', [change, 'remote'])
    awareness.emit('update', [change, 'remote'])
  }
  reply.cursors.forEach(receive)
  return {
    extensions: [
      Collaboration.configure({ fragment: doc.getXmlFragment(reply.name) }),
      CollaborationCaret.configure({ provider: { awareness }, user: identity(reply.user), render: caret }),
    ],
    isTyped: transaction => transaction.docChanged && !isChangeOrigin(transaction),
    receive,
    remote: apply => apply(),
    destroy() {
      awareness.off('change', publish)
      awareness.destroy()
    },
  }
}
