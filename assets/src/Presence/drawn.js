// What the server has drawn in a control, which is what its editor had before them
// when they changed it.
//
// The DOM keeps it, as the control's default: LiveView leaves both alone in the input
// that has the focus, and draws both in any other. In a hidden input the two are one,
// so what a widget writes over there is noted (`write`), and nothing is known of one
// that no widget has said anything of.
//
// Dependency free, so `test/javascript/drawn.test.mjs` runs it in Node.

// Of a hidden input: what it was given last, and what the server had there
const notes = new WeakMap()

const hidden = input => input.type === 'hidden'

const noted = input => {
  const note = notes.get(input)
  return note && note.value === input.value ? note.over : undefined
}

// Of this one input, also where it has no form. Undefined when it isn't known
export const drawnIn = input => hidden(input) ? noted(input) : input.defaultValue

const NOW = { value: el => el.value, on: el => el.checked, chosen: el => el.selected }
const DRAWN = {
  value: drawnIn, on: el => el.defaultChecked, chosen: el => el.defaultSelected,
}

// A transformer's card is in the entry's form, and every one of them gives its
// inputs the same names (hooks/TransformerFields)
export const cardOf = input => input.closest('[data-list][data-card]')

// Those of its name. What LiveView is about to draw by itself is in no form.
export const named = input => {
  const card = cardOf(input)
  const elements = input.form?.elements ?? input.getRootNode().querySelectorAll('input, textarea, select')
  return Array.from(elements).filter(el => el.name === input.name && (!card || cardOf(el) === card))
}

// As the form sends it
function read(input, has) {
  if (input.type === 'select-multiple') return Array.from(input.options).filter(has.chosen).map(option => option.value)
  if (input.type === 'select-one') {
    const options = Array.from(input.options)
    return (options.find(has.chosen) ?? options[0])?.value ?? ''
  }
  const same = named(input)
  if (input.name.endsWith('[]')) {
    // Beside checkboxes a hidden one says that there is a list
    const boxes = same.some(el => el.type === 'checkbox')
    const values = same
      .filter(el => !el.disabled && el.type !== 'button' && (el.type !== 'checkbox' || has.on(el)))
      .map(el => boxes ? el.value : has.value(el))
    return values.includes(undefined) ? undefined : values
  }
  if (input.type === 'radio') return same.find(has.on)?.value ?? ''
  if (input.type !== 'checkbox') return has.value(input)
  return has.on(input) ? input.value : same[0]?.type === 'hidden' ? same[0].value : 'false'
}

export const valueOf = input => read(input, NOW)

// Undefined when it isn't known
export const drawn = input => read(input, DRAWN)

// A script puts what the server has in an input. `has` is that as the server writes it,
// where a widget shows it in its own way, or shows a default the server doesn't have.
export function draw(input, value, has) {
  if (input.options || input.type === 'checkbox' || input.type === 'radio') {
    agree(input, value)
    for (const option of input.options ?? []) option.selected = option.defaultSelected
    for (const el of input.options ? [] : named(input)) if (el.type === input.type) el.checked = el.defaultChecked
    return
  }
  input.value = value
  if (hidden(input)) notes.set(input, { value: input.value, over: has ?? input.value })
  else input.defaultValue = input.value
}

// A widget writes what its editor did in its hidden input, before the `input` event.
// Without a `value` it has written that already, over what `draw` put there.
export function write(input, value) {
  const note = notes.get(input)
  const known = note && (value === undefined || note.value === input.value)
  const over = known ? note.over : value === undefined ? undefined : input.value
  if (value !== undefined) input.value = value
  notes.set(input, { value: input.value, over })
}

// The server has `value` of an input by now, whatever has been typed in it since. It
// draws no block's own typing back.
export function agree(input, value) {
  const has = Array.isArray(value) ? option => value.includes(option.value) : option => option.value === value
  if (hidden(input)) {
    notes.set(input, { value: input.value, over: value })
  } else if (input.options) {
    const chosen = Array.from(input.options, option => option.selected)
    Array.from(input.options).forEach((option, i) => {
      option.defaultSelected = has(option)
      option.selected = chosen[i]
    })
  } else if (input.type === 'checkbox' || input.type === 'radio') {
    for (const el of input.name.endsWith('[]') || input.type === 'radio' ? named(input) : [input]) {
      if (el.type !== input.type) continue
      const { checked } = el
      el.defaultChecked = has(el)
      el.checked = checked
    }
  } else input.defaultValue = value
}
