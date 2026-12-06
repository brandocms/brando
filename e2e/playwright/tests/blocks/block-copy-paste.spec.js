import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

/**
 * Opens the block action dropdown and clicks the Copy button.
 * @param {import('@playwright/test').Locator} scope - A locator scoped to the block element
 */
async function copyBlock(scope) {
  await scope.locator('.block-action-dropdown > .block-action').click()
  await scope.locator('.block-action-dropdown-content button', { hasText: 'Copy' }).click()
}

/**
 * Creates a page with the given title/uri and saves it, landing back on the
 * page list.
 */
async function createPage(page, title, uri) {
  await page.goto('/admin/pages')
  await syncLV(page)
  await page.getByRole('link', { name: 'Create page' }).click()
  await syncLV(page)
  await page.getByLabel('Title', { exact: true }).fill(title)
  await page.getByLabel('URI').fill(uri)
}

test.describe('Block Copy/Paste', () => {
  // A paste never consumes the clipboard and the clipboard outlives navigation
  // by hours, so the way out has to be explicit: the block field's actions
  // dropdown offers to drop it, naming what it holds. Until then the pills stay
  // faded out — a clipboard kept for a whole session must not shout from every
  // gap between blocks.
  test('clipboard can be cleared, and its pills stay quiet until hovered', async ({ page }) => {
    await createPage(page, 'Clear Clipboard Test', 'clear-clipboard-test')

    await page.getByRole('button', { name: 'Add block' }).click()
    await page.getByRole('button', { name: 'HEADERS' }).click()
    await page.locator('.module-picker').getByRole('button', { name: 'Heading' }).click()
    await syncLV(page)

    // Paste buttons are always in the DOM; CSS shows them from the block
    // field's `data-paste-allow`, which is there once something is copied
    const bottomPaste = page.locator('.blocks-content > .block-plus-wrapper .block-paste')
    await expect(bottomPaste).toBeHidden()

    await copyBlock(page.locator('.entry-block').first())
    await syncLV(page)

    await expect(bottomPaste).toBeVisible()
    await expect(bottomPaste).toHaveCSS('opacity', '0')
    // reaching for the plus is what reveals the pill beside it
    await page.locator('.blocks-content > .block-plus-wrapper').hover()
    await expect(bottomPaste).toHaveCSS('opacity', '1')

    await page.locator('.block-field-dropdown-toggle').first().click()
    const clearClipboard = page.getByTestId('clear-clipboard')
    // named, so it is clear which copy is being thrown away
    await expect(clearClipboard).toContainText('Heading')
    await clearClipboard.click()
    await syncLV(page)

    await expect(bottomPaste).toBeHidden()
    await expect(page.getByTestId('clear-clipboard')).toHaveCount(0)
  })
})
