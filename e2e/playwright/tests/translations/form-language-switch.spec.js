import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// In an entry's form, the content language switch at the foot of the sidebar
// (ContentLanguageSwitch) asks the browser's own confirm() before it leaves
// unsaved changes. What each language opens is in form_language_switch_test.exs.

const options = page => page.locator('#content-language-options')
const option = (page, name) => options(page).getByRole('option', { name: new RegExp(`^${name}`) })

async function openSwitch(page) {
  await page.locator('#content-language-trigger').click()
  await expect(options(page)).toBeVisible()
}

async function articles(page, data = {}) {
  const response = await page.request.post('/e2e/synchronized-translation', { data })
  expect(response.ok()).toBeTruthy()
  return response.json()
}

test.beforeEach(async ({ page }) => {
  await page.setViewportSize({ width: 1440, height: 1000 })
})

test('asks about unsaved changes, and staying keeps the form on its language', async ({ page }) => {
  const { source_id: sourceId } = await articles(page)

  await page.goto(`/admin/sync_test/articles/update/${sourceId}`)
  await syncLV(page)
  await openSwitch(page)

  // Offline, the edit stays out of recovery storage
  await page.evaluate(() => window.liveSocket.disconnect())
  const title = page.locator('input[name$="[title]"]').first()
  await title.fill('Ulagret tittel')

  const dialogPromise = page.waitForEvent('dialog')
  const click = option(page, 'English').click()
  const dialog = await dialogPromise
  await dialog.dismiss()
  await click

  await expect(page).toHaveURL(new RegExp(`/update/${sourceId}$`))
  await expect(title).toHaveValue('Ulagret tittel')
  await expect(option(page, 'Norsk')).toHaveAttribute('aria-selected', 'true')
  await page.evaluate(() => window.liveSocket.connect())
  await syncLV(page)
})

test('a click with a modifier key asks about unsaved changes too', async ({ page }) => {
  const { source_id: sourceId } = await articles(page)

  await page.goto(`/admin/sync_test/articles/update/${sourceId}`)
  await syncLV(page)
  await openSwitch(page)

  // Offline, the edit stays out of recovery storage
  await page.evaluate(() => window.liveSocket.disconnect())
  const title = page.locator('input[name$="[title]"]').first()
  await title.fill('Ulagret tittel')

  // The option is a button the server answers: a modifier opens nothing elsewhere
  const dialogPromise = page.waitForEvent('dialog')
  const click = option(page, 'English').click({ modifiers: ['Shift'] })
  const dialog = await dialogPromise
  await dialog.dismiss()
  await click

  await expect(page).toHaveURL(new RegExp(`/update/${sourceId}$`))
  await expect(title).toHaveValue('Ulagret tittel')
  await page.evaluate(() => window.liveSocket.connect())
  await syncLV(page)
})
