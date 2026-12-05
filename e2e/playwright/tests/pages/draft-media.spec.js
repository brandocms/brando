import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

const mediaState = async (page, schema, id = 'new') => {
  const response = await page.request.post('/e2e/drafts/media-state', { data: { schema, entry_id: String(id) } })
  expect(response.ok()).toBeTruthy()
  return response.json()
}

const waitForCopy = async (page, schema, id, predicate) => {
  await expect.poll(async () => (await mediaState(page, schema, id)).drafts.some(predicate), { timeout: 30000 }).toBe(true)
  await expect(page.getByTestId('draft-status')).toContainText('Recovery copy saved at')
}

const createPage = async (page, title) => {
  await page.goto('/admin/pages/create')
  await syncLV(page)
  await page.getByLabel('Title', { exact: true }).fill(title)
  await page.getByLabel('URI').fill(title.toLowerCase().replaceAll(' ', '-'))
}

const addBlock = async (page, name, category = '05 LIVE PREVIEW TEST') => {
  await page.getByRole('button', { name: 'Add block' }).last().click()
  await page.getByRole('button', { name: category }).click()
  await page.getByRole('button', { name, exact: true }).click()
  await syncLV(page)
}

const savePage = async (page, title) => {
  await page.getByTestId('submit').click()
  await expect(page).toHaveURL(/\/admin\/pages$/, { timeout: 30000 })
  await page.getByRole('link', { name: `${title}`, exact: true }).click()
  await syncLV(page)
  return new URL(page.url()).pathname.split('/').at(-1)
}

test.describe('Media in entry recovery copies', () => {
  test.setTimeout(180000)
  test.beforeEach(async ({ page }) => { page.setDefaultTimeout(15000) })

  test('idle forms send no captures, edits reuse one row, and Save leaves only a closed marker', async ({ page }) => {
    const captures = []
    page.on('websocket', socket => socket.on('framesent', ({ payload }) => {
      const frame = JSON.parse(String(payload))
      if (frame[4]?.event === 'draft_capture') captures.push(frame[4].value)
    }))
    // Time flows as usual; each window below jumps the page's clock past the
    // removed 15-second polling interval, firing every timer due in it.
    await page.clock.install()
    await page.goto('/admin/pages/create')
    await syncLV(page)
    await expect(page.getByTestId('draft-status')).toHaveText('No unsaved changes in this editor')
    await page.clock.runFor(16000)
    await syncLV(page)
    expect(captures).toHaveLength(0)
    expect((await mediaState(page, 'page')).storage).toHaveLength(0)

    await page.locator('#page_title').fill('One working copy')
    await page.getByLabel('URI').fill('one-working-copy')
    await waitForCopy(page, 'page', 'new', copy => copy.main.title === 'One working copy')
    const [first] = (await mediaState(page, 'page')).storage
    for (const title of ['Revised working copy', 'Finished working copy']) {
      await page.locator('#page_title').fill(title)
      await waitForCopy(page, 'page', 'new', copy => copy.main.title === title)
      const state = await mediaState(page, 'page')
      expect(state.storage).toHaveLength(1)
      expect(state.storage[0].id).toBe(first.id)
    }
    const captureCount = captures.length
    await page.clock.runFor(16000)
    await syncLV(page)
    expect(captures).toHaveLength(captureCount)

    const id = await savePage(page, 'Finished working copy')
    const saved = await mediaState(page, 'page', id)
    expect(saved.drafts).toHaveLength(0)
    expect(saved.storage).toEqual([expect.objectContaining({ id: first.id, empty: true, resolved: true })])
    await page.reload()
    await expect(page.locator('#page_title')).toHaveValue('Finished working copy')
    await expect(page.getByTestId('draft-notice')).toHaveCount(0)
  })

  test('opening legacy content resolves no-op copies and does not create another copy on capture or reload', async ({ page }) => {
    const title = 'Unchanged legacy gallery'
    await createPage(page, title)
    await addBlock(page, 'Gallery with Controls')
    const gallery = page.locator('.gallery-block')
    await gallery.locator('.file-input').setInputFiles(['./fixtures/image.jpg'])
    await expect(gallery.locator('.gallery-object')).toHaveCount(1, { timeout: 30000 })
    const id = await savePage(page, title)
    expect((await page.request.post('/e2e/drafts/legacy-copies', { data: { entry_id: id } })).ok()).toBeTruthy()
    expect((await mediaState(page, 'page', id)).drafts).toHaveLength(14)

    for (let session = 0; session < 2; session++) {
      await page.reload()
      await syncLV(page)
      await expect(page.getByTestId('draft-status')).toHaveText('No unsaved changes in this editor', { timeout: 25000 })
      await expect(page.getByTestId('draft-notice')).toHaveCount(0)
      await expect(page.getByRole('button', { name: /^Recovery copies/ })).toHaveCount(0)
      expect((await mediaState(page, 'page', id)).drafts).toHaveLength(0)
    }

    // A real edit must still be offered after retiring the unchanged originals.
    // The browser's capture of an entry's own media field: an upload to the
    // meta image goes into the copy (the rest of the media rules are in
    // draft_media_recovery_test.exs).
    await page.locator('button.form-tool-meta').click()
    const metaImage = page.locator('#page_meta_image-media')
    await metaImage.locator('input[type="file"]').setInputFiles('./fixtures/image2.jpg')
    await expect(metaImage).toHaveAttribute('data-asset-id', /\d+/, { timeout: 30000 })
    const metaImageId = Number(await metaImage.getAttribute('data-asset-id'))
    await page.keyboard.press('Escape')
    await page.locator('#page_title').fill('An actual unsaved edit')
    await waitForCopy(page, 'page', id, copy => copy.main.title === 'An actual unsaved edit' && Number(copy.main.meta_image_id) === metaImageId)
    await page.reload()
    await page.getByRole('button', { name: 'Review recovery copy', exact: true }).click()
    await expect(page.locator('.draft-copy-table tbody tr')).toHaveCount(1)
    await page.getByRole('button', { name: 'Restore recovery copy', exact: true }).click()
    await expect(page.locator('#page_title')).toHaveValue('An actual unsaved edit')
    await page.locator('button.form-tool-meta').click()
    await expect(metaImage).toHaveAttribute('data-asset-id', String(metaImageId))
    await page.keyboard.press('Escape')
    await expect(gallery.locator('.gallery-object')).toHaveCount(1)
    await savePage(page, 'An actual unsaved edit')
    await expect(page.getByTestId('draft-notice')).toHaveCount(0)
    expect((await mediaState(page, 'page', id)).entry.meta_image_id).toBe(metaImageId)
    await page.reload()
    await expect(page.locator('#page_title')).toHaveValue('An actual unsaved edit')
    await expect(page.getByTestId('draft-status')).toHaveText('No unsaved changes in this editor', { timeout: 25000 })
    expect((await mediaState(page, 'page', id)).drafts).toHaveLength(0)
  })


})
