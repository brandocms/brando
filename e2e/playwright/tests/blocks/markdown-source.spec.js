import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// A placement's approved version is a hidden input, which LiveView's form
// recovery sends again after a reconnect. Approving, imports from a signed
// push and the follow policy are in `e2e/test/unit/markdown_source_test.exs`.
test.describe('Markdown source placements', () => {
  test('the approved version survives a reconnect, and the placement fits a phone', async ({ page }) => {
    expect((await page.request.post('/e2e/setup_fixtures/markdown-source')).ok()).toBeTruthy()
    await page.setViewportSize({ width: 1440, height: 1100 })
    await page.goto('/admin/pages/create')
    await syncLV(page)
    await page.getByLabel('Title', { exact: true }).fill('Connected documentation')
    await page.getByLabel('URI', { exact: true }).fill('connected-documentation')
    await page.getByRole('button', { name: 'Add block', exact: true }).last().click()
    await page.getByRole('button', { name: '05 LIVE PREVIEW TEST' }).click()
    await expect(page.locator('.module-picker-namespace.active')).toContainText('05 LIVE PREVIEW TEST')
    await page.getByRole('button', { name: 'Repository document', exact: true }).click()
    await syncLV(page)

    const editor = page.locator('.markdown-source-editor')
    await editor.getByLabel('Source', { exact: true }).selectOption({ label: 'Installation guide' })
    await syncLV(page)
    const first = await editor.getByLabel('Preview a version').locator('option').filter({ hasText: 'aaaaaaaaaaaa' }).getAttribute('value')
    await editor.getByLabel('Preview a version').selectOption(first)
    await expect(editor.getByRole('region', { name: 'Markdown preview' })).toBeVisible()
    await editor.getByRole('button', { name: 'Use displayed version' }).click()
    await syncLV(page)
    const version = editor.locator('input[type=hidden][name$="[version_id]"]')
    await expect(version).toHaveValue(first)

    await page.evaluate(() => window.liveSocket.disconnect())
    await expect(page.locator('.phx-connected').first()).toBeHidden()
    await page.evaluate(() => window.liveSocket.connect())
    await syncLV(page)
    await expect(version).toHaveValue(first)
    await expect(page.getByLabel('Title', { exact: true })).toHaveValue('Connected documentation')

    await page.setViewportSize({ width: 390, height: 844 })
    // The page settles in the frames after a resize, so poll the measurement
    await expect.poll(() => page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true)
  })
})
