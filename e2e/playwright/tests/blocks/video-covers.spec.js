import { test, expect } from '../../test-support/setupAuth'
import { syncLV, toggleLivePreview, getPreviewFrame, waitForPreviewReady } from '../../utils'

test('removing the block cover reveals the shared poster in the editor and the running preview', async ({ page }) => {
  await page.route('https://bunny-cdn.e2e.test/**', route => route.abort())
  const response = await page.request.post('/e2e/setup_fixtures/video-covers')
  expect(response.ok(), await response.text()).toBeTruthy()

  const saved = await page.request.get('/director-interview')
  expect(await saved.text()).toMatch(/<video\b[^>]*\sposter="[^"]*e2e-block-cover-/)

  await page.goto('/admin/pages')
  await page.getByRole('link', { name: 'Director interview', exact: true }).click()
  await syncLV(page)
  const field = page.locator('.video-block .media-field--block:visible')
  const card = field.locator('.media-field-preview img')
  await expect(card).toHaveAttribute('src', /e2e-block-cover-/)

  await toggleLivePreview(page)
  await waitForPreviewReady(page)
  const player = getPreviewFrame(page).locator('[data-smart-video][data-booted] > [poster]')
  await expect(player).toHaveAttribute('poster', /e2e-block-cover-/)

  await field.getByRole('button', { name: 'Configure', exact: true }).click()
  const dialog = page.getByRole('dialog', { name: 'Configure video', exact: true })
  await dialog.getByRole('tab', { name: 'Display', exact: true }).click()
  await dialog.getByRole('button', { name: 'Remove cover image' }).click()
  await dialog.getByRole('button', { name: 'Done', exact: true }).click()
  await expect(card).toHaveAttribute('src', /e2e-shared-cover-/)
  await expect(player).toHaveAttribute('poster', /e2e-shared-cover-/)
})

test('changing a cover picture with a fixed poster updates the booted player', async ({ page }) => {
  await page.route('https://bunny-cdn.e2e.test/**', route => route.abort())
  const response = await page.request.post('/e2e/setup_fixtures/video-explicit-poster')
  expect(response.ok(), await response.text()).toBeTruthy()
  await page.goto('/admin/pages')
  await page.getByRole('link', { name: 'Director interview', exact: true }).click()
  await syncLV(page)
  await toggleLivePreview(page)
  await waitForPreviewReady(page)

  const player = getPreviewFrame(page).locator('[data-smart-video][data-booted]')
  const cover = player.locator('[data-cover] picture > img')
  await expect(player).toHaveAttribute('data-poster', /e2e-shared-cover-/)
  await expect(cover).toHaveAttribute('data-srcset', /e2e-block-cover-/)

  const field = page.locator('.video-block .media-field--block:visible')
  await field.getByRole('button', { name: 'Configure', exact: true }).click()
  const dialog = page.getByRole('dialog', { name: 'Configure video', exact: true })
  await dialog.getByRole('tab', { name: 'Display', exact: true }).click()
  await dialog.getByRole('button', { name: 'Select cover image' }).click()
  await page.locator('#image-picker').getByRole('button', { name: 'original', exact: true }).click()
  await page.locator('#image-picker .image-picker__image').filter({ has: page.locator('img[src*="e2e-shared-cover-"]') }).click()
  await expect(dialog.locator('.media-cover-settings img')).toHaveAttribute('src', /e2e-shared-cover-/)
  await dialog.getByRole('button', { name: 'Done', exact: true }).click()
  await expect(player).toHaveAttribute('data-poster', /e2e-shared-cover-/)
  await expect(cover).toHaveAttribute('data-srcset', /e2e-shared-cover-/)
})
