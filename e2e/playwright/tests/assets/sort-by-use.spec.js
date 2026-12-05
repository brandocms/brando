import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// "Sort by use" and "Delete unused" in the video and file libraries (#3098).
// Driven in Norwegian, so the locators name the translated labels. The
// fixture puts four videos and four files in a "Sweep" folder of each
// library: pages use three of each, one of each is used nowhere.

test.use({ viewport: { width: 1440, height: 1000 } })

async function fixtures(page) {
  expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
  const response = await page.request.post('/e2e/media-sweep-fixtures')
  expect(response.ok(), await response.text()).toBeTruthy()
  return response.json()
}

test('unused videos and files are deleted after a confirmation', async ({ page }) => {
  const { video_folder_id, file_folder_id } = await fixtures(page)

  for (const [library, folder] of [['videos', video_folder_id], ['files', file_folder_id]]) {
    await page.goto(`/admin/assets/${library}?filter:folder_id=${folder}&filter:unused=true`)
    await syncLV(page)
    await expect(page.locator('.list-row')).toHaveCount(1)
    await expect(page.getByRole('button', { name: 'Sorter etter bruk' })).toHaveCount(0)

    // Cancelling keeps it.
    await page.getByRole('button', { name: 'Slett 1 ubrukt' }).click()
    await page.getByRole('dialog').getByRole('button', { name: 'Avbryt' }).click()
    await expect(page.locator('.list-row')).toHaveCount(1)

    await page.getByRole('button', { name: 'Slett 1 ubrukt' }).click()
    await page.getByRole('dialog').getByRole('button', { name: 'Slett' }).click()
    await expect(page.locator('.list-row')).toHaveCount(0)
    await expect(page.getByRole('button', { name: 'Slett 1 ubrukt' })).toHaveCount(0)
  }
})

test('the file preview shows each file by its type', async ({ page }) => {
  const { file_folder_id } = await fixtures(page)
  await page.goto(`/admin/assets/files?filter:folder_id=${file_folder_id}`)
  await syncLV(page)

  await page.getByRole('button', { name: 'Sorter etter bruk' }).click()
  const campaign = page.locator('#file-sweep .media-sweep-group').filter({ hasText: 'Spring campaign' })
  await expect(campaign.locator('.media-sweep-tile .lucide-file-spreadsheet')).toHaveCount(1)
  await expect(campaign.locator('.media-sweep-tile .lucide-file-text')).toHaveCount(1)

  await page.getByRole('button', { name: 'Flytt filene' }).click()
  await expect(page.getByTestId('sweep-result')).toBeVisible()
  await expect(page.locator('.list-row')).toHaveCount(1)
})
