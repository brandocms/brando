import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// The listing toolbar's Views menu (`Content.List.SavedViews`) in the
// browser: applying a view is a history entry of its own, and the menu fits
// a phone. Saving, sharing, the default view and deleting are in
// listing_saved_views_live_test.exs.

const listing = '/admin/projects/projects'

async function factory(page, schema, attributes) {
  const response = await page.request.post('/__e2e/db/factory', { data: { schema, attributes, creator_id: 1, fields: ['id'] } })
  expect(response.ok(), await response.text()).toBeTruthy()
  return response.json()
}

test('applying a saved view is a navigation Back and Forward step through, and the menu fits at 390', async ({ page }) => {
  const client = await factory(page, 'E2eProject.Projects.Client', {
    name: 'Fjord', slug: 'fjord', status: 'published', language: 'en',
  })
  await factory(page, 'E2eProject.Projects.Project', {
    title: 'Fjordhuset', slug: 'fjordhuset', client_id: client.id, introduction: '<p>By the fjord.</p>', status: 'published', language: 'en', full_case: true,
  })

  await page.setViewportSize({ width: 1440, height: 1000 })
  await page.goto(listing)
  await syncLV(page)

  const rows = page.locator('.content-list .list-row')
  const trigger = page.getByTestId('saved-views-trigger')
  const menu = page.getByTestId('saved-views-menu')
  const all = await rows.count()
  expect(all).toBeGreaterThan(1)

  await page.locator('.boolean-filter .switch').click()
  await expect(page).toHaveURL(/filter:full_case=true/)
  await expect(rows).toHaveCount(1)
  await trigger.click()
  await menu.getByRole('button', { name: 'Save current view…' }).click()
  const dialog = page.getByRole('dialog', { name: 'Save view' })
  await dialog.getByLabel('Name').fill('Full cases')
  await dialog.getByRole('button', { name: 'Save view' }).click()
  await expect(dialog).toBeHidden()

  await page.goto(listing)
  await syncLV(page)
  await expect(rows).toHaveCount(all)
  await trigger.click()
  await menu.getByRole('button', { name: /Full cases/ }).click()
  await expect(page).toHaveURL(/filter:full_case=true&view=\d+$/)
  await expect(rows).toHaveCount(1)
  await page.goBack()
  await expect(page).toHaveURL(new RegExp(`${listing}$`))
  await expect(rows).toHaveCount(all)
  await page.goForward()
  await expect(page).toHaveURL(/filter:full_case=true&view=\d+$/)
  await expect(rows).toHaveCount(1)

  await page.setViewportSize({ width: 390, height: 844 })
  await trigger.scrollIntoViewIfNeeded()
  await trigger.click()
  await expect(menu).toBeVisible()
  const box = await menu.boundingBox()
  expect(box.x).toBeGreaterThanOrEqual(0)
  expect(box.x + box.width).toBeLessThanOrEqual(390)
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true)
})
