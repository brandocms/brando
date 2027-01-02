import { test } from 'node:test'
import assert from 'node:assert/strict'

// The page's side of uploads when the connection to the manager is lost
// (`assets/src/hooks/UploadManager`). The manager's answers, and the storage, are stand-ins.
globalThis.window ??= {}
globalThis.document ??= Object.assign(new EventTarget(), { querySelector: () => null, querySelectorAll: () => [] })
document.body ??= { dataset: { uploadLost: 'It is not certain' } }
const { default: UploadManager } = await import('../../assets/src/hooks/UploadManager/index.js')

function setup() {
  const told = [], pushed = []
  let online = true
  const xhrs = []
  globalThis.XMLHttpRequest = class extends EventTarget {
    upload = new EventTarget()
    constructor() { super(); xhrs.push(this) }
    open() {}
    setRequestHeader() {}
    send() {}
    ends(status) { this.status = status; this.dispatchEvent(new Event(status ? 'load' : 'error')) }
  }
  const hook = Object.assign(UploadManager({ toast: { notification: (...said) => told.push(said) } }), {
    el: { dataset: { maxConcurrentTransfers: '1' }, querySelector: () => null },
    handleEvent() {},
    upload() {},
    pushEvent(event, payload, reply) {
      pushed.push([event, payload.ref])
      if (!online) return
      if (event === 'intake') reply({ decisions: payload.files.map(({ index }) => ({ index, ref: `ref-${index}`, transport: 'direct', upload_url: '/' })) })
      else reply?.({})
    },
  })
  hook.mounted()
  return {
    hook, told, pushed, xhrs,
    offline: () => { online = false },
    online: () => { online = true; pushed.length = 0; hook.reconnected() },
  }
}
const file = name => ({ name, size: 1, type: 'image/jpeg' })

test('a file that came to the storage while the connection was lost is told of when it is back', () => {
  const { hook, pushed, xhrs, told, offline, online } = setup()
  hook.enqueueFiles([file('a.jpg'), file('b.jpg')], {})
  assert.equal(xhrs.length, 1)
  offline()
  xhrs[0].ends(200)
  assert.deepEqual([hook.pending(), xhrs.length], [true, 1], 'its place is taken until the manager knows')
  online()
  assert.deepEqual(pushed, [['direct_complete', 'ref-0']])
  assert.equal(xhrs.length, 2, 'and the next goes')
  xhrs[1].ends(200)
  assert.deepEqual([hook.pending(), told], [false, []])
})

test('one that was chosen, or failed, while the connection was lost is said to be uncertain', () => {
  for (const when of ['chosen', 'failed']) {
    const { hook, xhrs, told, offline, online } = setup()
    if (when === 'failed') hook.enqueueFiles([file('a.jpg')], {})
    offline()
    if (when === 'failed') xhrs[0].ends(0)
    else hook.enqueueFiles([file('a.jpg')], {})
    assert.equal(hook.pending(), true)
    online()
    assert.deepEqual([hook.pending(), told], [false, [['error', 'It is not certain']]])
  }
})

test('a file that is chosen while the manager is gone holds the page, and goes up when it is back', () => {
  const { hook, xhrs } = setup()
  hook.destroyed()
  window.BrandoUploads.enqueue([file('a.jpg')], {})
  assert.deepEqual([window.BrandoUploads.pending, xhrs.length], [true, 0])
  hook.mounted()
  assert.equal(xhrs.length, 1)
  xhrs[0].ends(200)
  assert.equal(window.BrandoUploads.pending, false)
})
