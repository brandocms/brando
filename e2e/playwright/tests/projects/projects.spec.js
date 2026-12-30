import { test, expect } from '../../test-support/setupAuth'
import { seededMedia } from '../../test-support/seededMedia'
import { syncLV, dragAndDrop, fillSlugSource, keepDuplicateUploads, setEntryStatus } from '../../utils'

async function factory(page, schema, attributes) {
  const response = await page.request.post('/__e2e/db/factory', { data: { schema, attributes, creator_id: 1, fields: ['id'] } })
  expect(response.ok(), await response.text()).toBeTruthy()
  return response.json()
}

test('image and video settings stay with their gallery item across resets, cancel and save', async ({ page }) => {
  expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
  const client = await factory(page, 'E2eProject.Projects.Client', { name: 'Gallery', slug: 'gallery', status: 'published', language: 'en' })
  const schema = 'E2eProject.Projects.Project'
  const project = await factory(page, schema, {
    title: 'Gallery', slug: 'gallery', client_id: client.id, introduction: '<p>Intro</p>', status: 'published', language: 'en',
  })
  const target = `gallery:${schema}:project_gallery`
  await seededMedia(page, 'gallery', target, ['image.jpg'], { schema, id: project.id })
  const video = await factory(page, 'Brando.Videos.Video', {
    title: 'Film', type: 'bunny', status: 'ready', config_target: target, autoplay: true,
  })
  const url = `/admin/projects/projects/update/${project.id}`
  await page.goto(url)
  await syncLV(page)
  const gallery = page.locator('.gallery-input')
  await gallery.getByRole('button', { name: 'Velg videoer' }).click()
  const picker = page.locator('#video-picker')
  await picker.locator(`.video-picker__video[data-id="${video.id}"]`).click()
  await expect(gallery.locator('.gallery-object')).toHaveCount(2)
  await picker.getByRole('button', { name: 'Lukk', exact: true }).click()
  await expect(picker).toBeHidden()

  const form = gallery.locator('form.gallery-object-config')
  const open = async index => {
    await gallery.locator('.gallery-object').nth(index).getByRole('button', { name: 'Konfigurer' }).click()
    await expect(form).toBeVisible()
  }
  const close = async name => {
    await form.getByRole('button', { name, exact: true }).click()
    await expect(form).toHaveCount(0)
  }
  const caption = form.locator('.ProseMirror')
  const alt = form.getByRole('textbox', { name: 'Alternativ tekst' })
  await open(0)
  await expect(form).toHaveAttribute('id', /-image-config-id-\d+-form$/)
  await caption.pressSequentially('Bilde')
  await alt.fill('Utsikt')
  await close('Lagre')
  await open(0)
  await expect(caption).toHaveText('Bilde')
  await form.locator('.tiptap-wrapper').getByRole('button', { name: 'Tilbakestill til standard' }).click()
  await expect(caption).toHaveText('')
  await close('Lagre')

  const title = form.getByRole('textbox', { name: 'Tittel' })
  const quality = form.getByRole('combobox', { name: 'Kvalitet' })
  const autoplay = form.getByRole('switch', { name: 'Spill av automatisk' })
  await open(1)
  await expect(form).toHaveAttribute('id', /-video-config-new-[\w-]+-form$/)
  await expect(autoplay).toBeChecked()
  await title.fill('Opptak')
  await caption.pressSequentially('Kveld')
  await quality.selectOption('hls')
  await syncLV(page)
  await autoplay.click()
  await expect(autoplay).not.toBeChecked()
  await expect(title).toHaveValue('Opptak')
  await expect(caption).toHaveText('Kveld')
  await expect(quality).toHaveValue('hls')
  await close('Lagre')
  await open(1)
  await form.getByRole('button', { name: 'Tilbakestill alle til standard' }).click()
  await expect(autoplay).toBeChecked()
  await close('Avbryt')

  await page.getByTestId('submit').click()
  await expect(page).toHaveURL('/admin/projects/projects')
  await page.goto(url)
  await syncLV(page)
  await open(1)
  await expect(autoplay).not.toBeChecked()
  await expect(title).toHaveValue('Opptak')
  await expect(caption).toHaveText('Kveld')
  await expect(quality).toHaveValue('hls')
  await close('Avbryt')
  await open(0)
  await expect(caption).toHaveText('')
  await expect(alt).toHaveValue('Utsikt')
})

test('creates project', async ({ page }, testInfo) => {
  test.setTimeout(120000)

  await factory(page, 'E2eProject.Projects.Client', { name: 'Microsoft', slug: 'microsoft', status: 'published', language: 'en' })
  for (const title of ['Design', 'Strategy']) {
    await factory(page, 'E2eProject.Projects.Category', { title, slug: title.toLowerCase(), status: 'published', language: 'en' })
  }

  await page.goto('/admin')
  await page.locator('#nav-sections').getByRole('link', { name: 'Projects' }).click()
  await expect(page).toHaveURL(/\/projects\/projects/)
  await syncLV(page)
  await page.getByRole('link', { name: 'Create new' }).click()
  await syncLV(page)

  await setEntryStatus(page, 'published')
  const titleField = page.getByRole('textbox', { name: 'Title' })
  await fillSlugSource(titleField, 'Microsoft')
  await syncLV(page)
  // Wait for slug field to be populated
  await expect(page.locator('input[name="project[slug]"]')).toHaveValue(/microsoft/, { timeout: 10000 })
  await setEntryStatus(page, 'published')
  await page.locator('#project_full_case-field-base div').click()

  // Use pressSequentially instead of fill() for TipTap contenteditable elements
  // fill() doesn't reliably trigger TipTap's input handlers
  const editor = page.locator('.tiptap-wrapper [contenteditable="true"]').first()

  await expect(editor).toBeVisible()
  await expect(editor).toBeEnabled()
  await editor.click() // Focus the editor
  await editor.pressSequentially('Hello from Playwright!', { delay: 10 })

  // Blurring syncs TipTap with its hidden input
  await editor.evaluate(el => el.blur())
  await expect(editor).toHaveText('Hello from Playwright!')
  await expect(page.locator('input[name="project[introduction]"]')).toHaveValue('<p>Hello from Playwright!</p>')

  await syncLV(page)

  await page
    .locator('#project_project_categories-field-base')
    .getByRole('button', { name: 'Select' })
    .click()
  await page.getByRole('checkbox', { name: 'Design', exact: true }).click()
  await page.getByRole('checkbox', { name: 'Strategy', exact: true }).click()
  await page.getByRole('button', { name: 'OK' }).click()
  await page
    .locator('#project_client_id-field-base')
    .getByRole('button', { name: 'Select' })
    .click()
  await page.getByRole('button', { name: 'Microsoft' }).click()

  // Upload and replace the listing image in its field, leaving both assets
  // available for the compatible-library selection checks below.
  const listingImage = page.locator('#project_listing_image-media')
  await listingImage.locator('input[type="file"]').setInputFiles('./fixtures/image.jpg')
  await expect(listingImage.locator('img')).toBeVisible({ timeout: 30000 })
  const firstImageId = await listingImage.getAttribute('data-asset-id')
  await listingImage.locator('input[type="file"]').setInputFiles('./fixtures/image2.jpg')
  await expect(listingImage).not.toHaveAttribute('data-asset-id', firstImageId, { timeout: 30000 })
  await expect(listingImage.locator('img')).toBeVisible({ timeout: 30000 })
  const secondImageId = await listingImage.getAttribute('data-asset-id')

  const gallery = page.locator('.gallery-input')
  for (const width of [1440, 390]) {
    await page.setViewportSize({ width, height: 1000 })
    await gallery.evaluate(el => el.scrollIntoView({ block: 'center', behavior: 'instant' }))
    await gallery.screenshot({ path: testInfo.outputPath(`project-gallery-empty-${width}.png`) })
  }
  await page.setViewportSize({ width: 1440, height: 1000 })
  const galleryFileChooser = page.waitForEvent('filechooser')
  await page.locator('.gallery-input').getByRole('button', { name: 'Upload', exact: true }).click()
  await (await galleryFileChooser).setFiles(['./fixtures/image2.jpg', './fixtures/image.jpg'])

  // Wait for progress bars to complete (image uploads can take a while)
  await expect(page.locator('progress')).toHaveCount(0, { timeout: 15000 })

  // Wait for both gallery images to be visible
  const firstGalleryObjectImg = page
    .locator('[id$="-sortable-gallery-objects"] .gallery-object img')
    .first()
  const secondGalleryObjectImg = page
    .locator('[id$="-sortable-gallery-objects"] .gallery-object img')
    .nth(1)

  await expect(firstGalleryObjectImg).toBeVisible()
  await expect(secondGalleryObjectImg).toBeVisible()

  // Both gallery files were just uploaded to the listing image as well; keep
  // the new copies rather than the library's, so the gallery images are its own.
  await keepDuplicateUploads(page)
  for (const width of [1440, 390]) {
    await page.setViewportSize({ width, height: 1000 })
    await gallery.evaluate(el => el.scrollIntoView({ block: 'center', behavior: 'instant' }))
    await gallery.screenshot({ path: testInfo.outputPath(`project-gallery-filled-${width}.png`) })
  }
  await page.setViewportSize({ width: 1440, height: 1000 })

  await syncLV(page)

  const firstGalleryObjectImgSrc = await firstGalleryObjectImg.getAttribute('src')
  const secondGalleryObjectImgSrc = await secondGalleryObjectImg.getAttribute('src')

  // Just verify both images are visible and have different sources
  // (exact filenames can vary due to collision handling)
  expect(firstGalleryObjectImgSrc).toBeTruthy()
  expect(secondGalleryObjectImgSrc).toBeTruthy()
  expect(firstGalleryObjectImgSrc).not.toBe(secondGalleryObjectImgSrc)

  // Select video for gallery
  await page.getByRole('button', { name: 'Select videos' }).click()
  await syncLV(page)

  const videoPicker = page.locator('#video-picker')
  await expect(videoPicker).toBeVisible()

  // This gallery has its own video config target, so its library starts empty.
  // Create a compatible direct video in that context; creation selects it and
  // adds it to the gallery through the same picker event contract.
  await videoPicker.getByRole('button', { name: 'Add from URL' }).click()
  await videoPicker
    .getByPlaceholder('Paste YouTube, Vimeo or direct video URL')
    .fill('https://example.com/project-gallery-video.mp4')
  await videoPicker.getByRole('button', { name: 'Create video' }).click()
  await syncLV(page)

  // Close the video picker drawer
  await videoPicker.getByRole('button', { name: 'Close' }).click()
  await page.waitForSelector('#video-picker', { state: 'hidden' })

  // Verify video appears in gallery grid (2 images + 1 video)
  const galleryObjects = page.locator('[id$="-sortable-gallery-objects"] .gallery-object')
  await expect(galleryObjects).toHaveCount(3)

  const firstGalleryObjectHandle = page
    .locator('[id$="-sortable-gallery-objects"] .gallery-object')
    .first()

  const boundingBox = await firstGalleryObjectHandle.boundingBox()
  await dragAndDrop(page, firstGalleryObjectHandle, firstGalleryObjectHandle, {
    x: boundingBox.x + 250,
    y: boundingBox.y + 50,
  })
  await syncLV(page)

  await page.getByRole('button', { name: 'Add block' }).click()
  await page.getByRole('button', { name: 'HEADERS' }).click()
  await page.getByRole('button', { name: 'Heading', exact: true }).click()

  await syncLV(page)

  await page.getByTestId('submit').click()
  await expect(page).toHaveURL('/admin/projects/projects')
  await expect(page.locator('.content-list .list-row').nth(0)).toContainText('Microsoft')

  // Reopen the project — the gallery objects (2 images + 1 video) must have
  // PERSISTED through the save, not just rendered in the editor.
  await page
    .locator('.content-list .list-row')
    .nth(0)
    .getByRole('link', { name: 'Microsoft' })
    .click()
  await syncLV(page)
  await expect(page.locator('[id$="-sortable-gallery-objects"] .gallery-object')).toHaveCount(3, {
    timeout: 20000,
  })

  // The listing image must also have persisted (image entry_field delivery).
  await expect(listingImage).toHaveAttribute('data-asset-id', secondImageId, { timeout: 20000 })

  // The picker selection follows the current unsaved drawer preview. It must
  // not fall back to whichever image was persisted when the drawer opened.
  await listingImage.getByRole('button', { name: 'Configure', exact: true }).click()
  const imageDrawer = page.locator('#image-drawer')
  await imageDrawer.getByRole('button', { name: 'Replace', exact: true }).click()
  await imageDrawer.getByRole('button', { name: 'Select image', exact: true }).click()
  await syncLV(page)

  const imagePicker = page.locator('#image-picker')
  await expect(imagePicker).toBeVisible()
  const initiallySelectedImage = imagePicker.locator('.image-picker__image.selected')
  await expect(initiallySelectedImage).toHaveCount(1)
  const initiallySelectedId = await initiallySelectedImage.getAttribute('data-id')

  const replacementImages = imagePicker.locator('.image-picker__image:not(.selected)')
  await expect(replacementImages.first()).toBeVisible()
  const replacementId = await replacementImages.first().getAttribute('data-id')
  await replacementImages.first().click()
  await page.waitForSelector('#image-picker', { state: 'hidden' })
  await expect(imageDrawer.locator('img')).toBeVisible()

  await imageDrawer.getByRole('button', { name: 'Replace', exact: true }).click()
  await imageDrawer.getByRole('button', { name: 'Select image', exact: true }).click()
  await syncLV(page)

  await expect(imagePicker.locator(`.image-picker__image[data-id="${replacementId}"]`)).toHaveClass(
    /selected/
  )
  await expect(
    imagePicker.locator(`.image-picker__image[data-id="${initiallySelectedId}"]`)
  ).not.toHaveClass(/selected/)

  await imagePicker.getByRole('button', { name: 'Close' }).click()
  await page.waitForSelector('#image-picker', { state: 'hidden' })
  await imageDrawer.getByRole('button', { name: 'Done', exact: true }).click()
  await page.waitForSelector('#image-drawer', { state: 'hidden' })
  await syncLV(page)

  // The gallery's shared input accepts a local video as well as images.
  await page
    .locator('.gallery-input input[type="file"]')
    .setInputFiles('./fixtures/video.mp4')
  await syncLV(page)
  await expect(page.locator('[id$="-sortable-gallery-objects"] .gallery-object')).toHaveCount(4, {
    timeout: 20000,
  })

  // Upload a local video directly to the cover field.
  const coverVideo = page.locator('#project_cover_video-media')
  await coverVideo.locator('input[type="file"]').setInputFiles('./fixtures/video.mp4')
  await expect(coverVideo).toHaveAttribute('data-asset-id', /\d+/, { timeout: 20000 })
  const videoId = await coverVideo.getAttribute('data-asset-id')

  // Upload the cover file through the same field intake.
  const coverFile = page.locator('#project_cover_file-media')
  await coverFile.locator('input[type="file"]').setInputFiles('./fixtures/test.pdf')
  await expect(coverFile).toHaveAttribute('data-asset-id', /\d+/, { timeout: 20000 })
  const fileId = await coverFile.getAttribute('data-asset-id')

  // Save + reopen — EVERY entry-field asset must persist together: file,
  // video, listing image and the 4 gallery objects, the uploaded gallery
  // video as a video_id gallery object.
  await page.getByTestId('submit').click()
  await expect(page).toHaveURL('/admin/projects/projects')
  await syncLV(page)
  await page
    .locator('.content-list .list-row')
    .nth(0)
    .getByRole('link', { name: 'Microsoft' })
    .click()
  await syncLV(page)
  await expect(coverFile).toHaveAttribute('data-asset-id', fileId, { timeout: 20000 })
  await expect(coverVideo).toHaveAttribute('data-asset-id', videoId)
  await expect(listingImage).toHaveAttribute('data-asset-id', replacementId)
  await expect(page.locator('[id$="-sortable-gallery-objects"] .gallery-object')).toHaveCount(4, {
    timeout: 20000,
  })
})
