import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

test.describe('Notifications', () => {
  test.beforeEach(async ({ page }) => {
    const response = await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')
    expect(response.ok()).toBe(true)
  })

  test('the screens fit a phone', async ({ page }) => {
    await page.setViewportSize({ width: 390, height: 844 })

    for (const path of [
      '/admin/config/notifications',
      '/admin/config/notifications/new',
      '/admin/config/notifications/deliveries',
    ]) {
      await page.goto(path)
      await syncLV(page)
      await expect(page.locator('.integrations-workspace')).toBeVisible()
      await expect
        .poll(() => page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth), { message: path })
        .toBeLessThanOrEqual(1)
    }
  })
})
