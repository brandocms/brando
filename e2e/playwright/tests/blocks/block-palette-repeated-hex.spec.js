import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// A palette may give two colours the same hex value (text and accent alike).
// The container block's toolbar shows one dot per colour, and used to key
// them by hex: LiveView refused the duplicate key and the form did not open
// (#4085).
test('a container block whose palette repeats a hex value opens with a dot per colour', async ({ page }) => {
  await page.request.post('/e2e/setup_fixtures/palette-repeated-hex')
  await page.goto('/admin/pages')
  await syncLV(page)
  await page.getByRole('link', { name: 'Repeated hex palette', exact: true }).click()
  await syncLV(page)

  const toolbar = page.locator('[data-block-type="container"] .block-toolbar').first()
  await expect(toolbar.getByRole('button', { name: 'Repeated hex', exact: true })).toBeVisible()
  await expect(toolbar.locator('.circle-stack .circle.tiny')).toHaveCount(3)
})
