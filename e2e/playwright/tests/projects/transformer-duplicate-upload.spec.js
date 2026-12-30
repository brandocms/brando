import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// The upload manager asks about a file the library has already. "Use existing"
// puts that image where the upload went, also when the upload added the card.
test('a duplicate dropped as a new card takes the existing image when asked to', async ({ page }) => {
  const data = {
    schema: 'E2eProject.Projects.Client', creator_id: 1, fields: ['id'],
    attributes: { name: 'Duplicates', slug: 'duplicates', status: 'draft', language: 'en' },
  }
  const response = await page.request.post('/__e2e/db/factory', { data })
  expect(response.ok(), await response.text()).toBe(true)
  const { id } = await response.json()
  await page.goto(`/admin/projects/clients/transformer/${id}`)
  await syncLV(page)

  const cards = page.locator('.transformer-entries > .transformer-entry')
  const manager = page.locator('#brando-upload-manager-lv')
  for (const [at, title] of ['First', 'Second'].entries()) {
    const chooser = page.waitForEvent('filechooser')
    await page.locator('.transformer-uploader [data-pick]').first().click()
    await (await chooser).setFiles('./fixtures/image.jpg')
    await expect(cards).toHaveCount(at + 1)
    await expect(cards.nth(at)).not.toHaveClass(/pending/)
    await cards.nth(at).locator('[name="transformer_item[title]"]').fill(title)
    await syncLV(page)
  }

  const existing = manager.getByRole('button', { name: 'Use existing' })
  await existing.click()
  await expect(existing).toHaveCount(0)
  await syncLV(page)
  await page.getByTestId('submit').click()
  await expect(page).toHaveURL(/\/admin\/projects\/clients$/)

  // The same rows with their images, in the client's own form
  await page.goto(`/admin/projects/clients/update/${id}`)
  await syncLV(page)
  await page.getByRole('button', { name: 'Inline fields' }).click()
  const images = page.locator('#client_inline_rows-sortable > .subform-entry').locator('.media-field img')
  await expect(images).toHaveCount(2)
  const [first, second] = await images.evaluateAll(all => all.map(image => image.getAttribute('src')))
  expect(second).toBe(first)
})
