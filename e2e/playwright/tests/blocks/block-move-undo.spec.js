import { test, expect } from '../../test-support/setupAuth'
import { caretTo, syncLV, awaitBlockShip } from '../../utils'

// A block moved, by a drag or by Move up / Move down, shows a "Block moved"
// notice whose Undo puts it back. ⌘Z (Ctrl+Z) outside a text field undoes the
// move as well, and ⌘⇧Z makes it again; in a text field both keys stay the
// field's own undo and redo of typing. Driven in Norwegian. The moves, the
// notice's Undo and the saved order are in `block_move_menu_test.exs` and
// `block_move_undo_test.exs`; these are the parts the browser decides.

test.describe('Undoing and redoing block moves', () => {
  test.setTimeout(120000)

  // SortableJS's fallback drag finds drop targets with elementFromPoint, so the
  // handle and the target must both be on screen: a tall viewport keeps the
  // three blocks there without autoscroll mid-drag.
  test.use({ viewport: { width: 1440, height: 2600 } })

  const rootBlocks = page => page.locator('.entry-block')
  const headers = page => page.locator('.entry-block .header-block textarea')

  const createPage = async (page, title, uri) => {
    expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
    await page.goto('/admin/pages/create')
    await syncLV(page)
    await page.locator('input[name="page[title]"]').fill(title)
    await page.locator('input[name="page[uri]"]').fill(uri)
  }

  const addBlock = async (page, name) => {
    await page.getByRole('button', { name: 'Legg til blokk', exact: true }).last().click()
    await page.getByRole('button', { name: '05 LIVE PREVIEW TEST' }).click()
    await expect(page.locator('.module-picker-namespace.active')).toContainText('05 LIVE PREVIEW TEST')
    await page.getByRole('button', { name, exact: true }).click()
    await syncLV(page)
  }

  const addStyledHeader = async (page, text) => {
    const index = await rootBlocks(page).count()
    await addBlock(page, 'Stilisert overskrift')
    const textarea = headers(page).nth(index)
    await textarea.fill(text)
    // Blur to flush the debounced validate now: a focusout firing mid-drag
    // re-renders the block under SortableJS's dragged element.
    await textarea.blur()
    await syncLV(page)
  }

  const expectOrder = async (page, texts) => {
    await expect(headers(page)).toHaveCount(texts.length)
    for (let i = 0; i < texts.length; i++) await expect(headers(page).nth(i)).toHaveValue(texts[i])
  }

  // Drag `from` by its handle to `to`, releasing once Sortable's ghost
  // (`is-sorting`) sits there (see block-reorder.spec.js for why).
  const dragBlock = async (page, from, to) => {
    await awaitBlockShip(page)
    const items = rootBlocks(page)
    const sourceHandle = items.nth(from).locator('.sort-handle').first()
    const target = items.nth(to)
    await sourceHandle.scrollIntoViewIfNeeded()
    await target.scrollIntoViewIfNeeded()
    const sourceBox = await sourceHandle.boundingBox()
    const targetBox = await target.boundingBox()
    const targetY = to < from ? targetBox.y + 8 : targetBox.y + targetBox.height - 8

    await page.mouse.move(sourceBox.x + sourceBox.width / 2, sourceBox.y + sourceBox.height / 2)
    await page.mouse.down()
    await page.waitForTimeout(100)
    await page.mouse.move(targetBox.x + targetBox.width / 2, targetY, { steps: 20 })
    await expect
      .poll(() => items.evaluateAll(els => els.findIndex(el => el.classList.contains('is-sorting'))))
      .toBe(to)
    await page.mouse.up()
    await syncLV(page)
  }

  // The block's own menu, not one of a block inside it
  const menu = (page, index) => rootBlocks(page).nth(index).locator('.block-action-dropdown').first()

  const openMenu = async (page, index) => {
    await menu(page, index).getByRole('button', { name: 'Handlinger', exact: true }).click()
    return menu(page, index).locator('.block-action-dropdown-content')
  }

  const choose = async (page, index, name) => {
    await awaitBlockShip(page)
    const items = await openMenu(page, index)
    await items.getByRole('button', { name, exact: true }).click()
    await syncLV(page)
  }

  const outsideFields = async (page, keys) => {
    await page.evaluate(() => document.activeElement?.blur())
    await page.keyboard.press(keys)
    await syncLV(page)
  }

  const notice = page => page.getByTestId('block-moved')

  test("another editor's move keeps the rich text selection below the swap and inside it", async ({
    page,
    secondUserPage: other,
  }) => {
    await createPage(page, 'Flytt med markering', 'flytt-med-markering')
    await addStyledHeader(page, 'Alfa')
    await addStyledHeader(page, 'Beta')
    await addBlock(page, 'Rik tekstartikkel')
    await page.getByTestId('split-dropdown-button').click()
    await page.getByRole('button', { name: 'Lagre og redigér videre' }).click()
    await expect(page).toHaveURL(/\/update\//)
    await syncLV(page)

    await other.goto(page.url())
    await syncLV(other)
    const article = other.locator('[data-tiptap-type="block"]')
    await article.locator('.tiptap-activate').click()
    await expect(article.locator('[contenteditable=true]')).toBeFocused()
    await other.keyboard.press('ControlOrMeta+a')

    const expectSelection = async index => {
      const block = rootBlocks(other).nth(index)
      await expect(block.locator('[data-tiptap-type="block"] [contenteditable=true]')).toBeFocused()
      expect(await other.evaluate(() => getSelection().toString())).toBe('Article content goes here')
    }
    await expectSelection(2)

    // Swapping the two headings must leave the article in place. Even
    // moving a focused editor with moveBefore can collapse its selection.
    await choose(page, 0, 'Flytt ned')
    await expectOrder(other, ['Beta', 'Alfa'])
    await expectSelection(2)

    await choose(page, 1, 'Flytt ned')
    await expectSelection(1)
    await outsideFields(page, 'ControlOrMeta+z')
    await expectSelection(2)
  })

  test('a drag is undone and redone with the keyboard, outside a text field only', async ({ page }) => {
    await createPage(page, 'Angre flytting', 'angre-flytting')
    for (const text of ['Alfa', 'Beta', 'Gamma']) await addStyledHeader(page, text)

    await dragBlock(page, 0, 2)
    await expectOrder(page, ['Beta', 'Gamma', 'Alfa'])
    await expect(notice(page)).toBeVisible()

    // In a text field the keys undo and redo the typing, and no block moves
    const beta = headers(page).nth(0)
    await beta.click()
    await beta.press(caretTo.lineEnd)
    await page.keyboard.type(' to')
    await expect(beta).toHaveValue('Beta to')
    await page.keyboard.press('ControlOrMeta+z')
    await expect(beta).toHaveValue('Beta')
    await page.keyboard.press('ControlOrMeta+Shift+z')
    await expect(beta).toHaveValue('Beta to')
    await syncLV(page)
    await expectOrder(page, ['Beta to', 'Gamma', 'Alfa'])

    // Outside it: the move goes back, and its notice with it
    await outsideFields(page, 'ControlOrMeta+z')
    await expectOrder(page, ['Alfa', 'Beta to', 'Gamma'])
    await expect(notice(page)).toBeHidden()

    // and comes again
    await outsideFields(page, 'ControlOrMeta+Shift+z')
    await expectOrder(page, ['Beta to', 'Gamma', 'Alfa'])
    await expect(notice(page)).toBeVisible()

    // Nothing left to redo
    await outsideFields(page, 'ControlOrMeta+Shift+z')
    await expectOrder(page, ['Beta to', 'Gamma', 'Alfa'])

    await page.getByTestId('submit').click()
    await expect(page).toHaveURL(/\/admin\/pages$/, { timeout: 30000 })
    await syncLV(page)
    await page.getByRole('link', { name: 'Angre flytting', exact: true }).click()
    await syncLV(page)
    await expectOrder(page, ['Beta to', 'Gamma', 'Alfa'])
  })

  test('a held ⌘Z undoes one move, not every move in turn', async ({ page }) => {
    await createPage(page, 'Angre holdt tast', 'angre-holdt-tast')
    for (const text of ['Alfa', 'Beta', 'Gamma']) await addStyledHeader(page, text)

    // The menu turns off Flytt opp on the first block and Flytt ned on the
    // last, as it opens (`markMoveEnds` in uiCommands.js)
    let items = await openMenu(page, 0)
    await expect(items.getByRole('button', { name: 'Flytt opp', exact: true })).toBeDisabled()
    await expect(items.getByRole('button', { name: 'Flytt ned', exact: true })).toBeEnabled()
    // A click on another block's menu closes this one
    items = await openMenu(page, 2)
    await expect(items.getByRole('button', { name: 'Flytt ned', exact: true })).toBeDisabled()
    await expect(items.getByRole('button', { name: 'Flytt opp', exact: true })).toBeEnabled()
    await openMenu(page, 2)

    await choose(page, 0, 'Flytt ned')
    await choose(page, 1, 'Flytt ned')
    await expectOrder(page, ['Beta', 'Gamma', 'Alfa'])

    // The key's own repeats, while it is held, undo nothing more
    await page.evaluate(() => document.activeElement?.blur())
    await page.keyboard.down('ControlOrMeta')
    for (let i = 0; i < 3; i++) await page.keyboard.down('z')
    await page.keyboard.up('z')
    await page.keyboard.up('ControlOrMeta')
    await syncLV(page)
    await expectOrder(page, ['Beta', 'Alfa', 'Gamma'])
  })
})
