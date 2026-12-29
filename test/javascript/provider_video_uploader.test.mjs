import { beforeEach, test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'

// What the browser tells the server of a video on its way to a provider, and
// when the next one's turn comes. The provider's own transfer is stubbed, and
// so is LiveView's push, which calls back only when it got an answer.
const read = path => readFile(new URL(`../../assets/src/${path}`, import.meta.url), 'utf8')
const source = (await read('hooks/shared/providerVideoUploader.js'))
  .replace("import { settleUpload } from './mediaDropHandover'", 'const settleUpload = () => {}')
const { default: providerVideoUploader } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
)

const turn = () => new Promise(resolve => setImmediate(resolve))
let pushed
let transfers
// 'down': LiveView makes no push. 'lost': the server gets it, and its answer
// doesn't come through.
let connection

const uploader = () => {
  const handlers = {}
  const hook = providerVideoUploader({
    label: 'Stub',
    startTransfer: transfer => {
      // As the providers' libraries: an aborted transfer reports nothing
      transfers.push(transfer)
      return { abort: () => { transfer.aborted = true } }
    }
  })({})
  hook.el = Object.assign(new EventTarget(), { dataset: { target: '1' } })
  hook.handleEvent = (name, callback) => { handlers[name] = callback }
  hook.pushEventTo = (_target, event, payload, onReply) => {
    if (connection === 'down') return
    pushed.push([event, payload])
    if (connection === 'lost') return
    if (event === 'get_video_upload_url') {
      const { request_ref } = payload
      queueMicrotask(() => handlers.video_upload_url_ready({ request_ref, video_id: 1, upload_token: `for ${request_ref}` }))
    }
    onReply?.({})
  }
  hook.mounted()
  return hook
}

const enqueue = (hook, refs, rowKeys) => {
  const files = refs.map(ref => ({ name: `${ref}.mp4`, size: 10, type: 'video/mp4' }))
  hook.el.dispatchEvent(new CustomEvent('brando:enqueue-videos', { detail: { files, refs, rowKeys } }))
  return turn()
}

const sent = name => pushed.filter(([event]) => event === name).map(([, payload]) => payload)

beforeEach(() => {
  pushed = []
  transfers = []
  connection = 'up'
  globalThis.window = {}
})

test('a finished upload says which row it was for, if it was for one', async () => {
  const hook = uploader()
  await enqueue(hook, ['a', 'b'], ['id-7', undefined])
  transfers[0].onSuccess()
  await turn()
  transfers[1].onSuccess()
  await turn()

  assert.deepEqual(sent('video_upload_complete'), [
    { request_ref: 'a', upload_token: 'for a', row_key: 'id-7' },
    { request_ref: 'b', upload_token: 'for b' }
  ])
})

test('the next video is sent when the one before it is aborted', async () => {
  const hook = uploader()
  await enqueue(hook, ['a', 'b'])
  assert.deepEqual(transfers.map(({ requestRef }) => requestRef), ['a'])
  hook.el.dispatchEvent(new CustomEvent('brando:abort-video', { detail: { ref: 'a' } }))
  await turn()

  assert.equal(transfers[0].aborted, true)
  assert.deepEqual(transfers.map(({ requestRef }) => requestRef), ['a', 'b'])
  assert.deepEqual(sent('upload_error'), [])
})

for (const state of ['down', 'lost']) {
  test(`a finished upload that got no answer, the connection ${state}, is reported when it is back`, async () => {
    const hook = uploader()
    const announced = []
    hook.el.addEventListener('brando:video-upload', ({ detail }) => announced.push(`${detail.ref} ${detail.status}`))
    await enqueue(hook, ['a'], ['id-7'])
    connection = state
    transfers[0].onSuccess()
    assert.deepEqual(announced, [])

    connection = 'up'
    pushed = []
    hook.reconnected()
    assert.deepEqual(sent('video_upload_complete'), [{ request_ref: 'a', upload_token: 'for a', row_key: 'id-7' }])
    assert.deepEqual(announced, ['a done'])

    // Not again, once it has been answered
    hook.reconnected()
    assert.equal(sent('video_upload_complete').length, 1)
  })
}
