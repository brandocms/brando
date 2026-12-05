import { test, expect } from '../../test-support/setupAuth'
import {
  syncLV,
  toggleLivePreview,
  getPreviewFrame,
  waitForPreviewReady
} from '../../utils'

// Live preview coverage for MULTI modules and their children, which render
// through the annotated `[+:C<uid>]` content slot rather than as their own
// root blocks. Saved children, a multi in a container and an entry module
// flagged multi are in block_preview_renders_test.exs; here, a child
// inserted while the iframe shows the page.
test.describe('Live Preview with multi modules', () => {
  test.setTimeout(60000)

  const createPage = async (page, title, uri) => {
    await page.goto('/admin/pages/create')
    await syncLV(page)
    await page.getByLabel('Title', { exact: true }).fill(title)
    await page.getByLabel('URI').fill(uri)
  }

  const addTeamSection = async page => {
    await page.getByRole('button', { name: 'Add block' }).last().click()
    await page.getByRole('button', { name: 'COPY PASTE TEST' }).click()
    await page.getByRole('button', { name: 'Team Section' }).click()
  }

  const addChild = async (page, multiBlock, name) => {
    await multiBlock.locator('.block-plus').last().click()
    await page.getByRole('button', { name: 'COPY PASTE TEST' }).click()
    await page.getByRole('button', { name: new RegExp(`^${name}\\b`) }).click()
  }

  test('inserting a child while the preview is open renders it', async ({ page }) => {
    await createPage(page, 'Multi Preview Insert', 'multi-preview-insert')

    await toggleLivePreview(page)
    await waitForPreviewReady(page)
    const frame = getPreviewFrame(page)

    await addTeamSection(page)
    await syncLV(page)
    await expect(frame.locator('section[b-tpl="team-section"]')).toBeAttached({ timeout: 15000 })

    const multiBlock = page.locator('[data-module-multi="true"]').first()
    await addChild(page, multiBlock, 'Team Member')
    await syncLV(page)
    await expect(frame.locator('div[b-tpl="team-member"]')).toBeAttached({ timeout: 15000 })

    const memberBlock = multiBlock.locator('.block-children [data-uid]').first()
    await memberBlock.locator('.block-vars').getByLabel('Name').fill('Ada Lovelace')
    await syncLV(page)
    await expect(frame.locator('div[b-tpl="team-member"] h3')).toHaveText('Ada Lovelace', {
      timeout: 15000
    })
  })
})
