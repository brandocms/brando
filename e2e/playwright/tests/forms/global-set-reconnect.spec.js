import { test, expect } from '../../test-support/setupAuth'
import { syncLV, routeLiveSocket, dropConnection, restoreConnection } from '../../utils'

// A global set's unsaved value comes back from a lost connection: the open
// set is in the address, so LiveView's rejoin renders that set's stored form
// and replays it, and the form shows what the editor typed. A save then
// writes it. The set edited is the second of two, which a fresh mount does
// not open without the address.

// Resolves when the form next sends a `validate`
function watchValidates(page) {
  let waiting = []
  page.on('websocket', ws => ws.on('framesent', frame => {
    if (!String(frame.payload).includes('"event":"validate"')) return
    waiting.forEach(resolve => resolve())
    waiting = []
  }))
  return () => new Promise(resolve => waiting.push(resolve))
}

test('a global set’s typed value survives a lost connection and saves', async ({ page }) => {
  expect((await page.request.post('/e2e/setup_fixtures/global-set')).ok()).toBe(true)
  const nextValidate = watchValidates(page)
  await routeLiveSocket(page)

  await page.goto('/admin/globals')
  await syncLV(page)
  await expect(page.getByRole('region', { name: 'Address', exact: true })).toBeVisible()
  const tab = page.getByRole('button', { name: 'Opening hours', exact: true })
  await tab.click()
  await expect(page).toHaveURL(/\/admin\/globals\?set=opening_hours$/)
  await syncLV(page)

  const set = page.getByRole('region', { name: 'Opening hours', exact: true })
  const weekdays = set.getByLabel('Weekdays', { exact: true })
  await expect(weekdays).toHaveValue('09–17')

  const sent = nextValidate()
  await weekdays.fill('10–18')
  await sent
  // Out of the input, so the rejoin's patch is free to change it
  await weekdays.blur()
  await syncLV(page)

  await dropConnection(page)
  await restoreConnection(page)

  await expect(tab).toHaveAttribute('aria-pressed', 'true')
  await expect(weekdays).toHaveValue('10–18')

  await set.getByRole('button', { name: 'Save', exact: true }).click()
  await syncLV(page)
  // The saved set stays open
  await expect(tab).toHaveAttribute('aria-pressed', 'true')
  await expect(weekdays).toHaveValue('10–18')

  await page.reload()
  await syncLV(page)
  await expect(page.getByRole('region', { name: 'Opening hours', exact: true }).getByLabel('Weekdays', { exact: true })).toHaveValue('10–18')
})
