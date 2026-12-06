import { test, expect } from '../test-support/setupAuth'
import { syncLV } from '../utils'

// The command palette from the phone's search button. Indexing and the search
// page are LiveView tests (search_test.exs, search_live_test.exs). Driven in
// Norwegian, so the locators carry the translated labels.

const palette = page => page.locator('#command-palette-dialog')
const paletteInput = page => page.locator('#command-palette-input')
const paletteResults = page => page.locator('#command-palette-results')

async function paletteSearch(page, text) {
  await paletteInput(page).fill(text)
  await expect(paletteResults(page)).toHaveAttribute('data-query', text)
}

test('the palette opens from a button on a phone', async ({ page }) => {
  expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
  await page.setViewportSize({ width: 390, height: 844 })
  await page.goto('/admin')
  await syncLV(page)

  const button = page.getByRole('button', { name: 'Søk', exact: true }).and(page.locator('#mobile-search'))
  await expect(button).toBeVisible()

  await button.click()
  await expect(palette(page)).toBeVisible()
  await expect(paletteInput(page)).toBeFocused()
  const box = await palette(page).boundingBox()
  expect(box.x).toBeGreaterThanOrEqual(0)
  expect(box.x + box.width).toBeLessThanOrEqual(390)

  await paletteSearch(page, 'test')
  // "See all results" ends the entries group, so this shows that group too
  await expect(page.locator('#command-palette-group-entries #palette-search-all')).toBeVisible()
  // ...and the rows still fit the phone
  const withRows = await palette(page).boundingBox()
  expect(withRows.x).toBeGreaterThanOrEqual(0)
  expect(withRows.x + withRows.width).toBeLessThanOrEqual(390)

  await page.keyboard.press('Escape')
  await expect(palette(page)).toBeHidden()
  await expect(button).toBeFocused()

  // Not on a wide screen, where the sidebar has the search row
  await page.setViewportSize({ width: 1440, height: 900 })
  await expect(page.locator('#mobile-search')).toBeHidden()
})
