import { test, expect } from '@playwright/test'

// The admin's origin. With multi it answers on the endpoint's host only, and
// the site (the base URL) on another; otherwise the two are the same.
const admin = process.env.BRANDO_SMOKE_ADMIN_URL || ''

test('sign in, create and edit generated content, then render it publicly', async ({ page }) => {
  await page.goto(`${admin}/admin/login`)
  await page.getByRole('textbox', { name: 'Email', exact: true }).fill('installer@example.test')
  await page.getByLabel('Password', { exact: true }).fill('installer-smoke-test')
  await page.getByRole('button', { name: 'Log in', exact: true }).click()
  await expect(page).toHaveURL(/\/admin\/?$/)

  await page.goto(`${admin}/admin/catalog/products/create`)
  await expect.poll(() => page.evaluate(() => window.liveSocket?.getSocket().conn?.extensions || ''))
    .toContain('permessage-deflate')
  await page.getByRole('textbox', { name: 'Title', exact: true }).fill('Igniter smoke product')
  await page.getByRole('textbox', { name: 'Slug', exact: true }).fill('igniter-smoke-product')
  // The status is a control beside the entry's heading: open it, pick by value
  const status = page.locator('[data-testid="status-trigger"]')
  await status.click()
  await page.locator('[data-testid="status-options"] label:has(input[value="published"])').click()
  await expect(status).toHaveAttribute('data-status', 'published')
  await page.getByTestId('submit').click()
  await expect(page).toHaveURL(/\/admin\/catalog\/products$/)
  await page.getByText('Igniter smoke product', { exact: true }).click()
  await page.getByRole('textbox', { name: 'Title', exact: true }).fill('Igniter smoke product updated')
  await page.getByTestId('submit').click()
  await expect(page).toHaveURL(/\/admin\/catalog\/products$/)

  // A Blueprint with a slug has its public pages by slug.
  const response = await page.goto('/products/igniter-smoke-product')
  expect(response.status()).toBe(200)
  await expect(page.getByRole('heading', { name: 'Igniter smoke product updated' })).toBeVisible()
})
