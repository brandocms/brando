import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

test('a site admin can protect the site, let visitors in and reopen it', async ({ page, browser, baseURL, sandboxUserAgent }) => {
  const setup = await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')
  expect(setup.ok()).toBeTruthy()
  await page.goto('/admin/config/utils')
  await syncLV(page)
  const control = page.getByRole('switch', { name: 'Passordbeskyttelse' })
  await expect(control).not.toBeChecked()
  await control.click()
  await expect(control).toBeChecked()

  // Re-enter the admin and check the persisted value while visitors are locked out.
  await page.reload()
  await syncLV(page)
  await expect(control).toBeChecked()
  await expect(page.locator('#utils-lockdown')).not.toContainText('fixture-visitor')

  const context = await browser.newContext({ baseURL, userAgent: sandboxUserAgent })
  try {
    const visitor = await context.newPage()
    await visitor.goto('/')
    await expect(visitor).toHaveURL(/\/coming-soon$/)
    await visitor.getByLabel('Password', { exact: true }).fill('incorrect')
    await visitor.getByRole('button', { name: 'Open site' }).click()
    await expect(visitor.getByRole('alert')).toBeVisible()
    await visitor.getByLabel('Password', { exact: true }).fill('fixture-visitor')
    await visitor.getByRole('button', { name: 'Open site' }).click()
    await expect(visitor).toHaveURL(new URL('/', baseURL).href)
    await visitor.reload()
    await expect(visitor).toHaveURL(new URL('/', baseURL).href)

    await context.clearCookies()
    await visitor.goto('/')
    await expect(visitor).toHaveURL(/\/coming-soon$/)
    await control.click()
    await expect(control).not.toBeChecked()
    await visitor.goto('/')
    await expect(visitor).toHaveURL(new URL('/', baseURL).href)
  } finally {
    await context.close()
  }
})
