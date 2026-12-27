import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// The migration report, the export and the import are in
// authorization_tools_live_test.exs. What needs a browser: focus moving to the
// import preview, and the layout at narrow widths.
const reviewed = {
  format: 'brando.authorization',
  version: 1,
  scope: 'standalone',
  groups: [{ key: 'campaign-reviewers', name: 'Campaign reviewers', description: 'An extra pair of eyes.', preset: null, permissions: ['brando.admin.access', 'brando.pages.read'] }],
}

test('shows useful invalid-file feedback, focuses the preview and fits narrow screens', async ({ page }, testInfo) => {
  await page.goto('/admin/config/utils')
  await syncLV(page)
  const file = page.getByLabel('Group configuration JSON file')
  await file.setInputFiles({ name: 'broken.json', mimeType: 'application/json', buffer: Buffer.from('not valid json') })
  await page.getByRole('button', { name: 'Preview import' }).click()
  await expect(page.getByRole('alert')).toContainText('not valid JSON')
  await expect(page.locator('#authorization-import-preview')).toHaveCount(0)

  // Two highly compressible LiveView chunks outside the UploadManager queue.
  await file.setInputFiles({ name: 'reviewed-groups.json', mimeType: 'application/json', buffer: Buffer.from(JSON.stringify(reviewed).padStart(128_000)) })
  await page.getByRole('button', { name: 'Preview import' }).click()
  await expect(page.locator('#authorization-import-preview')).toContainText('Campaign reviewers')
  await expect(page.locator('#import-preview-title')).toBeFocused()

  await page.getByRole('button', { name: 'Run migration report' }).click()
  await expect(page.locator('#authorization-migration-report')).toBeVisible()
  for (const width of [768, 390]) {
    await page.setViewportSize({ width, height: 900 })
    await expect(page.getByRole('link', { name: 'Review groups', exact: true })).toBeVisible()
    // The page settles in the frames after a resize, so poll the measurement
    await expect.poll(() => page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true)
    await page.screenshot({ path: testInfo.outputPath(`authorization-tools-${width}.png`), fullPage: true })
  }
})

test('a server upload timeout unlocks the import form for a retry', async ({ page }) => {
  expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
  await page.clock.install()
  await page.goto('/admin/config/utils')
  await syncLV(page)
  const file = page.getByLabel('JSON-fil med gruppekonfigurasjon')
  const preview = page.getByRole('button', { name: 'Forhåndsvis import' })
  const config = { name: 'reviewed-groups.json', mimeType: 'application/json', buffer: Buffer.from(JSON.stringify(reviewed).padStart(128_000)) }
  await page.evaluate(() => {
    const ws = window.liveSocket.getSocket().conn
    const receive = ws.onmessage
    const send = ws.send.bind(ws)
    window.closedUpload = new Promise(resolve => {
      ws.onmessage = event => {
        if (typeof event.data !== 'string') return receive(event)
        const [join, ref, topic, kind] = JSON.parse(event.data)
        if (!topic.startsWith('lvu:')) return receive(event)
        if (kind === 'phx_close') {
          ws.send = send
          ws.onmessage = receive
          resolve()
        }
        if (kind !== 'phx_reply' || join === ref || window.releaseUploadReply) return receive(event)
        // Hold the first ack until the server has started its chunk timer.
        // The second read (including any compressed parts) never arrives.
        ws.send = data => {
          if (!(data instanceof ArrayBuffer)) return send(data)
          window.stalledUpload = true
        }
        window.releaseUploadReply = () => receive(event)
      }
    })
  })
  await file.setInputFiles(config)
  await preview.click()
  await page.waitForFunction(() => typeof window.releaseUploadReply === 'function')
  await expect(file).toBeDisabled()
  await page.evaluate(() => window.releaseUploadReply())
  await page.waitForFunction(() => window.stalledUpload)
  // Keep the client timer pending until Phoenix closes the channel.
  await page.clock.pauseAt(await page.evaluate(() => Date.now() + 1000))
  await page.evaluate(() => window.closedUpload)
  await page.clock.resume()
  await expect(file).toBeEnabled()
  await file.setInputFiles(config)
  await preview.click()
  await expect(page.locator('#authorization-import-preview')).toContainText('Campaign reviewers')
})
