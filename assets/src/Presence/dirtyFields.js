import { getPresenceColorIndex } from './fieldPresence'

// Other editors' unsaved entry fields, marked on each field's presence label
// (`[data-field-presence]`) with sticky attributes, so LiveView patches keep
// them. The label text and the presence colour are CSS, keyed on those
// attributes (see Form.css).
//
// The marks are also kept here: a field can render after the event arrived
// (an entry still loading, a tab opened later), and `apply` marks it then.

const ATTRS = ['data-dirty-by', 'data-dirty-label', 'data-presence-color-index']

export default function dirtyFields(hook) {
  // userId -> { fields, label }
  const byUser = new Map()
  let marks = new Map()

  const marksByField = () => {
    const marks = new Map()
    byUser.forEach(({ fields, label }, userId) => {
      fields.forEach(field => {
        if (!marks.has(field)) marks.set(field, [])
        marks.get(field).push({ userId, label })
      })
    })
    return marks
  }

  const decorateField = el => {
    const users = marks.get(el.dataset.fieldPresence)
    if (!users) return

    const by = users.map(u => u.userId).join(' ')
    const label = users.map(u => u.label).join(' · ')
    if (el.getAttribute('data-dirty-by') === by && el.getAttribute('data-dirty-label') === label) return

    const js = hook.js()
    js.setAttribute(el, 'data-dirty-by', by)
    js.setAttribute(el, 'data-dirty-label', label)
    js.setAttribute(el, 'data-presence-color-index', String(getPresenceColorIndex(users[0].userId)))
  }

  const apply = () => {
    if (byUser.size === 0 && !marks.size) return

    const js = hook.js()
    marks = marksByField()

    hook.el.querySelectorAll('[data-dirty-by]').forEach(el => {
      if (!marks.has(el.getAttribute('data-field-presence'))) {
        ATTRS.forEach(attr => js.removeAttribute(el, attr))
      }
    })

    for (const field of marks.keys()) {
      hook.el
        .querySelectorAll(`[data-field-presence="${CSS.escape(field)}"]`)
        .forEach(decorateField)
    }
  }

  return {
    set(userId, fields, label) {
      if (fields.length) {
        byUser.set(String(userId), { fields, label })
      } else {
        byUser.delete(String(userId))
      }
      apply()
    },

    clearUser(userId) {
      if (byUser.delete(String(userId))) apply()
    },

    apply,
    decorateField,
  }
}
