import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

const mediaState = async (page, schema, id = 'new') => {
  const response = await page.request.post('/e2e/drafts/media-state', { data: { schema, entry_id: String(id) } })
  expect(response.ok()).toBeTruthy()
  return response.json()
}

// The value of the edit at `address` in a draft
const edited = (draft, ...address) => draft.edits.find(edit => edit.address.join() === address.join())?.value

const waitForCopy = async (page, schema, id, predicate) => {
  await expect.poll(async () => (await mediaState(page, schema, id)).drafts.some(predicate), { timeout: 30000 }).toBe(true)
  await expect(page.getByTestId('draft-status')).toContainText('Recovery copy saved at')
}

const restore = async page => {
  await page.reload()
  await page.getByRole('button', { name: 'Review recovery copy', exact: true }).click()
  await page.getByRole('button', { name: 'Restore recovery copy', exact: true }).click()
  await expect(page.getByTestId('draft-panel')).toHaveCount(0)
  await syncLV(page)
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

  test('an idle form sends nothing, edits reuse one copy, and a save leaves none', async ({ page }) => {
    const sent = []
    page.on('websocket', socket => socket.on('framesent', ({ payload }) => {
      const [, , topic, event, value] = JSON.parse(String(payload))
      if (topic.startsWith('lv:') && event === 'event') sent.push(value.event)
    }))
    // Time flows as usual; the windows below jump the page's clock, firing
    // every timer due in them.
    await page.clock.install()
    await page.goto('/admin/pages/create')
    await syncLV(page)
    await expect(page.getByTestId('draft-status')).toHaveText('No unsaved changes in this editor')
    sent.length = 0
    await page.clock.runFor(16000)
    await syncLV(page)
    expect(sent).toEqual([])
    expect((await mediaState(page, 'page')).drafts).toHaveLength(0)

    await page.locator('#page_title').fill('One working copy')
    await page.getByLabel('URI').fill('one-working-copy')
    await waitForCopy(page, 'page', 'new', draft => edited(draft, 'title')?.title === 'One working copy')
    const [first] = (await mediaState(page, 'page')).drafts
    for (const title of ['Revised working copy', 'Finished working copy']) {
      await page.locator('#page_title').fill(title)
      await waitForCopy(page, 'page', 'new', draft => edited(draft, 'title')?.title === title)
      expect((await mediaState(page, 'page')).drafts.map(({ id }) => id)).toEqual([first.id])
    }
    sent.length = 0
    await page.clock.runFor(16000)
    await syncLV(page)
    expect(sent).toEqual([])

    const id = await savePage(page, 'Finished working copy')
    const saved = await mediaState(page, 'page', id)
    expect(saved.drafts).toHaveLength(0)
    expect((await mediaState(page, 'page')).drafts).toHaveLength(0)
    await page.reload()
    await expect(page.locator('#page_title')).toHaveValue('Finished working copy')
    await expect(page.getByTestId('draft-notice')).toHaveCount(0)
  })

  test('opening an entry closes whole copies that hold nothing new, and a real edit is offered', async ({ page }) => {
    const title = 'Unchanged legacy gallery'
    await createPage(page, title)
    await addBlock(page, 'Gallery with Controls')
    const gallery = page.locator('.gallery-block')
    await gallery.locator('.file-input').setInputFiles(['./fixtures/image.jpg'])
    await expect(gallery.locator('.gallery-object')).toHaveCount(1, { timeout: 30000 })
    const id = await savePage(page, title)
    expect((await page.request.post('/e2e/drafts/legacy-copies', { data: { entry_id: id } })).ok()).toBeTruthy()
    expect((await mediaState(page, 'page', id)).copies).toBe(14)

    for (let session = 0; session < 2; session++) {
      await page.reload()
      await syncLV(page)
      await expect(page.getByTestId('draft-status')).toHaveText('No unsaved changes in this editor', { timeout: 25000 })
      await expect(page.getByTestId('draft-notice')).toHaveCount(0)
      await expect(page.getByRole('button', { name: /^Recovery copies/ })).toHaveCount(0)
      expect(await mediaState(page, 'page', id)).toMatchObject({ drafts: [], copies: 0 })
    }

    // A real edit must still be offered after retiring the unchanged originals.
    // An entry's own media field: an upload to the meta image goes into the copy, the Meta drawer shows it after the
    // restore, and it is saved from it (the rest of the media rules are in
    // draft_media_recovery_test.exs and meta_drawer_recovery_test.exs).
    const closeMetaDrawer = async () => {
      const drawer = page.locator('#page_form-meta-drawer')
      // The restored image is already in the DOM before the drawer takes focus.
      // Escape only reaches the drawer when focus is inside it.
      await expect(drawer.locator(':focus')).toBeVisible()
      await page.keyboard.press('Escape')
      await expect(drawer).toBeHidden()
    }
    await page.locator('button.form-tool-meta').click()
    const metaImage = page.locator('#page_meta_image-media')
    await metaImage.locator('input[type="file"]').setInputFiles('./fixtures/image2.jpg')
    await expect(metaImage).toHaveAttribute('data-asset-id', /\d+/, { timeout: 30000 })
    const metaImageId = Number(await metaImage.getAttribute('data-asset-id'))
    await closeMetaDrawer()
    await page.locator('#page_title').fill('An actual unsaved edit')
    await waitForCopy(page, 'page', id, draft =>
      edited(draft, 'title')?.title === 'An actual unsaved edit' && edited(draft, 'meta_image_id')?.meta_image_id === metaImageId)
    await page.reload()
    await page.getByRole('button', { name: 'Review recovery copy', exact: true }).click()
    await expect(page.locator('.draft-copy-table tbody tr')).toHaveCount(1)
    await page.getByRole('button', { name: 'Restore recovery copy', exact: true }).click()
    await expect(page.locator('#page_title')).toHaveValue('An actual unsaved edit')
    await expect(gallery.locator('.gallery-object')).toHaveCount(1)
    await syncLV(page)
    await page.locator('button.form-tool-meta').click()
    await expect(metaImage).toHaveAttribute('data-asset-id', String(metaImageId))
    await expect(metaImage.locator('input[name="page[meta_image_id]"]')).toHaveValue(String(metaImageId))
    await closeMetaDrawer()
    await savePage(page, 'An actual unsaved edit')
    await expect(page.getByTestId('draft-notice')).toHaveCount(0)
    expect((await mediaState(page, 'page', id)).entry.meta_image_id).toBe(metaImageId)
    await page.reload()
    await expect(page.locator('#page_title')).toHaveValue('An actual unsaved edit')
    await expect(page.getByTestId('draft-status')).toHaveText('No unsaved changes in this editor', { timeout: 25000 })
    expect((await mediaState(page, 'page', id)).drafts).toHaveLength(0)
  })

  // The image variable's upload is in page-vars-upload.spec.js
  test('entry-level file and video variables recover and persist', async ({ page }) => {
    const title = 'Recovered entry media variables'
    const types = ['file', 'video']
    await createPage(page, title)
    await page.getByRole('button', { name: 'Advanced', exact: true }).click()
    for (const [index, type] of types.entries()) {
      await page.getByRole('button', { name: 'Add entry', exact: true }).click()
      const entry = page.locator('.subform-entry').nth(index)
      await entry.locator('.variable-header').click()
      await entry.locator('.field-wrapper:has-text("Type") .button-edit').click()
      await entry.getByRole('button', { name: type[0].toUpperCase() + type.slice(1), exact: true }).click()
      await syncLV(page)
      await expect(entry.locator('input[name$="[type]"]')).toHaveValue(type)
      await entry.getByLabel('Key', { exact: true }).fill(`recovery_${type}`)
      await entry.getByLabel('Key', { exact: true }).blur()
      await syncLV(page)
      const field = entry.locator('.media-field[id$="-media"]')
      if (type === 'video') {
        await field.getByRole('button', { name: 'Select video', exact: true }).click()
        await page.locator('.video-picker__video', { hasText: 'Test Video' }).first().click()
        await expect(page.locator('#video-picker')).toBeHidden()
        await expect(field).toContainText('Test Video')
      } else {
        await field.locator('input[type="file"]').setInputFiles('./fixtures/test.pdf')
      }
      await expect(field).toHaveAttribute('data-asset-id', /\d+/, { timeout: 30000 })
    }
    await waitForCopy(page, 'page', 'new', draft => types.every(type =>
      draft.edits.some(({ address, value }) => address.includes('vars') && value?.[`${type}_id`])))
    const counts = (await mediaState(page, 'page')).counts
    await restore(page)
    await page.getByRole('button', { name: 'Advanced', exact: true }).click()
    for (const [index] of types.entries()) {
      const entry = page.locator('.subform-entry').nth(index)
      if (!(await entry.getByLabel('Key', { exact: true }).isVisible())) await entry.locator('.variable-header').click()
      await expect(entry.locator('.media-field[id$="-media"]')).toHaveAttribute('data-asset-id', /\d+/)
    }
    const id = await savePage(page, title)
    const state = await mediaState(page, 'page', id)
    for (const type of types) expect(state.entry.vars.find(variable => variable.key === `recovery_${type}`)[`${type}_id`]).toBeTruthy()
    expect(state.counts).toEqual(counts)
  })
})
