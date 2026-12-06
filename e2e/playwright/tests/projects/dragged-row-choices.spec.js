import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'
import { drag } from '../../test-support/richTextRows'

// Issue #4133: a subform row shows the choice it holds, in a radio group and
// in the status control, while it is dragged and after it is dropped, and so
// do the rows it passes. The rows here are a client's, with their status
// drawn as plain radios (`:radio_status`), and a menu's items, with the
// compact status control.

// The copy of the row that follows the pointer is not one of the rows
const rows = page => page.locator('.subform--table .subform-table-body > .subform-entry:not(.sortable-fallback)')
const held = page => page.locator('.subform-entry.is-sorting')
const title = row => row.getByRole('textbox', { name: 'Title' })
const chosen = row => row.getByRole('radiogroup', { name: 'Status' }).getByRole('radio', { checked: true })

async function expectRows(page, expected) {
  await expect(rows(page)).toHaveCount(expected.length)
  for (const [i, [rowTitle, choice]] of expected.entries()) {
    await expect(title(rows(page).nth(i))).toHaveValue(rowTitle)
    await expect(chosen(rows(page).nth(i))).toHaveAccessibleName(choice)
  }
}

// How many rows the form posts: the copy that follows the pointer is in the
// form too, and must post none of the held row's inputs
const postedRows = page => rows(page).first().evaluate(row => {
  const sort = row.querySelector(':scope > [data-sort-input]')
  return new FormData(sort.form).getAll(sort.name).length
})

async function openClient(page, slug) {
  const response = await page.request.post('/__e2e/db/factory', {
    data: {
      schema: 'E2eProject.Projects.Client', creator_id: 1, fields: ['id'],
      attributes: {
        name: 'Dragged choices', slug, status: 'draft', language: 'en',
        inline_rows: [
          { title: 'First', sequence: 0, status: 'draft' },
          { title: 'Second', sequence: 1, status: 'draft' },
          { title: 'Third', sequence: 2, status: 'published' },
        ],
      },
    },
  })
  expect(response.ok(), await response.text()).toBe(true)
  const { id } = await response.json()
  const url = `/admin/projects/clients/update/${id}/radio-status`
  await page.goto(url)
  await syncLV(page)
  await expectRows(page, [['First', 'Draft'], ['Second', 'Draft'], ['Third', 'Published']])
  return url
}

test('a dragged row and the rows it passes show their choice, while held and after the drop', async ({ page }) => {
  await openClient(page, 'dragged-choices-up')

  await drag(page, rows, 2, 0, {
    held: async () => {
      await expect(title(held(page))).toHaveValue('Third')
      await expectRows(page, [['Third', 'Published'], ['First', 'Draft'], ['Second', 'Draft']])
      expect(await postedRows(page)).toBe(3)
    },
  })
  await expectRows(page, [['Third', 'Published'], ['First', 'Draft'], ['Second', 'Draft']])

  // A second drag, of a row the first one renumbered
  await drag(page, rows, 0, 2, {
    held: async () => {
      await expect(title(held(page))).toHaveValue('Third')
      await expectRows(page, [['First', 'Draft'], ['Second', 'Draft'], ['Third', 'Published']])
    },
  })
  await expectRows(page, [['First', 'Draft'], ['Second', 'Draft'], ['Third', 'Published']])
})

test('dragged rows show their choice after a failed save, and a save keeps them', async ({ page }) => {
  const url = await openClient(page, 'dragged-choices-failed-save')
  const saveState = page.locator('.draft-save-state').first()
  await expect(saveState).toHaveAttribute('data-state', 'clean')

  await drag(page, rows, 2, 1)
  await expectRows(page, [['First', 'Draft'], ['Third', 'Published'], ['Second', 'Draft']])
  // The drag alone marks the form changed
  await expect(saveState).toHaveAttribute('data-state', 'dirty')

  // The name is required
  await page.getByLabel('Name', { exact: true }).fill('')
  await syncLV(page)
  await page.getByTestId('submit').click()
  await syncLV(page)
  const alert = page.locator('dialog.admin-dialog')
  await alert.getByRole('button', { name: 'OK', exact: true }).click()
  await expect(alert).toBeHidden()

  await expectRows(page, [['First', 'Draft'], ['Third', 'Published'], ['Second', 'Draft']])

  // This form saves in place
  await page.getByLabel('Name', { exact: true }).fill('Dragged choices')
  await syncLV(page)
  await page.getByTestId('submit').click()
  await expect(saveState).toHaveAttribute('data-state', 'clean', { timeout: 15000 })

  await page.goto(url)
  await syncLV(page)
  await expectRows(page, [['First', 'Draft'], ['Third', 'Published'], ['Second', 'Draft']])
})

test('rows renumbered by a removal or an insert show their choice', async ({ page }) => {
  await openClient(page, 'renumbered-choices')

  await rows(page).nth(0).hover()
  await rows(page).nth(0).getByRole('button', { name: 'Remove entry' }).click()
  await syncLV(page)
  await expectRows(page, [['Second', 'Draft'], ['Third', 'Published']])

  // Insert sits on the line above its row
  await rows(page).nth(0).hover()
  await rows(page).nth(0).getByRole('button', { name: 'Insert entry' }).click()
  await syncLV(page)
  await expect(rows(page)).toHaveCount(3)
  await expect(title(rows(page).nth(1))).toHaveValue('Second')
  await expect(chosen(rows(page).nth(1))).toHaveAccessibleName('Draft')
  await expect(title(rows(page).nth(2))).toHaveValue('Third')
  await expect(chosen(rows(page).nth(2))).toHaveAccessibleName('Published')
})

// The compact status keeps its radios in a closed dropdown
const status = row => row.locator('.radios-wrapper.status.compact').getByRole('radio', { checked: true, includeHidden: true })
const menuItems = page => page.locator('.subform-table-body > .subform-entry:not(.sortable-fallback)')

test("a dragged menu item's status control holds its status, while held and after the drop", async ({ page }) => {
  await page.goto('/admin/config/navigation/menus/update/1')
  await syncLV(page)
  const statuses = () => menuItems(page).evaluateAll(items => items.map(item =>
    [...item.querySelectorAll('.radios-wrapper.status.compact input[type="radio"]')].filter(radio => radio.checked).map(radio => radio.value)))
  const before = await statuses()
  expect(before.length).toBeGreaterThanOrEqual(3)
  for (const checked of before) expect(checked).toHaveLength(1)

  await drag(page, menuItems, 0, 2, {
    held: async () => {
      await expect(status(held(page))).toHaveValue(before[0][0])
    },
  })
  await expect.poll(statuses).toEqual([before[1], before[2], before[0], ...before.slice(3)])
})
