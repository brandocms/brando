import { readFileSync } from 'node:fs'
import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'
import { seededMedia } from '../../test-support/seededMedia'

// A PDF in the file library, then the Replace file dialog on its row. The
// replacement upload is the subject; the original is a fixture.
async function openReplaceDialog(page) {
  const { assets: [{ filename }] } = await seededMedia(page, 'file', 'default', ['test.pdf'])
  const original = readFileSync('./fixtures/test.pdf')
  await page.goto('/admin/assets/files')
  await syncLV(page)
  const row = page.locator('.list-row').filter({ hasText: filename })
  await expect(row).toBeVisible()
  const expectedCount = await page.locator('.list-row').count()
  const id = await row.getAttribute('data-id')
  const url = await row.locator('.library-file-action a').getAttribute('href')
  await row.getByTestId('circle-dropdown-button').click()
  await page.getByRole('button', { name: 'Replace file', exact: true }).click()
  const dialog = page.getByRole('dialog', { name: 'Replace file', exact: true })
  await expect(dialog).toBeVisible()
  await expect(dialog.locator('.replacement-current .name')).toContainText(filename)
  await expect(dialog.locator('.replacement-current .updated')).toHaveText(url)
  return { row, id, url, dialog, original, expectedCount }
}

test('replaces a resource file while keeping its ID and download URL', async ({ page }, testInfo) => {
  await page.setViewportSize({ width: 1440, height: 1000 })
  const { row, id, url, dialog, original, expectedCount } = await openReplaceDialog(page)
  await expect(page.locator('.progress-popup')).toHaveCount(0)
  await page.screenshot({ path: testInfo.outputPath('replace-file-dialog.png') })
  const replacement = Buffer.concat([original, Buffer.from('\n% Revised annual report\n')])
  await dialog.getByLabel('Replacement file').setInputFiles({
    name: 'revised-annual-report.pdf',
    mimeType: 'application/pdf',
    buffer: replacement,
  })
  await expect(dialog).not.toBeVisible()
  await expect(row).toHaveAttribute('data-id', id)
  await expect(row.locator('.library-file-action a')).toHaveAttribute('href', url)
  const download = await page.request.get(url)
  expect(download.status()).toBe(200)
  expect(await download.body()).toEqual(replacement)
  await expect(page.locator('.list-row')).toHaveCount(expectedCount)
  await expect(page.getByText(`${expectedCount} ${expectedCount === 1 ? 'file' : 'files'}`, { exact: true })).toBeVisible()
  await expect(row).toContainText(`${replacement.length} B`)
  await expect(page.locator('.progress-popup')).toHaveCount(0)
  await page.screenshot({ path: testInfo.outputPath('replaced-file-listing.png') })
  await page.reload()
  await expect(row).toHaveAttribute('data-id', id)
  expect(await (await page.request.get(url)).body()).toEqual(replacement)
})

test('a refused replacement keeps the dialog open and the original file', async ({ page }) => {
  const { url, dialog, original } = await openReplaceDialog(page)
  await dialog.getByLabel('Replacement file').setInputFiles({
    name: 'wrong-extension.txt',
    mimeType: 'text/plain',
    buffer: Buffer.from('This must not replace the PDF'),
  })
  const refused = page.locator('#brando-upload-manager .upload-item.status-error').filter({ hasText: 'wrong-extension.txt' })
  await expect(refused.locator('.error-label')).toBeVisible()
  await expect(dialog).toBeVisible()
  expect(await (await page.request.get(url)).body()).toEqual(original)
})
