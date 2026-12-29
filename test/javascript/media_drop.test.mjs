import { beforeEach, test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'

// A dropped file waits for the child made for it to be drawn, and is reported
// when that will not happen. The drop itself is in
// block-multi-media-drop.spec.js.
const read = path => readFile(new URL(`../../assets/src/${path}`, import.meta.url), 'utf8')
const url = source => `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`

let elements
let handled
let handedOver
let settled

const element = () => new EventTarget()
const file = { name: 'image.jpg' }
const child = { uid: 'child', field: 'block-ref-upload', token: 'token', blockField: 'blocks' }
const turn = () => new Promise(resolve => setImmediate(resolve))

const drawChild = () => {
  elements['block-child'] = element()
  elements['block-ref-upload'] = element()
  elements['block-ref-upload'].addEventListener('brando:upload-files', ({ detail }) => handedOver.push(detail.files[0]))
  document.dispatchEvent(new CustomEvent('brando:block-mounted', { detail: { uid: 'child' } }))
}

const mediaDrop = async () => {
  const visit = url((await read('hooks/Form/visitBlock.js')).replace(/^import .*$/gm, ''))
  const handover = url(await read('hooks/shared/mediaDropHandover.js'))
  const source = (await read('hooks/MediaDrop/index.js'))
    .replace('../Form/visitBlock', visit)
    .replace('../shared/mediaDropHandover', handover)
    .replace("import filePicker from '../shared/filePicker'", 'const filePicker = () => ({ close() {} })')
    .replace("import { partition } from '../shared/mediaBatch'", '')
  const hook = (await import(url(source))).default({})
  hook.el = Object.assign(element(), { closest: () => element() })
  hook.handleEvent = (name, callback) => { handled[name] = callback }
  hook.mounted()
  return hook
}

beforeEach(() => {
  elements = {}
  handled = {}
  handedOver = []
  settled = []
  globalThis.window = new EventTarget()
  globalThis.document = Object.assign(new EventTarget(), { getElementById: id => elements[id] || null })
  elements.blocks = element()
  elements.blocks.addEventListener('brando:handed-upload-settled', ({ detail }) => settled.push(detail))
})

test('a file goes to its child once that is drawn', async () => {
  const hook = await mediaDrop()
  hook.handOver(file, child)
  await turn()
  assert.deepEqual([handedOver, settled], [[], []])
  drawChild()
  await turn()
  assert.deepEqual([handedOver, settled], [[file], []])
})

for (const [name, end] of [
  ['its child is gone', () => handled['b:media_drop_gone']({ uids: ['other', 'child'] })],
  ['its block leaves the page', hook => hook.destroyed()],
]) {
  test(`a file is not waited for when ${name}`, async () => {
    const hook = await mediaDrop()
    hook.handOver(file, child)
    await turn()
    end(hook)
    await turn()
    assert.deepEqual(handedOver, [])
    assert.deepEqual(settled.map(({ uid, token, failed, unavailable }) => [uid, token, failed, unavailable]), [['child', 'token', true, true]])
  })
}

// The answer can come when the zone the file was dropped on has left the page.
test('a child that is drawn takes its file whether the block it was dropped on is there or not', async () => {
  const hook = await mediaDrop()
  hook.destroyed()
  hook.handOver(file, child)
  await turn()
  assert.equal(settled[0]?.unavailable, true)

  drawChild()
  hook.handOver(file, child)
  await turn()
  assert.deepEqual(handedOver, [file])
})
