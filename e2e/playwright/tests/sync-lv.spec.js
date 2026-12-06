import { test, expect } from '../test-support/setupAuth'
import { syncLV } from '../utils'

// syncLV is behind most actions in the suite; these pin the page states where
// returning early or hanging would break callers far from here.

test('syncLV waits for a pending navigation and settles the page it lands on', async ({ page }) => {
  await page.goto('/admin')
  await syncLV(page)

  let release
  const released = new Promise(resolve => (release = resolve))
  let requested
  const navigationRequested = new Promise(resolve => (requested = resolve))
  await page.route('**/admin/config/utils', async route => {
    requested()
    await released
    await route.continue()
  })

  await page.evaluate(() => {
    window.location.href = '/admin/config/utils'
  })
  await navigationRequested

  // The outgoing page is still connected and idle while the response is held.
  // Chrome holds DevTools messages to a frame until its navigation commits, so
  // a check evaluated in the page waits as Playwright's locator assertions do.
  // A second is far longer than a check of a settled page takes, so a helper
  // that does not wait for the navigation has returned by then.
  const sync = syncLV(page).then(() => 'settled')
  const heldOutcome = await Promise.race([
    sync,
    new Promise(resolve => setTimeout(() => resolve('pending'), 1000)),
  ])
  expect(heldOutcome).toBe('pending')

  release()
  await sync
  expect(new URL(page.url()).pathname).toBe('/admin/config/utils')
  expect(
    await page.evaluate(() => ({
      connected: document.querySelectorAll('.phx-connected').length > 0,
      joining: document.querySelectorAll('[data-phx-session]:not(.phx-connected)').length,
    }))
  ).toEqual({ connected: true, joining: 0 })
})

test('syncLV times out with its own error while a dialog blocks the page', async ({ page }) => {
  await page.goto('/admin')
  await syncLV(page)

  // Held open: with a listener, Playwright leaves the dialog to the test.
  let openDialog
  page.on('dialog', dialog => (openDialog = dialog))

  // Keep a click in flight, then block the page's main thread with an alert
  // once syncLV is waiting on it.
  await page.evaluate(() => {
    document.querySelector('[data-phx-session]').classList.add('phx-click-loading')
    setTimeout(() => alert('blocking'), 500)
  })

  const started = Date.now()
  await expect(syncLV(page, 1500)).rejects.toThrow(/^syncLV: LiveViews not settled after 1500ms/)
  expect(Date.now() - started).toBeLessThan(10000)

  await openDialog.dismiss()
})
