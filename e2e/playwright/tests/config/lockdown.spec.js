import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

test('a site admin can protect the site, let visitors in and reopen it', async ({ page, browser, baseURL, sandboxUserAgent }) => {
  await page.setViewportSize({ width: 1440, height: 1000 })
  const setup = await page.request.post('/e2e/setup_fixtures/lockdown-site-admin')
  expect(setup.ok()).toBeTruthy()
  await page.goto('/admin')
  await syncLV(page)
  await page.locator('#navigation [data-nav-expand]').filter({ hasText: 'Konfigurasjon' }).click()
  await page.getByRole('link', { name: 'Verktøy', exact: true }).click()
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
    const heading = visitor.getByRole('heading', { name: 'Welcome to Brando!' })
    await visitor.goto('/')
    await expect(visitor).toHaveURL(/\/coming-soon$/)
    await visitor.getByLabel('Password', { exact: true }).fill('incorrect')
    await visitor.getByRole('button', { name: 'Open site' }).click()
    await expect(visitor.getByRole('alert')).toBeVisible()
    await visitor.getByLabel('Password', { exact: true }).fill('fixture-visitor')
    await visitor.getByRole('button', { name: 'Open site' }).click()
    await expect(visitor).toHaveURL(new URL('/', baseURL).href)
    await expect(heading).toBeVisible()
    await visitor.reload()
    await expect(visitor).toHaveURL(new URL('/', baseURL).href)
    await expect(heading).toBeVisible()

    await control.click()
    await expect(control).not.toBeChecked()
    await control.click()
    await expect(control).toBeChecked()
    // The previous visitor session must not open a new lock.
    await visitor.goto('/')
    await expect(visitor).toHaveURL(/\/coming-soon$/)
    await control.click()
    await expect(control).not.toBeChecked()
    await visitor.goto('/')
    await expect(visitor).toHaveURL(new URL('/', baseURL).href)
    await expect(heading).toBeVisible()
  } finally {
    await context.close()
  }
})
