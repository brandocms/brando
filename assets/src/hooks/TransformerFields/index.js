/**
 * TransformerFields — sends a transformer entry's field edits to the
 * transformer.
 *
 * An entry's inputs (in the grid's edit modal or an expanded list card) render
 * inside the main form, so left alone their changes go to the form's
 * `validate`, which knows nothing about `transformer_item[...]`, and the edit
 * is lost when the form is saved. This catches `input` and `change` events on
 * their way up, stops them before LiveView's form binding sees them, and
 * pushes `update_field` to the transformer instead. Text is debounced; radios,
 * checkboxes and selects go at once.
 */
const FIELD = /^transformer_item\[([a-z0-9_]+)\](?:\[[^\]]*\])*$/
const TYPED = /^(text|search|url|email|number|tel)$/
const CUSTOM_DEBOUNCE = 300

// A code editor can receive an earlier edit after it has new local text.
// Track what this row actually published. The form draws an edit after the
// push has its reply, in a message of its own, and can draw several at once.
// So a value is expected until it, or one published after it, has come back.
export function trackFieldEdits(input) {
  const row = input.closest('[phx-hook="Brando.TransformerFields"]')
  if (!row) return
  let sent = []
  const onPush = ({ target, detail: { payload } }) => {
    if (target !== row || !payload?.params || payload.field !== input.name.match(FIELD)?.[1]) return
    const value = new URLSearchParams(payload.params).get(input.name)
    if (value === null) return
    // Ecto tests String.trim_leading(value) for emptiness. A blank edit
    // can come back as nil (data-value=""), but indentation survives.
    sent.push(/^\p{White_Space}+$/u.test(value) ? [value, ''] : [value])
  }
  row.addEventListener('phx:push:update_field', onPush)
  return {
    // Whether `value`, new from the server, is an edit made here. Any other
    // is someone else's, and stands over what was published before it.
    returned: value => {
      const at = sent.findIndex(echoes => echoes.includes(value))
      sent = at < 0 ? [] : sent.slice(at + 1)
      return at >= 0
    },
    destroy: () => row.removeEventListener('phx:push:update_field', onPush),
  }
}

// Only this row's controls for the edited field. The same names occur in
// every row, so serializing the enclosing form would mix their values.
// Keep bracketed names intact for Plug's query decoder on the server.
const fieldParams = (row, field) => {
  const params = new URLSearchParams()
  for (const control of row.querySelectorAll('input[name], textarea[name], select[name]')) {
    if (control.name.match(FIELD)?.[1] !== field || control.matches(':disabled')) continue
    if (['file', 'submit', 'reset', 'button'].includes(control.type)) continue
    if (['radio', 'checkbox'].includes(control.type) && !control.checked) continue

    if (control.tagName === 'SELECT') {
      const options = Array.from(control.selectedOptions).filter(option => !option.matches(':disabled'))
      for (const option of options) params.append(control.name, option.value)
      if (control.multiple && options.length === 0) params.append(control.name, '')
    } else {
      params.append(control.name, control.value)
    }
  }
  return params.toString()
}

export default () => ({
  mounted() {
    this.timers = {}
    this.pending = {}
    // The inputs typed in since their field was last sent
    this.edited = {}

    this.onEvent = (e) => {
      const input = e.target
      const match = input.name && input.name.match(FIELD)
      if (!match || input.matches(':disabled')) return

      e.stopPropagation()
      if (input.type === 'radio' && !input.checked) return

      const field = match[1]
      // Capture at the edit, before another field's reply can patch the row.
      // Coalescing by the top-level field keeps sibling translations together.
      const params = fieldParams(this.el, field)
      ;(this.edited[field] ||= new Set()).add(input)
      const push = () => this.publishField(field, params)

      clearTimeout(this.timers[field])
      delete this.pending[field]
      const typing = e.type === 'input' && (input.tagName === 'TEXTAREA' || TYPED.test(input.type))
      if (typing) {
        this.pending[field] = push
        // We intercepted LiveView's event, so honour the field's own
        // debounce here. Custom controls without one keep the row delay.
        const debounce = input.getAttribute('phx-debounce')
        if (debounce === 'blur') return
        this.timers[field] = setTimeout(() => {
          delete this.pending[field]
          push()
        }, debounce ?? CUSTOM_DEBOUNCE)
      } else {
        push()
      }
    }

    // CodeMirror sends input on a hidden textarea, then a non-bubbling
    // blur without a change. Publish the captured value before the row closes.
    this.onBlur = ({ target, brandoFlush }) => {
      const field = target.name?.match(FIELD)?.[1]
      if (field && (brandoFlush || target.getAttribute('phx-debounce') === 'blur')) this.pending[field]?.()
    }

    this.onArraySelection = (e) => {
      const { name, values } = e.detail
      const match = name.match(FIELD)
      if (!match) return
      e.stopPropagation()
      e.preventDefault()
      const params = new URLSearchParams()
      for (const value of values.length ? values : ['']) params.append(name, value)
      this.publishField(match[1], params.toString())
    }

    // Send held text before the form collects rows for a save or preview.
    this.onFlush = event => {
      if (event.detail?.root && !event.detail.root.contains(this.el)) return
      Object.entries(this.pending).forEach(([field, push]) => {
        clearTimeout(this.timers[field])
        delete this.pending[field]
        push()
      })
    }
    document.addEventListener('brando:flush', this.onFlush)

    this.el.addEventListener('input', this.onEvent)
    this.el.addEventListener('change', this.onEvent)
    this.el.addEventListener('blur', this.onBlur, true)
    this.el.addEventListener('brando:array-selection', this.onArraySelection)
  },

  publishField(field, params) {
    clearTimeout(this.timers[field])
    delete this.pending[field]
    // The field goes whole, and `edited` says which of its inputs, a language
    // each, are more than an echo of what the row showed
    const inputs = [...(this.edited[field] || [])]
    const edited = [...new Set(inputs.map(input => input.name))]
    delete this.edited[field]
    this.pushEventTo(this.el.dataset.target, 'update_field', {
      dom_id: this.el.dataset.domId,
      field,
      params,
      edited,
      // The page holds them until this push is stored
      ...this.el.closest?.('[phx-hook="Brando.Form"]')?.brandoPush?.(inputs, params)
    })
  },

  destroyed() {
    document.removeEventListener('brando:flush', this.onFlush)
    Object.values(this.timers).forEach(clearTimeout)
    this.el.removeEventListener('input', this.onEvent)
    this.el.removeEventListener('change', this.onEvent)
    this.el.removeEventListener('blur', this.onBlur, true)
    this.el.removeEventListener('brando:array-selection', this.onArraySelection)
  }
})
