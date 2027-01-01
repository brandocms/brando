import { test, expect } from '../../test-support/setupAuth'
import { caretTo, syncLV, awaitBlockShip } from '../../utils'

// ⌘Z (Ctrl+Z) outside a text field undoes the last block moved or deleted,
// newest first: a delete comes back as with the notice's "Angre", a move goes
// back where it was. In a text field ⌘Z stays the field's own undo of typing.
// Driven in Norwegian. What ⌘Z undoes after an insert, another editor's
// move and children's moves are in `block_move_undo_test.exs`.

test.describe('Undoing block changes with the keyboard', () => {
  test.setTimeout(120000)

  const rootBlocks = page => page.locator('.entry-block')
  const headers = page => page.locator('.entry-block .header-block textarea')

  const addStyledHeader = async (page, text) => {
    const index = await rootBlocks(page).count()
    await page.getByRole('button', { name: 'Legg til blokk', exact: true }).last().click()
    await page.getByRole('button', { name: '05 LIVE PREVIEW TEST' }).click()
    await expect(page.locator('.module-picker-namespace.active')).toContainText('05 LIVE PREVIEW TEST')
    await page.getByRole('button', { name: 'Stilisert overskrift', exact: true }).click()
    await syncLV(page)
    const textarea = headers(page).nth(index)
    await textarea.fill(text)
    await textarea.blur()
    await syncLV(page)
  }

  const menu = (page, index) => rootBlocks(page).nth(index).locator('.block-action-dropdown').first()

  const choose = async (page, index, name) => {
    await awaitBlockShip(page)
    await menu(page, index).getByRole('button', { name: 'Handlinger', exact: true }).click()
    await menu(page, index).locator('.block-action-dropdown-content').getByRole('button', { name, exact: true }).click()
    await syncLV(page)
  }

  const expectOrder = async (page, texts) => {
    await expect(headers(page)).toHaveCount(texts.length)
    for (let i = 0; i < texts.length; i++) await expect(headers(page).nth(i)).toHaveValue(texts[i])
  }

  // Autosize skips nodes without layout. Give a removed heading layout
  // again to check whether its listener survived deletion or navigation.
  const autosizes = heading => heading.evaluate(el => {
    const detached = !el.isConnected
    if (detached) document.body.append(el)
    el.style.height = ''
    el.dispatchEvent(new Event('autosize:update'))
    if (detached) el.remove()
    return el.style.height !== ''
  })

  const undoOutsideFields = async page => {
    await page.evaluate(() => document.activeElement?.blur())
    await page.keyboard.press('ControlOrMeta+z')
    await syncLV(page)
  }

  test('undoes a delete, then a move, and leaves typing to the field', async ({ page }) => {
    expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
    await page.setViewportSize({ width: 1440, height: 2600 })
    await page.goto('/admin/pages/create')
    await syncLV(page)
    await page.locator('input[name="page[title]"]').fill('Angre blokker')
    await page.locator('input[name="page[uri]"]').fill('angre-blokker')

    await addStyledHeader(page, 'Alfa')
    await addStyledHeader(page, 'Beta')
    await addStyledHeader(page, 'Gamma')

    await choose(page, 2, 'Flytt opp')
    await expectOrder(page, ['Alfa', 'Gamma', 'Beta'])

    const heading = headers(page).first()
    const deleted = await heading.elementHandle()
    await choose(page, 0, 'Slett')
    await expectOrder(page, ['Gamma', 'Beta'])
    await expect(page.getByTestId('block-bin')).toBeVisible()
    expect(await autosizes(deleted)).toBe(false)

    // In a text field ⌘Z undoes the typing, and no block comes back
    const beta = headers(page).nth(1)
    await beta.click()
    await beta.press(caretTo.lineEnd)
    await page.keyboard.type(' to')
    await expect(beta).toHaveValue('Beta to')
    await page.keyboard.press('ControlOrMeta+z')
    await expect(beta).toHaveValue('Beta')
    await syncLV(page)
    await expect(headers(page)).toHaveCount(2)

    // Outside it: the delete first, back where it was, and the notice goes
    await undoOutsideFields(page)
    await expectOrder(page, ['Alfa', 'Gamma', 'Beta'])
    await expect(page.getByTestId('block-bin')).not.toBeVisible()

    // then the move
    await undoOutsideFields(page)
    await expectOrder(page, ['Alfa', 'Beta', 'Gamma'])

    // Nothing left to undo
    await undoOutsideFields(page)
    await expectOrder(page, ['Alfa', 'Beta', 'Gamma'])

    const restored = await heading.elementHandle()
    expect(await autosizes(restored)).toBe(true)
    const list = await page.locator('#block-field-blocks').evaluateHandle(el => window.liveSocket.main.getHook(el).sortable)
    await page.getByTestId('submit').click()
    await expect(page).toHaveURL(/\/admin\/pages$/, { timeout: 30000 })
    await syncLV(page)
    await expect.poll(() => list.evaluate(sortable => sortable.el === null)).toBe(true)
    expect(await autosizes(restored)).toBe(false)
    await page.getByRole('link', { name: 'Angre blokker', exact: true }).click()
    await syncLV(page)
    await expectOrder(page, ['Alfa', 'Beta', 'Gamma'])
  })
})
