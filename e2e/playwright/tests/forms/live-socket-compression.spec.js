import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

test.beforeEach(async ({ page }) => {
  expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
})

async function create(page, schema, attributes) {
  const response = await page.request.post('/__e2e/db/factory', {
    data: { schema, attributes, creator_id: 1, fields: ['id'] },
  })
  expect(response.ok(), await response.text()).toBe(true)
  return (await response.json()).id
}

// A reconnect can put the typed value back on screen after a rejected save.
// Observe the real browser transport from before navigation through the write.
async function openEditor(page, url) {
  const sockets = []
  const sizes = []
  page.on('websocket', socket => {
    if (new URL(socket.url()).pathname !== '/live/websocket') return
    sockets.push(socket)
    socket.on('framesent', ({ payload }) => {
      if (typeof payload === 'string' && JSON.parse(payload)[4]?.event === 'save_form') {
        sizes.push(Buffer.byteLength(payload))
      }
    })
  })
  await page.goto(url)
  await syncLV(page)
  expect(await page.evaluate(() => window.liveSocket.getSocket().conn.extensions)).toContain('permessage-deflate')
  return () => {
    expect(sockets).toHaveLength(1)
    expect(sockets[0].isClosed()).toBe(false)
    return sizes
  }
}

async function save(page) {
  await page.evaluate(() => {
    window.savedCleanly = false
    window.addEventListener('phx:b:draft-reset', event => { window.savedCleanly = event.detail.clean }, { once: true })
  })
  await page.keyboard.press('ControlOrMeta+s')
  await page.waitForFunction(() => window.savedCleanly, null, { timeout: 15000 })
  await syncLV(page)
}

test('two consecutive page saves reach the database on one compressed socket', async ({ page }) => {
  const id = await create(page, 'Brando.Pages.Page', {
    title: 'Utstilling', uri: 'utstilling', language: 'en', status: 'draft', template: 'default.html',
  })
  const connected = await openEditor(page, `/admin/pages/update/${id}`)
  const title = page.getByLabel('Tittel', { exact: true })
  for (const value of ['Vårutstilling', 'Vårutstilling i Bergen']) {
    await title.fill(value)
    await save(page)
    const response = await page.request.post('/e2e/drafts/media-state', { data: { schema: 'page', entry_id: String(id) } })
    expect(response.ok()).toBe(true)
    expect((await response.json()).entry.title).toBe(value)
    connected()
  }
})

test('a much larger form saves its last row without dropping the connection', async ({ page }) => {
  const rows = Array.from({ length: 24 }, (_, sequence) => ({
    title: `Utstilling ${sequence + 1}`, sequence, status: 'draft',
    notes: Array.from({ length: 150 }, (_, i) =>
      `Verk ${sequence + 1}.${i + 1} – monteres på nordveggen. Bekreft høyde, lys og plassering med kunstneren før åpning.`
    ).join('\n'),
  }))
  const id = await create(page, 'E2eProject.Projects.Client', {
    name: 'Galleriet', slug: 'galleriet', status: 'draft', language: 'en', inline_rows: rows,
  })
  const connected = await openEditor(page, `/admin/projects/clients/update/${id}`)
  const tab = page.getByRole('button', { name: 'Inline fields' })
  await tab.click()
  const notes = page.locator('textarea[name$="[notes]"]')
  await expect(notes).toHaveCount(rows.length)
  const revised = rows.at(-1).notes + '\nKlar til åpning.'
  await notes.last().fill(revised)
  await save(page)
  // Count UTF-8 bytes in the submitted form, before compression.
  expect(Math.max(...connected())).toBeGreaterThan(400_000)
  await page.reload()
  await syncLV(page)
  await tab.click()
  await expect(notes.last()).toHaveValue(revised)
  await expect(notes.first()).toHaveValue(rows[0].notes)
})
