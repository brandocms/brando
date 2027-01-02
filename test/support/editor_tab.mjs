// The page of an entry's form in a browser, for tests that mount the form's LiveView
// and want what the page itself does: hold what is typed until the server has stored
// it, and send it again (`hooks/Form/draftRecovery.js`, `Presence/unstored.js`). That
// is the real script. The DOM is a stand-in with the parts it reads, drawn from the
// HTML the LiveView rendered.
//
// Driven over stdin and stdout by `Brando.Test.EditorTab`: a command, `{do: name}`, is
// answered with what the page has sent since (`"unstored"` pushes) and whether it still
// holds typing. A process is one document in a browser tab: what a script has in memory
// is gone with a reload, and stays when LiveView navigates.
import draftRecovery from '../../assets/src/hooks/Form/draftRecovery.js'
import { draw as drawInput, write } from '../../assets/src/Presence/drawn.js'
import { drawing, mark } from '../../assets/src/Presence/theirs.js'
import { blockItems, unheard } from '../../assets/src/Presence/unstored.js'

const origin = 'https://example.com'
let stream = null
const listeners = { window: new Map(), el: new Map() }
const handlers = new Map()
let sent = []
let forms = new Map()
let recovery = null
// The input its editor is in, whose text LiveView leaves alone
let focused = null
// Whether it has been typed in since they came to it: a browser says so as they leave it
let changed = false
const focus = input => {
  delete focused?.brandoText
  changed = false
  focused = document.activeElement = input
}
// The last change of a shared text, `{input, push}`. Its input is the text's (`brandoText`).
let shared = null
let el = null

// The inputs that the page itself shows a colleague's text in, with the focus in them
const TEXTS = ['text', 'tel', 'url', 'email', 'textarea']

const on = target => ({
  addEventListener: (name, listener) => target.set(name, listener),
  removeEventListener: (name, listener) => target.get(name) === listener && target.delete(name),
})
const at = path => ({ pathname: new URL(path, origin).pathname, search: new URL(path, origin).search, href: origin + path })

globalThis.window = { ...on(listeners.window), dispatchEvent() {}, confirm: () => false }
globalThis.document = { dispatchEvent() {}, activeElement: null }

const dataset = attrs => Object.fromEntries(Object.entries(attrs)
  .filter(([name]) => name.startsWith('data-'))
  .map(([name, value]) => [name.slice(5).replace(/-(.)/g, (_, letter) => letter.toUpperCase()), value]))

// The row an input is in, with those around it: `rows` has them from the outside in
const rowOf = rows => rows.reduce((around, attrs) =>
  ({ dataset: dataset(attrs), parentElement: { closest: () => around } }), null)

function drawForm(form, { attrs, inputs }) {
  Object.assign(form, { attrs, id: attrs.id, dataset: dataset(attrs) })
  // What LiveView would draw, in a form of its own
  const next = { attrs, dataset: dataset(attrs), id: attrs.id, getAttribute: name => attrs[name] }
  next.elements = inputs.map(input => ({
    ...input,
    form: next,
    defaultValue: input.value,
    dataset: {},
    getAttribute: () => null,
    setAttribute() {},
    removeAttribute() {},
    matches: () => TEXTS.includes(input.type),
    classList: { contains: name => name === 'tiptap-text' && input.rich },
    hasAttribute: name => name === 'phx-change' && input.own,
    closest(selector) {
      if (selector === '[data-row-key]') return rowOf(input.rows)
      if (selector === '[data-block-uid]') return input.field ? {} : null
      return selector === '[data-block-field]' && input.field ? { dataset: { blockField: input.field } } : null
    },
  }))
  next.elements.namedItem = name => next.elements.find(input => input.name === name) || null
  const kept = new Set()
  const drawn = next.elements.map(to => {
    const known = form.elements.find(({ element, type }) => element === to.element && type === to.type)
    const element = known || { form, isConnected: true, dataset: {}, dispatchEvent() {} }
    // A page that is back keeps what it has until the server has answered
    // (`Presence/pendingInputs.js`)
    if (known && unheard(element, to)) kept.add(element)
    const { value, defaultValue, form: _next, dataset: _dataset, closest, ...input } = to
    // A rich text's input is hidden, and drawn by its editor
    const editor = { contains: el => el === element, querySelector: () => element, dispatchEvent() {} }
    return Object.assign(element, input, {
      contains: el => el === element,
      closest: selector => selector === '[phx-hook="Brando.TipTap"]' ? to.rich && editor : closest(selector),
    })
  })
  for (const input of form.elements) if (!drawn.includes(input)) input.isConnected = false
  form.elements = drawn
  form.elements.namedItem = name => drawn.find(input => input.name === name) || null
  // As LiveView does: the input with the focus keeps its text
  drawn.forEach((element, i) => {
    const to = next.elements[i]
    if (kept.has(element)) mark(to)
    else if (!element.brandoText) drawing(element, to, recovery?.show)
    element.dataset = to.dataset
    if (element !== focused && !kept.has(element)) drawInput(element, to.value)
  })
}

// LiveView goes on with an element of the same ID
function draw({ attrs, forms: drawn }) {
  Object.assign(el, { id: attrs.id, dataset: dataset(attrs) })
  const before = forms
  forms = new Map(drawn.map(({ attrs, inputs }) => {
    const form = before.get(attrs.id) || { elements: [], brandoInputRevision: 0, querySelectorAll: () => [] }
    form.getAttribute = name => form.attrs[name]
    drawForm(form, { attrs, inputs })
    return [attrs.id, form]
  }))
  for (const [id, form] of before) if (!forms.has(id)) form.elements.forEach(input => { input.isConnected = false })
}

const main = () => forms.get(`${el.dataset.draftFormId}_form`)
const stamp = () => `${stream}:${main().brandoInputRevision}`
const inputOf = ({ form, name }) => {
  const input = forms.get(form)?.elements.namedItem(name)
  if (!input) throw new Error(`no input ${name} in ${form}`)
  return input
}

const source = new EventTarget()
const mount = page => {
  handlers.clear()
  focus(null)
  stream = crypto.randomUUID()
  el = { ...on(listeners.el), querySelector: () => source, contains: () => false }
  draw(page)
  recovery = draftRecovery({
    el,
    get $form() { return main() },
    stamp,
    handleEvent: (name, handler) => handlers.set(name, handler),
    js: () => ({ addClass() {}, removeClass() {}, push: (_el, _event, { value }) => sent.push(value) }),
  })
}

const commands = {
  // The page is loaded, or LiveView goes on to it from the one before
  open({ path, page }) {
    if (recovery) {
      listeners.window.get('phx:page-loading-start')?.({ detail: { kind: 'redirect', to: origin + path } })
      recovery.destroy()
      for (const form of forms.values()) form.elements.forEach(input => { input.isConnected = false })
      forms = new Map()
    }
    window.location = at(path)
    mount(page)
  },
  // LiveView has another address for the same page
  patch({ path }) {
    window.location = at(path)
    listeners.window.get('phx:navigate')?.({ detail: { patch: true, href: path, pop: false } })
  },
  draw({ page }) {
    draw(page)
    listeners.window.get('phx:update')?.()
    recovery.updated()
  },
  type({ value, ...input }) {
    const target = inputOf(input)
    focus(target)
    if (target.type === 'hidden') write(target, value)
    else target.value = value
    changed = target.type !== 'hidden'
    main().brandoInputRevision++
    recovery.typed(target, stamp())
  },
  // What LiveView does to push the change of an input. The answer has what the
  // script adds to the form.
  push(input) {
    const target = inputOf(input)
    const data = new Map()
    listeners.el.get('formdata')({ target: target.form, formData: { set: (name, value) => data.set(name, value), delete() {} } })
    const payload = { meta: {} }
    for (const pushed of [target, target.form]) listeners.el.get('phx:push')({ target: pushed, detail: { eventType: 'change', payload } })
    // LiveViewTest has only the form to send it in
    const typed = payload.meta.__entry_typed && { __entry_typed: JSON.stringify(payload.meta.__entry_typed) }
    return { form: { __entry_operation: stamp(), ...Object.fromEntries(data), ...typed } }
  },
  show: input => ({ value: inputOf(input).value }),
  // LiveView sends an input once more as its editor leaves it, when another has changed
  // since, unless the page stops that
  change() {
    const sends = changed && focused?.isConnected && !recovery.settled(focused)
    changed = false
    return { input: sends ? { form: focused.form.attrs.id, name: focused.name, value: focused.value } : null }
  },
  blur() {
    const target = focused
    focus(null)
    if (target) listeners.el.get('focusout')?.({ target })
    // After what the script does then
    return new Promise(resolve => setTimeout(resolve))
  },
  // With shared typing (`Presence/textSession.js`): the rows that a text is in, by the names
  // the page has for them
  rows(input) { return { rows: blockItems(inputOf(input)) } },
  // What is typed goes as a change of the text
  share(input) {
    shared = { input: inputOf(input), push: recovery.number() }
    shared.input.brandoText = true
    recovery.sent(shared.input, shared.push)
    return { push: shared.push }
  },
  // The server couldn't take it
  sentBack() {
    recovery.sentBack(shared.input, shared.push)
    delete shared.input.brandoText
  },
  // A colleague's, in the text its editor is in
  merged({ value }) { if (focused) drawInput(focused, value) },
  // The input that is typed in, with the name it has by now
  focused() {
    const input = focused?.isConnected ? { form: focused.form.attrs.id, name: focused.name, value: focused.value } : null
    return { input }
  },
  tell({ event }) { handlers.get('b:recovery')(event) },
  offline() {
    delete focused?.brandoText
    recovery.disconnected()
  },
  online() { recovery.reconnected() },
}

const answer = value => {
  const body = Buffer.from(JSON.stringify(value))
  const size = Buffer.alloc(4)
  size.writeUInt32BE(body.length)
  process.stdout.write(Buffer.concat([size, body]))
}

async function run(command) {
  const result = await commands[command.do](command)
  // What the script does after this task, as it does when LiveView has patched
  await new Promise(setImmediate)
  answer({ ...result, sent, waiting: recovery.waiting })
  sent = []
}

let received = Buffer.alloc(0)
process.stdin.on('data', chunk => {
  received = Buffer.concat([received, chunk])
  while (received.length >= 4 && received.length >= 4 + received.readUInt32BE(0)) {
    const end = 4 + received.readUInt32BE(0)
    const command = JSON.parse(received.subarray(4, end))
    received = received.subarray(end)
    run(command).catch(error => answer({ error: String(error.stack) }))
  }
})
process.stdin.on('end', () => process.exit())
