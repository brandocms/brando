import { test, expect } from '../../test-support/setupAuth'
import { syncLV, setEntryStatus } from '../../utils'

test('creates a simple page', async ({ page }) => {
  await page.goto('/admin')
  await page.getByRole('link', { name: 'Pages & Sections' }).click()
  await page.getByRole('link', { name: 'Create page' }).click()
  await syncLV(page)

  await setEntryStatus(page, 'published')
  await page.getByLabel('Title', { exact: true }).click()
  await page.getByLabel('Title', { exact: true }).fill('About')
  await page.getByLabel('URI').click()
  await page.getByLabel('URI').fill('about')

  // add heading block
  await page.getByRole('button', { name: 'Add block' }).click()
  await page.getByRole('button', { name: 'HEADERS' }).click()
  await page.getByRole('button', { name: 'Heading', exact: true }).click()
  await expect(page.locator('#block-field-blocks-module-picker')).not.toBeVisible()
  await expect(page.getByText('Module | Heading')).toBeVisible()
  await page.getByText('Text', { exact: true }).click()
  await page.getByText('Text', { exact: true }).fill('About Brando CMS')

  // add media block
  await page.getByRole('button', { name: 'Add block' }).nth(1).click()
  await page.getByRole('button', { name: 'MEDIA' }).click()
  await page.getByRole('button', { name: 'Single Asset', exact: true }).click()
  await expect(page.locator('#block-field-blocks-module-picker')).not.toBeVisible()
  await expect(page.getByText('Module | Single asset')).toBeVisible()

  // ensure that we can edit the module's var and interact with it afterwards
  await page.getByRole('textbox', { name: 'String label' }).click()
  await page.getByRole('textbox', { name: 'String label' }).fill('New Value')

  await syncLV(page)

  await page.getByRole('button', { name: 'Video' }).click()

  // we can wait until we have [data-block-type="video"] in the DOM
  await page.waitForSelector('[data-block-type="video"]', { state: 'visible' })
  await page.locator('.video-block .media-field:visible').getByRole('button', { name: 'Select video', exact: true }).click()

  // Wait for the video picker drawer to be visible
  const videoPicker = page.locator('#video-picker')
  await expect(videoPicker).toBeVisible()

  // Click to show URL input section
  await videoPicker.getByRole('button', { name: 'Add from URL' }).click()

  // Fill the video URL
  const videoUrlInput = videoPicker.locator('input.text').first()
  await videoUrlInput.fill('https://vimeo.com/347119375')

  await syncLV(page)

  // Click Create video button
  await videoPicker.getByRole('button', { name: 'Create video' }).click()

  // Wait for the created video, not for "Analyzing video...": the E2E server
  // answers Vimeo's oEmbed itself (E2EFakeOEmbed), at once, so that message can
  // come and go before a check sees it. video_picker_url_test.exs covers it.
  const createdVideo = videoPicker.locator('.video-picker__video.selected')
  await expect(createdVideo).toHaveCount(1)
  await expect(createdVideo.locator('.video-picker__title')).toHaveText('Fake oEmbed title')

  // Close the drawer
  await videoPicker.getByRole('button', { name: 'Close' }).click()
  await page.waitForSelector('#video-picker', { state: 'hidden' })

  // The video block now holds the video
  await expect(page.locator('.video-block')).toContainText('Vimeo: 347119375 — Fake oEmbed title')

  // add text block
  await page.getByRole('button', { name: 'Add block' }).nth(2).click()
  await page.getByRole('button', { name: 'general' }).click()
  await page.getByRole('button', { name: 'Example module', exact: true }).click()
  await expect(page.locator('#block-field-blocks-module-picker')).not.toBeVisible()
  await expect(page.getByText('Module | Example module')).toBeVisible()
  const exampleBlock = page.locator('.entry-block').nth(2)
  await exampleBlock.locator('textarea').filter({ hasText: 'Heading' }).fill('Another heading')

  const editor = exampleBlock.locator('.tiptap-wrapper .tiptap')
  await editor.click()
  await page.keyboard.down('ControlOrMeta')
  await page.keyboard.press('A')
  await page.keyboard.up('ControlOrMeta')
  await page.keyboard.press('Backspace')

  // Type new content
  await page.keyboard.type('Hello from Playwright!')

  const editorContent = await editor.innerText()
  expect(editorContent).toBe('Hello from Playwright!')

  // Blur the editor to trigger TipTap sync with hidden input
  await page.waitForTimeout(100)
  await editor.evaluate(el => el.blur())
  await page.waitForTimeout(200)

  await syncLV(page)
  await page.getByTestId('submit').click()
  await expect(page).toHaveURL('/admin/pages')
  await syncLV(page)
  await expect(page.getByRole('link', { name: 'About', exact: true })).toBeVisible()
  await expect(page.getByRole('link', { name: '/about' })).toBeVisible()

  // take a look at the frontend
  await page.goto('/about')
  await expect(page.getByRole('heading', { name: 'About Brando CMS' })).toBeVisible()

  await expect(page.getByRole('heading', { name: 'Another heading' })).toBeVisible()

  await expect(page.getByText('Hello from Playwright!')).toBeVisible()
})

// Duplicating to another language: listing_copy_to_language_test.exs. Meta
// overrides on the public page: e2e/test/unit/page_meta_test.exs; a pick in
// the meta image field: meta_image_pick_test.exs.
