import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

const meter = { name: 'meter.txt', mimeType: 'text/plain', buffer: Buffer.from('0\n'.repeat(100_000)) }
const upload = page => page.getByLabel('Last opp filer', { exact: true })
const row = (page, name) => page.locator('.list-row').filter({ hasText: name })
const item = (page, name) => page.locator('#brando-upload-manager .upload-item').filter({ hasText: name })

test.beforeEach(async ({ page }) => {
  expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
})

// Observe the actual browser socket. Routing it through Playwright would replace
// the browser's WebSocket and lose its negotiated extensions.
async function openLibrary(page) {
  const sockets = []
  const sizes = []
  const progress = []
  page.on('websocket', socket => {
    if (new URL(socket.url()).pathname !== '/live/websocket') return
    sockets.push(socket)
    socket.on('framesent', ({ payload }) => {
      if (typeof payload === 'string') {
        const [, , , event, data] = JSON.parse(payload)
        if (event === 'progress') progress.push(data.progress)
      } else {
        // Phoenix V2 binary push: kind, four field lengths, fields, bytes.
        const header = 5 + payload[1] + payload[2] + payload[3] + payload[4]
        sizes.push(payload.length - header)
      }
    })
  })
  await page.goto('/admin/assets/files')
  await syncLV(page)
  const extensions = await page.evaluate(() => window.liveSocket.getSocket().conn.extensions)
  expect(typeof extensions).toBe('string')
  return { sockets, sizes, progress, compressed: extensions.includes('permessage-deflate') }
}

async function expectStored(page, { name, buffer }) {
  const link = row(page, name).locator('.library-file-action a')
  await expect(link).toHaveCount(1)
  const download = await page.request.get(await link.getAttribute('href'))
  expect(download.ok()).toBe(true)
  expect((await download.body()).equals(buffer), name).toBe(true)
}

const trackedFiles = page => page.locator('#brando-upload-manager-queue-form input[type=file]').evaluate(input =>
  (input.phxPrivate.files || []).map(file => file.name.split('::')[1])
)

async function expectIdle(page) {
  const queue = page.locator('#brando-upload-manager-queue-form input[type=file]')
  await expect(queue).toHaveAttribute('data-phx-active-refs', '')
  await expect.poll(() => page.evaluate(() => {
    const hook = window.BrandoUploads._hook
    const channels = window.liveSocket.getSocket().channels.filter(channel => channel.topic.startsWith('lvu:'))
    return [hook._activeTransfers.size, hook._activeGroups.size, hook._transferQueue.length, channels.length]
  })).toEqual([0, 0, 0, 0])
  await syncLV(page)
  await expect.poll(() => trackedFiles(page)).toEqual([])
}

test('repetitive readings stay on the same connection and report progress once per LiveView chunk', async ({ page }) => {
  const { sockets, sizes, progress, compressed } = await openLibrary(page)
  await upload(page).setInputFiles(meter)
  await expectStored(page, meter)
  await expectIdle(page)
  expect(sockets).toHaveLength(1)
  expect(sockets[0].isClosed()).toBe(false)
  expect(sizes).toEqual(compressed ? Array(100).fill(2_000) : [64_000, 64_000, 64_000, 8_000])
  expect(progress).toEqual([32, 64, 96, 100])
})

test('the panel stands above the faces in the corner', async ({ page }) => {
  await openLibrary(page)
  await upload(page).setInputFiles([meter])
  const uploads = page.locator('.upload-manager-drawer')
  await expect(uploads).toBeVisible()
  const [panel, faces] = await Promise.all([uploads, page.locator('.presences')].map(el => el.boundingBox()))
  expect(panel.y + panel.height).toBeLessThanOrEqual(faces.y)
  await expectStored(page, meter)
})

test('parallel files keep their bytes across exact boundaries and a later repetitive section', async ({ page }) => {
  const { sockets, sizes, compressed } = await openLibrary(page)
  const readings = Buffer.alloc(64_000)
  for (let i = 0; i < readings.length; i += 2) readings.writeUInt16LE(i, i)
  const files = [
    { name: 'later.bin', mimeType: 'application/octet-stream', buffer: Buffer.concat([readings, Buffer.alloc(128_001)]) },
    { ...meter, name: 'exact.txt', buffer: Buffer.alloc(64_000, 'x') },
    { name: 'readings.bin', mimeType: 'application/octet-stream', buffer: readings },
    { ...meter, name: 'tail.txt', buffer: Buffer.alloc(2_001, 'y') },
  ]
  // Hold one of the first three transfers. The fourth can start only if
  // another transfer runs in parallel and frees its slot.
  await holdFirstReply(page, files)
  await expectStored(page, files[3])
  await page.evaluate(() => window.releaseUploadReply())
  for (const file of files.slice(0, 3)) await expectStored(page, file)
  await expectIdle(page)
  expect(sockets).toHaveLength(1)
  expect(sockets[0].isClosed()).toBe(false)
  expect(sizes.filter(n => n === 64_000)).toHaveLength(compressed ? 2 : 5)
  expect(sizes.filter(n => n === 2_000)).toHaveLength(compressed ? 97 : 0)
  expect(sizes.filter(n => n === 1)).toHaveLength(compressed ? 2 : 1)
})

test('a write beyond the declared size fails and frees the slot for the next file', async ({ page }) => {
  const { sockets, progress } = await openLibrary(page)
  await page.evaluate(() => {
    window.BrandoUploads._hook._maxTransfers = 1
    const ws = window.liveSocket.getSocket().conn
    const send = ws.send.bind(ws)
    // One extra byte provokes the real upload channel's size error.
    ws.send = data => {
      if (!(data instanceof ArrayBuffer)) return send(data)
      ws.send = send
      const extra = new Uint8Array(data.byteLength + 1)
      extra.set(new Uint8Array(data))
      send(extra.buffer)
    }
  })
  const oversized = { ...meter, name: 'extra.txt', buffer: Buffer.alloc(64_000, 'x') }
  await upload(page).setInputFiles([oversized, meter])
  await expect(item(page, oversized.name).locator('.error-label')).toBeVisible()
  await expectStored(page, meter)
  await expectIdle(page)
  await expect(row(page, oversized.name)).toHaveCount(0)
  expect(progress[0]).toEqual({ error: 'file_size_limit_exceeded' })
  expect(sockets).toHaveLength(1)
  expect(sockets[0].isClosed()).toBe(false)
})

// Delay exactly one acknowledgment, after the upload channel has joined and
// written bytes. Other replies (including cancel and the next file) still flow.
async function holdFirstReply(page, files) {
  await page.evaluate(() => {
    delete window.releaseUploadReply
    const socket = window.liveSocket.getSocket()
    // An earlier split chunk can still have replies in flight.
    const existing = new Set(socket.channels.map(channel => channel.topic))
    const ws = socket.conn
    const receive = ws.onmessage
    ws.onmessage = event => {
      if (typeof event.data !== 'string') return receive(event)
      const [join, ref, topic, kind] = JSON.parse(event.data)
      if (!topic.startsWith('lvu:') || existing.has(topic) || kind !== 'phx_reply' || ref === join) return receive(event)
      ws.onmessage = receive
      window.releaseUploadReply = () => receive(event)
    }
  })
  await upload(page).setInputFiles(files)
  await page.waitForFunction(() => typeof window.releaseUploadReply === 'function')
}

async function pauseQueue(page, first = meter) {
  await page.evaluate(() => { window.BrandoUploads._hook._maxTransfers = 1 })
  await holdFirstReply(page, [first, { ...meter, name: 'next.txt' }])
}

for (const length of [64_000, meter.buffer.length]) {
  test(`a missing acknowledgment times out a ${length}-byte transfer and frees the slot`, async ({ page }) => {
    await page.clock.install()
    const { sockets, progress } = await openLibrary(page)
    await pauseQueue(page, { ...meter, buffer: meter.buffer.subarray(0, length) })
    // Expire the client's timer, even if the writer already closed the file.
    await page.clock.fastForward(10_001)
    await expect(item(page, meter.name).locator('.error-label')).toBeVisible()
    await expectStored(page, { ...meter, name: 'next.txt' })
    await page.evaluate(() => window.releaseUploadReply())
    await expectIdle(page)
    await expect(row(page, meter.name)).toHaveCount(0)
    expect(progress).toEqual([{ error: 'timeout' }, 32, 64, 96, 100])
    expect(sockets).toHaveLength(1)
    expect(sockets[0].isClosed()).toBe(false)
  })
}

test('cancelling during a chunk releases the next file and a late reply cannot finish the cancelled file', async ({ page }) => {
  await page.clock.install()
  const { sockets, progress } = await openLibrary(page)
  await pauseQueue(page)
  await item(page, meter.name).getByRole('button', { name: 'Avbryt' }).click()
  await expectStored(page, { ...meter, name: 'next.txt' })
  await page.evaluate(() => window.releaseUploadReply())
  // A cancelled channel must not send an error when its old timer expires.
  await page.clock.fastForward(10_001)
  await expectIdle(page)
  expect(progress).toEqual([32, 64, 96, 100])
  await expect(item(page, meter.name)).toHaveCount(0)
  await expect(row(page, meter.name)).toHaveCount(0)
  expect(sockets).toHaveLength(1)
  expect(sockets[0].isClosed()).toBe(false)
})

test('a cancellation acknowledged after the local timeout releases the file', async ({ page }) => {
  await page.clock.install()
  const { sockets } = await openLibrary(page)
  await pauseQueue(page)
  await page.evaluate(() => {
    const ws = window.liveSocket.getSocket().conn
    const receive = ws.onmessage
    // The server cancels first. Hold the close and the cancellation diff
    // until the browser has timed out and removed its upload listener.
    const pending = []
    ws.onmessage = event => {
      pending.push(event)
      if (typeof event.data === 'string' && event.data.includes('b:uploads:cancel')) {
        window.resumeCancel = () => {
          ws.onmessage = receive
          pending.forEach(receive)
        }
      }
    }
  })
  await item(page, meter.name).getByRole('button', { name: 'Avbryt' }).click()
  await page.waitForFunction(() => typeof window.resumeCancel === 'function')
  await page.clock.fastForward(10_001)
  await page.evaluate(() => {
    window.resumeCancel()
    window.releaseUploadReply()
  })
  await expectStored(page, { ...meter, name: 'next.txt' })
  await expectIdle(page)
  await expect(row(page, meter.name)).toHaveCount(0)
  expect(sockets).toHaveLength(1)
  expect(sockets[0].isClosed()).toBe(false)
})

test('an interrupted transfer and its queue leave no slots occupied after reconnect and can be retried', async ({ page }) => {
  await page.clock.install()
  const { sockets, progress } = await openLibrary(page)
  await pauseQueue(page)
  const reconnected = page.waitForEvent('websocket', socket => new URL(socket.url()).pathname === '/live/websocket')
  await page.evaluate(() => new Promise(resolve => window.liveSocket.disconnect(resolve)))
  await page.evaluate(() => window.liveSocket.connect())
  await reconnected
  await syncLV(page)
  expect(sockets[0].isClosed()).toBe(true)
  expect(await page.evaluate(() => typeof window.releaseUploadReply)).toBe('function')
  await expectIdle(page)
  await expect(row(page, meter.name)).toHaveCount(0)
  await expect(row(page, 'next.txt')).toHaveCount(0)
  await upload(page).setInputFiles(meter)
  await expectStored(page, meter)
  await page.clock.fastForward(10_001)
  await expectIdle(page)
  expect(progress).toEqual([32, 64, 96, 100])
  expect(sockets).toHaveLength(2)
})

test('repeated timeouts remove only the failed file from the sticky queue and allow a retry', async ({ page }) => {
  await page.clock.install()
  await openLibrary(page)
  // Stagger the client timers so the second file is still in flight
  // when the first one fails. Neither acknowledgment reaches LiveView.
  await holdFirstReply(page, [meter])
  await page.clock.fastForward(5_000)
  const other = { ...meter, name: 'other.txt' }
  await holdFirstReply(page, [other])
  await page.clock.fastForward(5_001)
  await expect(item(page, meter.name).locator('.error-label')).toBeVisible()
  expect(await trackedFiles(page)).toEqual([other.name])

  await page.clock.fastForward(5_000)
  await expect(item(page, other.name).locator('.error-label')).toBeVisible()
  await expectIdle(page)
  await upload(page).setInputFiles(meter)
  await expectStored(page, meter)
  await expectIdle(page)
})
