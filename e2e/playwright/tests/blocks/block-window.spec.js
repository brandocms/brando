import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// A long entry has its first blocks on the page when it opens, and the others as
// the editor gets near them (`BlockField.Window`, the BlockWindow hook). What
// the server draws for a request, and what is saved, is in block_window_test.exs.
test.describe('A long entry', () => {
  test.setTimeout(120000)
  test.use({ viewport: { width: 1440, height: 800 } })

  // Blocks, and the drawer of the footnote in one
  const drawn = page => page.locator('[phx-hook="Brando.Block"]:not(.ref_block), [data-block-slot]')
  const placeholders = page => page.locator('[data-block-placeholder]')
  const roots = page => page.locator('#block-field-blocks > .entry-block')
  // By the number in its description
  const block = (page, n) => page.locator('.entry-block, [data-parent_uid]').filter({
    has: page.locator('.description').getByText(`Nr. ${n}`, { exact: true }),
  }).last()

  const post = async (page, path) => expect((await page.request.post(path)).ok()).toBeTruthy()

  const open = async (page, fixture = 'long-entry') => {
    await post(page, `/e2e/setup_fixtures/${fixture}`)
    await page.goto('/admin/pages/update/1')
    await syncLV(page)
  }

  const heading = (page, n) => block(page, n).locator('.header-block textarea')

  test('opens with its first blocks, and brings the others on the way down', async ({ page }) => {
    await open(page)
    await expect(roots(page)).toHaveCount(41)
    await expect(drawn(page)).toHaveCount(20)
    await expect(block(page, 27).locator('[data-block-placeholder]')).toHaveText(/Styled Header/)

    await heading(page, 1).fill('Changed first')
    for (let n = 5; n < 40; n += 5) await block(page, n).scrollIntoViewIfNeeded()
    await expect(heading(page, 35)).toHaveValue('Heading 35')
    await block(page, 40).scrollIntoViewIfNeeded()
    await expect(placeholders(page)).toHaveCount(0)
    await expect(heading(page, 1)).toHaveValue('Changed first')
  })
})
