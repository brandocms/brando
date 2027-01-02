import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// Editors' notes on a field in a row (`assets/src/Notes/fieldPath.js`). The
// number in the names of a row's inputs is each page's own, so a note goes by
// the row's key.

const rows = page => page.locator('.subform-entry')
const titles = page => rows(page).evaluateAll(all => all.map(row => row.querySelector('input[name$="[title]"]').value))
const titleLabel = row => row.locator('.label-wrapper').filter({ has: row.page().locator('[data-field-presence$="[title]"]') })
const panel = page => page.locator('.notes-panel')
const link = (page, text) => panel(page).locator('.note-thread').filter({ hasText: text }).locator('.note-anchor-link')

// How many notes each row says its title has
const counts = page => rows(page).evaluateAll(all => all.map(row =>
  Number(row.querySelector('.label-wrapper:has(> [data-field-presence$="[title]"])').dataset.noteCount || 0)))

const factory = async (page, data) => {
  const response = await page.request.post('/__e2e/db/factory', { data: { creator_id: 1, fields: ['id'], ...data } })
  expect(response.ok(), await response.text()).toBe(true)
  return (await response.json()).id
}

async function open(page, path, count) {
  await page.setViewportSize({ width: 1440, height: 1800 })
  await page.goto(path)
  await syncLV(page)
  await expect(rows(page)).toHaveCount(count)
}

async function edit(row) {
  if (await row.locator('.subform-fields').isHidden()) await row.locator('.subform-summary-edit').click()
  await expect(row.locator('input[name$="[title]"]')).toBeVisible()
}

const moveLastFirst = page => rows(page).last().evaluate(row => {
  row.parentElement.prepend(row)
  row.querySelector('[data-sort-input]').dispatchEvent(new Event('input', { bubbles: true }))
})

async function addNote(page, row, text) {
  await edit(row)
  await titleLabel(row).hover()
  await titleLabel(row).locator('.field-note-add').click()
  await writeNote(page, text)
}

async function writeNote(page, text) {
  await panel(page).locator('.note-composer').getByRole('textbox').fill(text)
  await panel(page).locator('.note-composer').getByRole('button', { name: 'Add note' }).click()
  await syncLV(page)
}

test('a note on a field in a row stays on that row, for every editor and after a reload', async ({ page, secondUserPage }) => {
  const id = await factory(page, {
    schema: 'E2eProject.Prices.PriceCategory',
    attributes: { title: 'Notes', status: 'published', prices: ['A', 'B', 'C'].map(title => ({ title, price: 'kr 100,-' })) },
  })
  const path = `/admin/prices/price_categories/update/${id}`
  const editors = [page, secondUserPage]
  for (const editor of editors) await open(editor, path, 3)

  // A new row on top, with the last number
  await page.locator('.add-entry-button').click()
  await expect(rows(page)).toHaveCount(4)
  await edit(rows(page).last())
  await rows(page).last().locator('input[name$="[title]"]').fill('New')
  await rows(page).last().locator('input[name$="[price]"]').fill('kr 200,-')
  await moveLastFirst(page)
  for (const editor of editors) await expect.poll(() => titles(editor)).toEqual(['New', 'A', 'B', 'C'])
  await addNote(page, rows(page).first(), 'Is this the name?')
  for (const editor of editors) await expect.poll(() => counts(editor)).toEqual([1, 0, 0, 0])

  // Stored, it is another row to whoever opens the entry now
  await page.keyboard.press('ControlOrMeta+s')
  await expect(page.locator('.draft-save-state').first()).toHaveAttribute('data-state', 'clean')
  await syncLV(page)
  for (const editor of editors) {
    await expect.poll(() => counts(editor)).toEqual([1, 0, 0, 0])
    await editor.goto('/admin')
  }
  for (const editor of editors) {
    await open(editor, path, 4)
    await expect.poll(() => counts(editor)).toEqual([1, 0, 0, 0])
  }

  // The row can move, and the note leads to it
  await moveLastFirst(secondUserPage)
  for (const editor of editors) {
    await expect.poll(() => titles(editor)).toEqual(['C', 'New', 'A', 'B'])
    await expect.poll(() => counts(editor)).toEqual([0, 1, 0, 0])
  }
  await edit(rows(page).nth(1))
  await page.locator('.form-tool-notes').click()
  await link(page, 'Is this the name?').click()
  await expect(rows(page).nth(1).locator('.field-wrapper.is-note-located')).toHaveCount(1)
})

test('a note from before rows had keys is on the row in its place', async ({ page }) => {
  const id = await factory(page, {
    schema: 'E2eProject.Prices.PriceCategory',
    attributes: { title: 'Notes', status: 'published', prices: ['A', 'B', 'C'].map(title => ({ title, price: 'kr 100,-' })) },
  })
  await open(page, `/admin/prices/price_categories/update/${id}`, 3)
  // As the page of the version before asks for one
  await page.locator('.form-tool-notes').click()
  await panel(page).evaluate(panel => window.liveSocket.execJS(panel, JSON.stringify([
    ['push', { event: 'compose', target: `#${panel.id}`, value: { field_path: 'prices.1.title', anchor_label: 'Title' } }],
  ])))
  await writeNote(page, 'Older')
  await expect.poll(() => counts(page)).toEqual([0, 1, 0])
  await moveLastFirst(page)
  await expect.poll(() => titles(page)).toEqual(['C', 'A', 'B'])
  await expect.poll(() => counts(page)).toEqual([0, 1, 0])

  await addNote(page, rows(page).nth(1), 'Newer')
  await expect.poll(() => counts(page)).toEqual([0, 2, 0])
  await expect(titleLabel(rows(page).nth(1))).toHaveAttribute('data-note-label', '2 open')
})
