import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// Nothing is stored of a picture's caption until somebody writes one. The first that is
// written is stored before those of the pictures above it, which have none.
test('the first captions in a gallery are of the pictures they were typed for', async ({ page }) => {
  test.setTimeout(120000)
  await page.goto('/admin/pages/create')
  await syncLV(page)
  await page.getByLabel('Title', { exact: true }).fill('First captions')
  await page.getByLabel('URI').fill('first-captions')
  await page.getByRole('button', { name: 'Add block' }).click()
  await page.getByRole('button', { name: '05 LIVE PREVIEW TEST' }).click()
  await page.getByRole('button', { name: 'Gallery with Controls' }).click()
  await syncLV(page)

  const gallery = page.locator('.gallery-block')
  const objects = gallery.locator('.gallery-object')
  await gallery.locator('.file-input').setInputFiles(['./fixtures/image.jpg', './fixtures/image2.jpg', './fixtures/image.jpg'])
  await expect(objects.locator('.gallery-tile-square img')).toHaveCount(3, { timeout: 30000 })
  await syncLV(page)

  const dialog = page.getByRole('dialog').filter({ hasText: 'Edit captions' })
  const write = async (index, alt, credits) => {
    await objects.nth(index).getByRole('button', { name: 'Configure' }).click()
    const input = dialog.getByLabel('Alt text')
    await input.click()
    await input.pressSequentially(alt, { delay: 120 })
    await expect(input).toBeFocused()
    await expect(input).toHaveValue(alt)
    await dialog.getByLabel('Credits').fill(credits)
    await syncLV(page)
    await expect(input).toHaveValue(alt)
    await dialog.getByRole('button', { name: 'Close dialog' }).click()
  }

  await write(2, 'Of the third picture', 'Third')
  await write(0, 'Of the first picture', 'First')

  await page.keyboard.press('ControlOrMeta+s')
  await expect(page).toHaveURL(/\/update\//, { timeout: 30000 })
  await page.reload()
  await syncLV(page)
  const texts = () => objects.evaluateAll(objects => objects.map(object =>
    ['alt', 'credits'].map(field => object.querySelector(`[name$="[${field}]"]`).value)))
  expect(await texts()).toEqual([['Of the first picture', 'First'], ['', ''], ['Of the third picture', 'Third']])
})
