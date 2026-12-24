import { test, expect } from '../../test-support/setupAuth'
import { syncLV, toggleLivePreview, getPreviewFrame, waitForPreviewReady } from '../../utils'

test('the preview follows the content language and matches the published newsletter', async ({ page }) => {
  const response = await page.request.post('/e2e/setup_fixtures/module-translations')
  expect(response.ok(), await response.text()).toBeTruthy()

  async function published(path, heading, email) {
    await page.goto(path)
    const section = page.locator('section.newsletter')
    await expect(section.getByRole('heading')).toHaveText(heading)
    await expect(section.getByRole('textbox', { name: email })).toHaveAttribute('placeholder', email)
    return section.innerHTML()
  }

  const english = await published('/newsletter', 'Subscribe to Field Notes', 'Your email')
  const norwegian = await published('/no/nyhetsbrev', 'Abonner på Field Notes', 'Din e-post')

  await page.goto('/admin/pages')
  await syncLV(page)
  await page.getByRole('link', { name: 'Field Notes', exact: true }).click()
  await syncLV(page)
  const inline = page.locator('.block-liquex-preview section.newsletter')
  await expect(inline.getByRole('heading')).toHaveText('Subscribe to Field Notes')
  await toggleLivePreview(page)
  await waitForPreviewReady(page)

  const section = getPreviewFrame(page).locator('section.newsletter')
  await expect.poll(() => section.innerHTML()).toBe(english)
  await page.locator('#page_language-field-wrapper .button-edit').click()
  await page.locator('.modal:visible .options-option[value="no"]').click()
  await expect.poll(() => section.innerHTML()).toBe(norwegian)
  await expect(inline.getByRole('heading')).toHaveText('Abonner på Field Notes')
  await expect(inline.locator('input')).toHaveAttribute('placeholder', 'Din e-post')

  await page.getByLabel('Title', { exact: true }).fill('Stories')
  await expect(inline.getByRole('heading')).toHaveText('Abonner på Stories')
  await expect(section.getByRole('heading')).toHaveText('Abonner på Stories')
})

test('editing a translated child keeps its position in the open preview', async ({ page }) => {
  const response = await page.request.post('/e2e/setup_fixtures/translated-team')
  expect(response.ok(), await response.text()).toBeTruthy()
  await page.goto('/admin/pages')
  await syncLV(page)
  await page.getByRole('link', { name: 'Contributors', exact: true }).click()
  await syncLV(page)
  await toggleLivePreview(page)
  await waitForPreviewReady(page)

  // Hold this frame. A crash and form recovery can put the edit in a new one.
  const frame = page.frame({ url: /\/__livepreview\?/ })
  const headings = frame.locator('[b-tpl="team-section"] h3')
  await expect(headings).toHaveText(['Grace, 1 of 2', 'Alan, 2 of 2'])
  await page.locator('.block-children .block-vars').getByLabel('Name', { exact: true }).last().fill('Ada')
  await expect(headings).toHaveText(['Grace, 1 of 2', 'Ada, 2 of 2'])
})
