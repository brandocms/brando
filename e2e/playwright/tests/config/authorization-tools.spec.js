import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// The migration report, the export and the import are in
// authorization_tools_live_test.exs. What needs a browser: focus moving to the
// import preview, and the layout at narrow widths.
const reviewed = {
  format: 'brando.authorization',
  version: 1,
  scope: 'standalone',
  groups: [{ key: 'campaign-reviewers', name: 'Campaign reviewers', description: 'An extra pair of eyes.', preset: null, permissions: ['brando.admin.access', 'brando.pages.read'] }],
}

test('shows useful invalid-file feedback, focuses the preview and fits narrow screens', async ({ page }, testInfo) => {
  await page.goto('/admin/config/utils')
  await syncLV(page)
  const file = page.getByLabel('Group configuration JSON file')
  await file.setInputFiles({ name: 'broken.json', mimeType: 'application/json', buffer: Buffer.from('not valid json') })
  await page.getByRole('button', { name: 'Preview import' }).click()
  await expect(page.getByRole('alert')).toContainText('not valid JSON')
  await expect(page.locator('#authorization-import-preview')).toHaveCount(0)

  // Two highly compressible LiveView chunks outside the UploadManager queue.
  await file.setInputFiles({ name: 'reviewed-groups.json', mimeType: 'application/json', buffer: Buffer.from(JSON.stringify(reviewed).padStart(128_000)) })
  await page.getByRole('button', { name: 'Preview import' }).click()
  await expect(page.locator('#authorization-import-preview')).toContainText('Campaign reviewers')
  await expect(page.locator('#import-preview-title')).toBeFocused()

  await page.getByRole('button', { name: 'Run migration report' }).click()
  await expect(page.locator('#authorization-migration-report')).toBeVisible()
  for (const width of [768, 390]) {
    await page.setViewportSize({ width, height: 900 })
    await expect(page.getByRole('link', { name: 'Review groups', exact: true })).toBeVisible()
    // The page settles in the frames after a resize, so poll the measurement
    await expect.poll(() => page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true)
    await page.screenshot({ path: testInfo.outputPath(`authorization-tools-${width}.png`), fullPage: true })
  }
})
