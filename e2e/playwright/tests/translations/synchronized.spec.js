import { test, expect } from '../../test-support/setupAuth'
import { caretTo, syncLV, routeLiveSocket, dropConnection, restoreConnection } from '../../utils'
import { quoteRows, editorOf, inputOf } from '../../test-support/richTextRows'

// A Norwegian source with an English translation (E2EFixtureController
// :synchronized_translation). The source added a block and changed the year,
// so the translation has a pending version.

const noOverflow = page =>
  page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth)

const saveSource = async (page, sourceId, changes) => {
  const response = await page.request.post('/e2e/synchronized-translation', { data: { source_id: String(sourceId), ...changes } })
  expect(response.ok()).toBeTruthy()
}

const saveAndContinue = async page => {
  await page.getByTestId('split-dropdown-button').click()
  await page.getByRole('button', { name: 'Save and continue editing' }).click()
}

test('a translation opens with its pending version, is reviewed and saved', async ({ page }, testInfo) => {
  const errors = []
  page.on('pageerror', error => errors.push(error.message))
  await page.setViewportSize({ width: 1440, height: 1000 })

  const response = await page.request.post('/e2e/synchronized-translation')
  expect(response.ok()).toBeTruthy()
  const { source_id: sourceId, target_id: targetId } = await response.json()

  await page.goto(`/admin/sync_test/articles/update/${targetId}`)
  await syncLV(page)

  const panel = page.locator('#translation-panel')
  await expect(panel).toBeVisible()
  await expect(panel.getByRole('link', { name: 'Open the source' })).toHaveAttribute('href', `/admin/sync_test/articles/update/${sourceId}`)
  await expect(panel.locator('.translation-group').filter({ hasText: 'Needs translation' })).toContainText('Sync text › Body')
  await expect(panel.locator('.translation-group').filter({ hasText: 'Updated from the source' })).toContainText('Year')
  await expect(panel.locator('input[name="translation_review[version_id]"]')).toHaveCount(1, { timeout: 10000 })

  // The pending year is in the form, and what follows the source is locked.
  await expect(page.locator('input[name="article[year]"]')).toHaveValue('2024')
  // A text input is read only and keeps its label; another control is
  // inert, and its label reads out its value and passes no click on.
  const year = page.locator('#article_year-field-wrapper')
  await expect(year).toHaveAttribute('data-source-locked', 'true', { timeout: 5000 })
  await expect(year.locator('input[name="article[year]"]')).toHaveAttribute('readonly', '')
  await expect(year.locator(':scope > .field-base')).not.toHaveAttribute('inert')
  const featured = page.locator('#article_featured-field-wrapper')
  await expect(featured).toHaveAttribute('data-source-locked', 'true')
  await expect(featured.locator(':scope > .field-base')).toHaveAttribute('inert', '')
  await expect(year.locator(':scope > .label-wrapper > label')).toHaveAttribute('for', 'article_year')
  await expect(featured.locator(':scope > .label-wrapper > label')).not.toHaveAttribute('for')
  const featuredValue = featured.locator(':scope > .label-wrapper .field-value')
  await expect(featuredValue).not.toBeEmpty()
  expect(await featuredValue.evaluate(el => getComputedStyle(el).display)).not.toBe('none')
  await expect(page.locator('.blocks-wrapper.is-source-locked .blocks-source-note')).toBeVisible()
  await expect(page.locator('.blocks-wrapper.is-source-locked .block-plus:visible')).toHaveCount(0)
  // Blocks are added, moved and removed only in the source: no drag handles,
  // and no Move up / Move down, Duplicate, Copy or Delete in a block's menu,
  // which goes when nothing else is in it. Read from the styles, without
  // opening a menu: a click in a block would start this editor's focus there.
  const locked = page.locator('.blocks-wrapper.is-source-locked')
  const displays = selector => locked.locator(selector).evaluateAll(els => els.map(el => getComputedStyle(el).display))
  await expect(locked.locator('.sort-handle:visible')).toHaveCount(0)
  await expect(locked.locator('[data-block-move]')).not.toHaveCount(0)
  expect(new Set(await displays('.block-structure-action'))).toEqual(new Set(['none']))
  for (const display of await displays('.block-action-dropdown:not(:has(li:not(.block-structure-action)))')) {
    expect(display).toBe('none')
  }
  await expect(page.locator('.field-wrapper.subform').filter({ has: page.locator('[data-sortable-id="article[items]-sortable"]') }))
    .toHaveAttribute('data-source-structure', 'true')
  // The new block, still in Norwegian, is marked.
  await expect(page.locator('.block[data-translation-work]')).toHaveCount(1)
  await page.screenshot({ path: testInfo.outputPath('translation-editor-desktop.png'), fullPage: true })

  // The new text is kept as it is: mark it reviewed. A reconnect keeps the mark.
  const reviewed = panel.getByLabel('Reviewed')
  await reviewed.check()
  await syncLV(page)
  await page.evaluate(() => window.liveSocket.disconnect())
  await page.waitForTimeout(500)
  await page.evaluate(() => window.liveSocket.connect())
  await syncLV(page)
  await expect(panel.getByLabel('Reviewed')).toBeChecked({ timeout: 10000 })

  // Meanwhile the source changes the year again: the form has it at once, and says so.
  await saveSource(page, sourceId, { year: '2030' })
  const year2030 = page.locator('input[name="article[year]"]')
  await expect(year2030).toHaveValue('2030')
  const line = page.getByTestId('source-changes')
  await expect(line).toContainText('The source has changed: Year')
  await expect(panel.getByLabel('Reviewed')).toBeChecked()

  await page.setViewportSize({ width: 390, height: 844 })
  await page.waitForTimeout(300)
  expect(await noOverflow(page)).toBeLessThanOrEqual(0)
  await panel.scrollIntoViewIfNeeded()
  await page.screenshot({ path: testInfo.outputPath('translation-editor-mobile.png'), fullPage: false })
  await page.setViewportSize({ width: 1440, height: 1000 })

  // Save and continue: what was reviewed is saved, and the newer year with it.
  await saveAndContinue(page)
  await expect(line).toHaveCount(0, { timeout: 15000 })
  await expect(year2030).toHaveValue('2030')
  await expect(panel.locator('.translation-group')).toHaveCount(0)

  // The listing shows each language and what is still open.
  await saveSource(page, sourceId, { year: '2031' })
  await page.goto('/admin/sync_test/articles')
  await syncLV(page)
  const versions = page.locator('.listing-translations').first()
  await expect(versions.locator('.listing-translation.is-source')).toContainText('NO')
  await expect(versions.locator(`a[href="/admin/sync_test/articles/update/${targetId}"]`)).toContainText('Updated from the source')
  await page.screenshot({ path: testInfo.outputPath('translation-listing-desktop.png'), fullPage: true })

  await page.setViewportSize({ width: 390, height: 844 })
  await page.waitForTimeout(300)
  expect(await noOverflow(page)).toBeLessThanOrEqual(0)
  await page.screenshot({ path: testInfo.outputPath('translation-listing-mobile.png'), fullPage: true })

  expect(errors).toEqual([])
})

// One pending version for the form and its blocks (#3760), and for everyone who has the
// translation open.
const twoEditors = async (page, secondUserPage, data = {}) => {
  const response = await page.request.post('/e2e/synchronized-translation', { data })
  expect(response.ok()).toBeTruthy()
  const { source_id: sourceId, target_id: targetId } = await response.json()

  for (const editor of [page, secondUserPage]) {
    await editor.goto(`/admin/sync_test/articles/update/${targetId}`)
    await syncLV(editor)
    await expect(editor.locator('input[name="translation_review[version_id]"]')).toHaveCount(1, { timeout: 10000 })
    await expect(editor.locator('.blocks-wrapper .entry-block')).toHaveCount(2)
  }

  return sourceId
}

const expectNewVersion = async page => {
  await expect(page.locator('input[name="article[year]"]')).toHaveValue('2030')
  await expect(page.locator('.blocks-wrapper .entry-block')).toHaveCount(3)
}

// The second editor is typing in a field as the source is saved again.
test('a newer version comes into the open forms, which say where, and leaves what is typed', async ({ page, secondUserPage }, testInfo) => {
  test.setTimeout(120000)
  const errors = []
  secondUserPage.on('pageerror', error => errors.push(error.message))
  const sourceId = await twoEditors(page, secondUserPage)

  const title = secondUserPage.locator('input[name="article[title]"]')
  await title.fill('Typed')
  await saveSource(page, sourceId, { year: '2030', add_block: 'Tredje avsnitt' })
  for (const editor of [page, secondUserPage]) await expectNewVersion(editor)
  await expect(title).toBeFocused()
  await secondUserPage.keyboard.type(' title')
  await expect(title).toHaveValue('Typed title')
  await title.press('Tab')
  await expect(page.locator('input[name="article[title]"]')).toHaveValue('Typed title')

  const line = secondUserPage.getByTestId('source-changes')
  await expect(line).toContainText('The source has changed: Sync text › Body and Year')
  await line.scrollIntoViewIfNeeded()
  await secondUserPage.screenshot({ path: testInfo.outputPath('source-changes-desktop.png') })
  await secondUserPage.setViewportSize({ width: 390, height: 844 })
  await line.scrollIntoViewIfNeeded()
  expect(await noOverflow(secondUserPage)).toBeLessThanOrEqual(0)
  await secondUserPage.screenshot({ path: testInfo.outputPath('source-changes-mobile.png') })
  await secondUserPage.setViewportSize({ width: 1440, height: 1000 })

  // A name goes to its place, and is gone from the line then
  await line.getByRole('link', { name: 'Year' }).click()
  await expect(secondUserPage.locator('input[name="article[year]"]')).toBeInViewport()
  await expect(line).not.toContainText('Year')
  await line.getByRole('link', { name: 'Sync text › Body' }).click()
  await expect(secondUserPage.locator('.blocks-wrapper .entry-block').nth(2)).toBeInViewport()
  await expect(line.getByRole('link')).toHaveCount(0)
  await expect(line).toContainText('Blocks or rows have been added, moved or removed.')
  await expect(page.getByTestId('source-changes').getByRole('link')).toHaveCount(2)

  await saveAndContinue(secondUserPage)
  await expect(line).toHaveCount(0, { timeout: 15000 })
  await expect(secondUserPage.locator('#translation-panel .translation-structure')).toHaveCount(0, { timeout: 15000 })
  await secondUserPage.reload()
  await syncLV(secondUserPage)
  await expectNewVersion(secondUserPage)
  await expect(title).toHaveValue('Typed title')

  expect(errors).toEqual([])
})

// What is typed in a rich text commits only after a pause.
test('an editor in a rich text goes on typing in it when a newer version comes', async ({ page, secondUserPage }) => {
  test.setTimeout(120000)
  const errors = []
  secondUserPage.on('pageerror', error => errors.push(error.message))
  const sourceId = await twoEditors(page, secondUserPage, { rich_quote: '1' })

  const row = quoteRows(secondUserPage).first()
  await editorOf(row).click()
  await secondUserPage.keyboard.press(caretTo.end)
  await secondUserPage.keyboard.type(' and more')
  await saveSource(page, sourceId, { year: '2030', add_block: 'Tredje avsnitt' })
  await expectNewVersion(secondUserPage)
  await secondUserPage.keyboard.type(', still')
  await expect(editorOf(row)).toContainText('and more, still')
  await editorOf(row).blur()
  await syncLV(secondUserPage)
  await expect(inputOf(row)).toHaveValue(/and more, still/)
  await expect(inputOf(quoteRows(page).first())).toHaveValue(/and more, still/)

  await saveAndContinue(secondUserPage)
  await expect(secondUserPage.locator('#translation-panel .translation-structure')).toHaveCount(0, { timeout: 15000 })
  await secondUserPage.reload()
  await syncLV(secondUserPage)
  await expectNewVersion(secondUserPage)
  await expect(inputOf(quoteRows(secondUserPage).first())).toHaveValue(/and more, still/)

  expect(errors).toEqual([])
})

// The connection drops while the editor has typed in a block. The session
// ends with the last editor (no grace period in E2E), so the reconnected
// form loads the version again, over the typing LiveView replays: the save
// keeps the typing and writes the version's blocks.
test('typing in a block survives a lost connection, and the save writes the version', async ({ page }) => {
  test.setTimeout(90000)
  const errors = []
  page.on('pageerror', error => errors.push(error.message))
  await routeLiveSocket(page)

  const response = await page.request.post('/e2e/synchronized-translation')
  expect(response.ok()).toBeTruthy()
  const { target_id: targetId } = await response.json()

  await page.goto(`/admin/sync_test/articles/update/${targetId}`)
  await syncLV(page)
  const panel = page.locator('#translation-panel')
  await expect(panel.locator('input[name="translation_review[version_id]"]')).toHaveCount(1, { timeout: 10000 })
  const blocks = page.locator('.blocks-wrapper .entry-block')
  await expect(blocks).toHaveCount(2)

  const field = blocks.first().locator('[data-tiptap-type="block"]')
  await field.locator('.tiptap-activate').click()
  const editor = field.locator('.tiptap[contenteditable=true]')
  await expect(editor).toBeFocused()
  await editor.press('ControlOrMeta+a')
  await page.keyboard.insertText('Typed paragraph')
  await expect(field.locator('.tiptap-text')).toHaveValue('<p>Typed paragraph</p>')
  await editor.blur()
  await syncLV(page)

  await dropConnection(page)
  await restoreConnection(page)
  await syncLV(page)

  await expect(panel.locator('input[name="translation_review[version_id]"]')).toHaveCount(1, { timeout: 10000 })
  await expect(blocks).toHaveCount(2)
  await expect(blocks.first().locator('.tiptap-text')).toHaveValue('<p>Typed paragraph</p>', { timeout: 10000 })
  await expect(blocks.nth(1)).toContainText('Nytt avsnitt')

  await saveAndContinue(page)
  await expect(panel.locator('.translation-structure')).toHaveCount(0, { timeout: 15000 })

  await page.reload()
  await syncLV(page)
  await expect(blocks).toHaveCount(2)
  await expect(blocks.first().locator('.tiptap-text')).toHaveValue('<p>Typed paragraph</p>')
  await expect(blocks.nth(1)).toContainText('Nytt avsnitt')

  expect(errors).toEqual([])
})
