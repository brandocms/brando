import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// A connected tool's proposal to replace an image's file
// (`replace_image_file`) with one of other proportions: the review warns, and
// keeps both files side by side inside the card at phone width. The review and
// the apply are in assistant_image_replacement_live_test.exs.

const openProposal = async page => {
  await page.goto('/admin/assistant/connected')
  await syncLV(page)
  await page.locator('#assistant-connected-list li a').first().click()
  await expect(page).toHaveURL(/\/admin\/assistant\/connected\/[0-9a-f-]+$/)
  await syncLV(page)
  return page.locator('.assistant-proposal')
}

test('warns when the new file has other proportions', async ({ page }, testInfo) => {
  await page.setViewportSize({ width: 1440, height: 1000 })
  const response = await page.request.post('/e2e/setup_fixtures/mcp-image-replacement-wide')
  expect(response.ok()).toBe(true)

  const review = await openProposal(page)
  const card = review.locator('.assistant-replacement')
  await expect(card.locator('.assistant-replacement-file.is-new img')).toHaveAttribute('height', '1350')
  await expect(card.locator('.assistant-feedback.is-warning')).toBeVisible()
  await page.screenshot({ path: testInfo.outputPath('assistant-image-replacement-wide.png'), fullPage: true })

  // At phone width the two files stay side by side, inside the card
  await page.setViewportSize({ width: 390, height: 900 })
  const box = await card.boundingBox()
  const files = await card.locator('.assistant-replacement-files').boundingBox()
  expect(files.x + files.width).toBeLessThanOrEqual(box.x + box.width + 1)
})
