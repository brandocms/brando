import { test, expect } from '../../test-support/setupAuth'
import { e2eUrl } from '../../test-support/e2eUrl'
import { syncLV } from '../../utils'

// The E2E server's own receiver (`E2EWebhookReceiverController`) keeps every
// delivery. Webhooks may call it because the E2E config allows http on
// localhost. Deliveries, their signature, redelivery and the password prompt
// are in webhooks_test.exs, webhooks/signature_test.exs and
// webhooks_live_test.exs; what needs a browser is the secret shown once
// (the WebhookSecret hook) and the screens at phone width.
const receiver = (inbox) => e2eUrl(`/e2e/webhook-receiver/${inbox}`)

test.describe('Webhooks', () => {
  test('create, see the secret once, and the delivery log stacks on a phone', async ({ page }, testInfo) => {
    await page.setViewportSize({ width: 1440, height: 900 })
    await page.goto('/admin/config/webhooks/new')
    await syncLV(page)

    await page.locator('#webhook-name').fill('E2E receiver')
    await page.locator('#webhook-url').fill(receiver(`inbox-${Date.now()}-${Math.round(Math.random() * 1e6)}`))
    await page.getByTestId('webhook-save').click()
    await expect(page).toHaveURL(/\/admin\/config\/webhooks\/\d+\/edit$/)
    const webhookId = page.url().match(/webhooks\/(\d+)\/edit/)[1]

    // The secret, once
    const secretField = page.getByTestId('webhook-secret-value')
    await expect(page.getByTestId('webhook-secret')).toBeVisible()
    await expect(secretField).toHaveValue(/^whsec_/)
    await expect(secretField).toBeInViewport()
    await expect(secretField).toBeFocused()
    const secret = await secretField.inputValue()
    await page.screenshot({ path: testInfo.outputPath('webhook-secret.png') })

    await page.getByTestId('webhook-secret-done').click()
    await expect(page.getByTestId('webhook-secret')).toBeHidden()
    await expect(secretField).toHaveValue('')
    expect(await page.content()).not.toContain(secret)

    await page.reload()
    await syncLV(page)
    await expect(page.getByTestId('webhook-secret')).toBeHidden()
    expect(await page.content()).not.toContain(secret)

    // A test event gives the log a row
    await page.goto(`/admin/config/webhooks/${webhookId}/deliveries`)
    await syncLV(page)
    await page.getByTestId('webhook-send-test').click()
    const rows = page.getByTestId('webhook-log').locator('tbody tr')
    await expect(rows).toHaveCount(1)
    await expect(rows.first()).toHaveAttribute('data-state', 'succeeded')
    await page.screenshot({ path: testInfo.outputPath('delivery-log.png'), fullPage: true })

    // On a phone the log stacks instead of widening the page. Polled: right
    // after the resize the layout can still be the desktop one (it read 112px
    // over once), which is the resize settling, not the log overflowing.
    await page.setViewportSize({ width: 390, height: 844 })
    await expect
      .poll(() => page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth))
      .toBeLessThanOrEqual(1)
  })
})

// Webhooks and Notifications share the Integrations workspace, driven in
// Norwegian, whose labels run longest.
test('the integration screens fit a phone', async ({ page }) => {
  expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
  await page.setViewportSize({ width: 390, height: 844 })

  for (const path of [
    '/admin/config/integrations',
    '/admin/config/webhooks',
    '/admin/config/webhooks/new',
    '/admin/config/webhooks/deliveries',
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
