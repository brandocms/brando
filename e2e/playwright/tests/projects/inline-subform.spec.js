import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// An inline subform (`inputs_for … style :inline`) is a table: one line per
// entry under one row of column headings. The client form's "Inline fields"
// tab holds one of every input that fits on a line (E2eProject.Projects.InlineRow).
// Inserting, removing and saving rows in order: e2e/test/unit/inline_subform_test.exs.

const table = page => page.locator('.subform--table')
const rows = page => table(page).locator('.subform-table-body > .subform-entry')
const titleOf = row => row.locator('input[name$="[title]"]')

// Every column cell of a row, including the empty cell of a hidden field
const cellsOf = row => row.locator('.subform-fields > .brando-input:not([data-component="hidden"])')

async function openInlineFields(page) {
  await page.getByRole('button', { name: 'Inline fields' }).click()
  await syncLV(page)
}

// Waits for the row itself: the click's reply comes before the form sends
// the subform its new rows. (Two quick adds both land; see the double click
// test below.)
async function addRow(page) {
  const count = await rows(page).count()
  await table(page).getByRole('button', { name: 'Add entry' }).click()
  await expect(rows(page)).toHaveCount(count + 1)
  await syncLV(page)
}

test('a conditional field regains its notes and dirty marker when it returns', async ({ page }) => {
  const locale = await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')
  expect(locale.ok(), await locale.text()).toBeTruthy()
  await page.goto('/admin/projects/clients/create')
  await syncLV(page)
  await openInlineFields(page)
  await table(page).getByRole('button', { name: 'Ny rad' }).click()
  const row = rows(page).first()
  const choose = async kind => {
    await row.locator('[data-select-input$="_kind"] button.button-edit').click()
    await page.locator(`button.options-option[value="${kind}"]`).click()
    await syncLV(page)
  }
  await choose('exhibition')
  const field = 'client[inline_rows][0][size]'
  const label = row.locator(`[data-field-presence="${field}"]`)
  await expect(label).toBeAttached()
  await page.evaluate(field => {
    window.dispatchEvent(new CustomEvent('phx:b:notes', {
      detail: { fields: { 'inline_rows.0.size': { count: 2, label: 'Two notes' } } }
    }))
    window.dispatchEvent(new CustomEvent('phx:b:set_dirty_fields', {
      detail: { fields: [field], user_id: 42, label: 'Hanne' }
    }))
  }, field)
  const marked = async () => {
    await expect(label.locator('..')).toHaveAttribute('data-note-count', '2')
    await expect(label).toHaveAttribute('data-dirty-by', '42')
  }
  await marked()
  await choose('talk')
  await expect(label).toHaveCount(0)
  await choose('exhibition')
  await marked()
})

test('inline subform rows are one line under aligned headings', async ({ page }) => {
  await page.goto('/admin/projects/clients/create')
  await syncLV(page)
  await openInlineFields(page)

  await expect(table(page).locator('.subform-empty')).toBeVisible()
  await addRow(page)
  await addRow(page)
  await expect(rows(page)).toHaveCount(2)

  const headings = table(page).locator('.subform-table-head .brando-input')
  const headingCount = await headings.count()
  expect(headingCount).toBeGreaterThan(15)

  for (const row of await rows(page).all()) {
    // One line: a 32px control, its padding and the row's rule
    const rowBox = await row.boundingBox()
    expect(rowBox.height).toBeLessThanOrEqual(48)

    // Each heading sits over its column, including Size, which is hidden
    // until the kind is an exhibition and leaves an empty cell
    const cells = cellsOf(row)
    await expect(cells).toHaveCount(headingCount)
    for (let i = 0; i < headingCount; i++) {
      const heading = await headings.nth(i).boundingBox()
      const cell = await cells.nth(i).boundingBox()
      expect(Math.abs(heading.x - cell.x)).toBeLessThanOrEqual(1)
      expect(Math.abs(heading.width - cell.width)).toBeLessThanOrEqual(1)
    }
  }

  await expect(rows(page).first().locator('.brando-input[data-hidden]')).toHaveCount(1)
})

// The colour picker holds a change back for a moment while it is dragged.
// A save pressed in that moment asks the picker for it first, rather than
// read the colour from before (assets/src/hooks/Form/pendingChange.js).
test('a colour picked just before saving is saved', async ({ page }) => {
  await page.goto('/admin/projects/clients/create')
  await syncLV(page)
  await page.getByRole('textbox', { name: 'Name' }).fill('Colour client')
  await openInlineFields(page)
  await addRow(page)

  await rows(page).first().locator('.circle-and-hex').click()
  await rows(page).first().locator('.picker_editor input').fill('#5d6b2f')
  // saved at once, inside the picker's moment
  await page.keyboard.press('ControlOrMeta+s')

  await expect(page).toHaveURL(/\/update\//, { timeout: 30000 })
  await syncLV(page)
  await page.reload()
  await syncLV(page)
  await openInlineFields(page)
  await expect(rows(page).first().locator('input[type="hidden"][name$="[color]"]')).toHaveValue('#5d6b2f')
})

// It opens over the page, as a short table's frame would cut it off
for (const viewport of [{ width: 1440, height: 900 }, { width: 390, height: 800 }, { width: 800, height: 390 }]) {
  test(`the colour picker shows whole in the first and the last row at ${viewport.width}px`, async ({ page }) => {
    await page.setViewportSize(viewport)
    await page.goto('/admin/projects/clients/create')
    await syncLV(page)
    await openInlineFields(page)
    await addRow(page)
    await addRow(page)

    for (const [index, hex] of ['#5d6b2f', '#b5532a'].entries()) {
      const row = rows(page).nth(index)
      const picker = row.locator('.picker_wrapper')
      await row.locator('.circle-and-hex').click()
      await expect(picker).toBeInViewport({ ratio: 1 })
      await picker.locator('.picker_editor input').fill(hex)
      await picker.locator('.picker_done button').click()
      await expect(picker).toBeHidden()
      await expect(row.locator('input[type="hidden"][name$="[color]"]')).toHaveValue(hex)
    }
  })
}

// A phone's keyboard takes the lower half of the screen, with the swatch in it
test('the colour picker stays for what is typed in it when a keyboard opens', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 800 })
  await page.goto('/admin/projects/clients/create')
  await syncLV(page)
  await openInlineFields(page)
  await addRow(page)

  const row = rows(page).first()
  const swatch = row.locator('.circle-and-hex')
  const picker = row.locator('.picker_wrapper')
  const typed = picker.locator('.picker_editor input')
  const open = async () => {
    await page.setViewportSize({ width: 390, height: 800 })
    await swatch.scrollIntoViewIfNeeded()
    await swatch.click()
    await expect(picker).toBeInViewport({ ratio: 1 })
    await expect(picker).toBeFocused()
  }
  // The height that ends just above the swatch
  const openKeyboard = async () => {
    const { y } = await swatch.boundingBox()
    await page.setViewportSize({ width: 390, height: Math.floor(y) - 10 })
    await expect(swatch).not.toBeInViewport()
  }

  await open()
  await typed.focus()
  await openKeyboard()
  await expect(picker).toBeInViewport({ ratio: 1 })
  await expect(typed).toBeFocused()
  await typed.fill('#5d6b2f')
  await picker.locator('.picker_done button').click()
  await expect(picker).toBeHidden()
  await expect(row.locator('input[type="hidden"][name$="[color]"]')).toHaveValue('#5d6b2f')

  // Nobody types in it: it goes with its swatch
  await open()
  await openKeyboard()
  await expect(picker).toBeHidden()
})

// Two quick clicks on Add entry. LiveView's client drops a click on a button
// whose previous click is still unanswered, so a double click's second click
// lands just after the first one's reply, before the form has sent the subform
// its new row (the server answers the click first and updates the form after).
// Each add must build on the form's latest rows, not on the copy the subform
// last rendered with, or one of the two is lost.
async function doubleAdd(page) {
  await table(page).getByRole('button', { name: 'Add entry' }).evaluate(button => new Promise(resolve => {
    const observer = new MutationObserver(() => {
      if (button.hasAttribute('data-phx-ref-src')) return
      observer.disconnect()
      button.click()
      resolve()
    })
    observer.observe(button, { attributes: true, attributeFilter: ['data-phx-ref-src'] })
    button.click()
  }))
  await syncLV(page)
}

test('a double click on Add entry adds two rows', async ({ page }) => {
  await page.goto('/admin/projects/clients/create')
  await syncLV(page)
  await openInlineFields(page)

  await expect(table(page).locator('.subform-empty')).toBeVisible()
  await doubleAdd(page)
  await expect(rows(page)).toHaveCount(2)
  await doubleAdd(page)
  await expect(rows(page)).toHaveCount(4)
})

test('save during row exit keeps the deleted row out of the saved entry', async ({ page }) => {
  await page.goto('/admin/projects/clients/create')
  await syncLV(page)
  await page.getByRole('textbox', { name: 'Name' }).fill('Delete while saving')
  await openInlineFields(page)
  await addRow(page)
  await addRow(page)
  await titleOf(rows(page).nth(0)).fill('Remove me')
  await titleOf(rows(page).nth(1)).fill('Keep me')
  await syncLV(page)
  await page.emulateMedia({ reducedMotion: 'no-preference' })
  await page.evaluate(() => document.body.removeAttribute('data-env'))
  await rows(page).first().getByRole('button', { name: 'Remove entry' }).click()
  await page.keyboard.press('ControlOrMeta+s')
  await expect(page).toHaveURL(/\/admin\/projects\/clients\/update\/\d+/)
  await syncLV(page)
  await page.reload()
  await syncLV(page)
  await openInlineFields(page)
  await expect(rows(page)).toHaveCount(1)
  await expect(titleOf(rows(page).first())).toHaveValue('Keep me')
})
