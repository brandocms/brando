import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// The MapURLParser hook reads the address out of pasted embed code and pushes
// it to the map block. That the picked video and the map address survive an
// insert and a save is in `block_media_persistence_test.exs`.
test.describe('Map block embed code', () => {
  const createPage = async (page, title, uri) => {
    await page.goto('/admin/pages/create')
    await syncLV(page)
    await page.getByLabel('Title', { exact: true }).fill(title)
    await page.getByLabel('URI').fill(uri)
  }

  test('pasted embed code shows the map', async ({ page }) => {
    await createPage(page, 'Map Embed Test', 'map-embed-test')
    await page.getByRole('button', { name: 'Add block' }).click()
    await page.getByRole('button', { name: '05 LIVE PREVIEW TEST' }).click()
    await page.getByRole('button', { name: 'Map Embed' }).click()
    await syncLV(page)

    // Configure the map — the MapURLParser hook parses the pasted embed code
    // and pushes the "url" event (the out-of-band embed_url commit), then
    // auto-closes the config modal.
    await page.getByRole('button', { name: 'Configure map block' }).click()
    const mapModal = page.locator('[id$="_config"]:visible')
    await expect(mapModal).toBeVisible({ timeout: 5000 })
    await mapModal
      .locator('textarea')
      .fill(
        '<iframe src="https://www.google.com/maps/embed?pb=!1m18!1m12!1m3!1d2000" width="600" height="450"></iframe>'
      )
    await mapModal.getByRole('button', { name: 'Get map info' }).click()
    await syncLV(page)

    const iframe = page.locator('.map-block iframe')
    await expect(iframe).toBeVisible({ timeout: 10000 })
    await expect(iframe).toHaveAttribute('src', 'https://www.google.com/maps/embed?pb=!1m18!1m12!1m3!1d2000')
  })
})
