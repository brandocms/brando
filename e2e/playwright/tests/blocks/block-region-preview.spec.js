import { test, expect } from '../../test-support/setupAuth'
import { serverLatency } from '../../test-support/latency'
import { blockLocks } from '../../test-support/blockLocks'
import { clickPreviewContent, syncLV, toggleLivePreview, getPreviewFrame, waitForPreviewReady, setPreviewDevice } from '../../utils'

async function createRegions(page) {
  const name = 'Region preview heex'
  const ref = name => ({
    name, description: name, uid: `preview-heex-${name}`,
    data: { type: 'blocks', data: { module_set: 'Footnotes' } },
  })
  const response = await page.request.post('/__e2e/db/factory', {
    data: {
      schema: 'Brando.Content.Module', creator_id: 1, fields: ['id'],
      attributes: {
        name: { en: name, no: name }, namespace: { en: '09 NOTES & REGIONS', no: '09 NOTES & REGIONS' },
        help_text: { en: 'Preview fixture' }, class: 'region-preview', type: 'heex',
        // Keep the first paragraph clear of the site's fixed mobile header.
        code: '<article class="region-preview" style="padding-top:80px"><aside><.ref block={@block} ref={:sidebar} /></aside><section><.ref block={@block} ref={:related} /></section></article>',
        refs: [ref('sidebar'), ref('related')], vars: [], multi: false, datasource: false,
      },
    },
  })
  expect(response.ok(), await response.text()).toBeTruthy()
  await page.goto('/admin/pages/create')
  await syncLV(page)
  await page.getByLabel('Title', { exact: true }).fill(name)
  await page.getByLabel('URI', { exact: true }).fill('regions-heex-nested')
  await page.getByRole('button', { name: 'Add block', exact: true }).click()
  await page.getByRole('button', { name: 'Container', exact: true }).click()
  await syncLV(page)
  await page.locator('[data-block-type="container"] .block-plus').first().click()
  await page.getByRole('button', { name, exact: true }).click()
  await syncLV(page)

  const drawer = page.locator('.block-slot-drawer.visible')
  const setText = async (editor, text) => {
    await editor.click()
    await expect(editor).toBeFocused()
    await editor.press('ControlOrMeta+a')
    await editor.press('Backspace')
    await page.keyboard.insertText(text)
    await expect(editor).toHaveText(text)
  }
  const addText = async text => {
    const count = await drawer.locator('.tiptap').count()
    await drawer.getByRole('button', { name: 'Add block', exact: true }).last().click()
    await page.getByRole('button', { name: 'Note text', exact: true }).click()
    await expect(drawer.locator('.tiptap')).toHaveCount(count + 1)
    await setText(drawer.locator('.tiptap').last(), text)
    await syncLV(page)
  }
  await page.getByRole('button', { name: 'sidebar Edit blocks · Footnotes', exact: true }).click()
  await addText('First sidebar block')
  await addText('Second sidebar block')
  await drawer.getByRole('button', { name: 'Done', exact: true }).click()
  await page.getByRole('button', { name: 'related Edit blocks · Footnotes', exact: true }).click()
  await addText('Related block')
  await drawer.getByRole('button', { name: 'Done', exact: true }).click()

  return { drawer, setText }
}

// The Liquid variants and the HEEx one at the root are in
// block_preview_renders_test.exs; this one keeps the slot drawer and the
// iframe in the loop.
test('heex regions retain unsaved content after owner reactivation inside a container', async ({ page }) => {
  test.setTimeout(90000)
  const { drawer, setText } = await createRegions(page)

  // The region is mounted beside its owner. Both that module and its
  // enclosing container are closed when we select the second child.
  const ownerUid = await page.getByRole('button', {
    name: 'sidebar Edit blocks · Footnotes', exact: true,
  }).evaluate(button => button.closest('.block').dataset.blockUid)
  const owner = page.locator(`.block[data-block-uid="${ownerUid}"]`)
  const container = page.locator('.block[data-block-type="container"]')
  for (const block of [owner, container]) {
    await block.locator(':scope > form > .block-toolbar label.toggler').click()
    await syncLV(page)
    await expect(block.locator('..')).toHaveClass(/collapsed/)
  }

  await toggleLivePreview(page)
  await waitForPreviewReady(page)
  const frame = getPreviewFrame(page)
  await expect(frame.locator('.region-preview aside p')).toHaveText(['First sidebar block', 'Second sidebar block'])
  await expect(drawer).toHaveCount(0)
  await setPreviewDevice(page, 'mobile')
  await clickPreviewContent(frame.getByText('Second sidebar block'))
  await expect(drawer.locator('.tiptap').nth(1)).toBeFocused()
  await expect(drawer.locator('.tiptap').nth(1)).toHaveText('Second sidebar block')
  await expect(owner.locator('..')).not.toHaveClass(/collapsed/)
  await expect(container.locator('..')).not.toHaveClass(/collapsed/)
  await setText(drawer.locator('.tiptap').first(), 'Unsaved sidebar edit')
  await drawer.getByRole('button', { name: 'Done', exact: true }).click()
  await expect(frame.locator('.region-preview aside p')).toHaveText(['Unsaved sidebar edit', 'Second sidebar block'])

  // Disabling the owner hides its region buttons; keep addressing the
  // stable block UID when toggling it back on.
  const toggle = owner.locator('.switch.small.on-off .slider').first()
  await toggle.click()
  await expect(frame.locator('.region-preview')).toHaveCount(0)
  await toggle.click()
  await expect(frame.locator('.region-preview aside p')).toHaveText(['Unsaved sidebar edit', 'Second sidebar block'])
  await expect(frame.locator('.region-preview section p')).toHaveText(['Related block'])
  await expect(frame.locator('body')).not.toContainText('[$ slot:')
  await expect(frame.locator('body')).not.toContainText('[$ content $]')
})

test('a delayed region open yields to a newer field, unlink, scroll, outline block or selection', async ({ page }) => {
  const latency = await serverLatency(page)
  const { drawer } = await createRegions(page)
  await toggleLivePreview(page)
  await waitForPreviewReady(page)
  await setPreviewDevice(page, 'mobile')
  const frame = getPreviewFrame(page)
  const sidebar = page.getByRole('button', { name: 'sidebar Edit blocks · Footnotes', exact: true })
  const title = page.getByLabel('Title', { exact: true })
  const link = page.locator('.live-preview-link')
  const pending = page.locator('.block-region-entry.phx-click-loading, .block-slot-drawer.phx-hook-loading')
  const selectThen = async next => {
    latency.set(1200)
    await clickPreviewContent(frame.getByText('First sidebar block'))
    await expect(pending).toHaveCount(1)
    await expect(drawer).toHaveCount(0)
    await next.click()
    latency.set(0)
    await expect(pending).toHaveCount(0)
  }

  for (const next of [title, link]) {
    await selectThen(next)
    await expect(drawer).toHaveCount(0)
    await expect(next).toBeFocused()
  }
  await link.click()

  // Scrolling away gives it up. Nothing takes the focus or opens later.
  const scrollY = () => page.evaluate(() => window.scrollY)
  await selectThen({
    click: async () => {
      const before = await scrollY()
      await page.mouse.move(200, 400)
      await page.mouse.wheel(0, before > 0 ? -60 : 60)
      await expect.poll(scrollY).not.toBe(before)
    },
  })
  await expect(drawer).toHaveCount(0)
  await expect(page.locator('.block-slot-drawer :focus')).toHaveCount(0)

  const container = page.locator('.block[data-block-type="container"]')
  await page.getByRole('button', { name: 'Config', exact: true }).first().click()
  await page.getByRole('button', { name: 'Block outline' }).click()
  const row = page.locator(`#outline-${await container.getAttribute('data-block-uid')} > .outline-item-row`)
  // The outline fills with a reply of its own, which must not be held back.
  await expect(row).toBeVisible()
  await selectThen(row)
  await expect(drawer).toHaveCount(0)
  await expect.poll(() => container.evaluate(el => Math.round(el.parentElement.getBoundingClientRect().top))).toBe(50)
  await page.locator('[id^="block-field-"][id$="-outline"]').getByRole('button', { name: 'Close' }).click()

  for (const text of ['Second sidebar block', 'Related block']) {
    await selectThen(frame.getByText(text))
    await expect(drawer.locator('.tiptap', { hasText: text })).toBeFocused()
    await drawer.getByRole('button', { name: 'Done', exact: true }).click()
    await expect(drawer).toHaveCount(0)
  }

  await selectThen(sidebar)
  await expect(drawer.getByRole('button', { name: 'Done', exact: true })).toBeFocused()
})

// The drawer keeps a late answer from opening it by its lock, so what a visit asks is
// the one push that locks blocks (`BlockSlot`).
test('only a visit locks the blocks in a collection, not Escape', async ({ page }) => {
  test.setTimeout(90000)
  const { drawer } = await createRegions(page)
  await page.getByRole('button', { name: 'sidebar Edit blocks · Footnotes', exact: true }).click()
  await expect(drawer.getByRole('button', { name: 'Done', exact: true })).toBeFocused()
  const uid = await drawer.locator('.block[data-block-type="module"]').first().getAttribute('data-block-uid')

  const locks = await blockLocks(page)
  await page.keyboard.press('Escape')
  await expect(drawer).toHaveCount(0)
  expect(await locks()).toEqual({ sent: expect.arrayContaining(['close_block_slot']), around: [] })

  await page.locator('.brando-form').evaluate((el, uid) => {
    el.dispatchEvent(new CustomEvent('brando:visit-block', { detail: { uid } }))
  }, uid)
  await expect(drawer).toHaveCount(1)
  expect((await locks()).around).toEqual(['open_block_slot: block-slot-drawer'])
})

test('a link to a block in a region opens its drawer', async ({ page }) => {
  test.setTimeout(90000)
  const { drawer } = await createRegions(page)
  await page.getByTestId('split-dropdown-button').click()
  await page.getByRole('button', { name: /Save and continue editing/ }).click()
  await expect(page).toHaveURL(/\/update\//)
  await syncLV(page)

  const second = page.locator('.block-slot-drawer .base-block', { hasText: 'Second sidebar block' }).first()
  const uid = await second.getAttribute('data-block-uid')
  await page.goto(`${new URL(page.url()).pathname}?block=${uid}`)
  await expect(drawer.locator(`#base-block-${uid}`)).toHaveClass(/is-deep-linked/)
  await expect(drawer.locator(`#base-block-${uid}`)).toBeInViewport()
})
