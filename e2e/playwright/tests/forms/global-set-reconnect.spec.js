import { test, expect } from '../../test-support/setupAuth'
import { syncLV, routeLiveSocket, dropConnection, restoreConnection } from '../../utils'

// A global set's unsaved value comes back from a lost connection: LiveView's
// rejoin renders the stored set and replays the form, and the form shows what
// the editor typed. A save then writes it.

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
  await page.getByRole('button', { name: 'Opening hours', exact: true }).click()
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

  await expect(weekdays).toHaveValue('10–18')

  await set.getByRole('button', { name: 'Save', exact: true }).click()
  await syncLV(page)
  await page.reload()
  await syncLV(page)
  await page.getByRole('button', { name: 'Opening hours', exact: true }).click()
  await syncLV(page)
  await expect(page.getByRole('region', { name: 'Opening hours', exact: true }).getByLabel('Weekdays', { exact: true })).toHaveValue('10–18')
})
