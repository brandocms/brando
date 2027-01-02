import { test, expect } from '../../test-support/setupAuth'
import { awaitBlockShip, entrySaved, syncLV } from '../../utils'
import { replies } from '../../test-support/latency'
import { blockLocks } from '../../test-support/blockLocks'

// An entry moved to another row mounts again under its new parent. What the
// editor had typed into it a moment before goes with it: moved by this
// editor (sent as the drag takes the focus), or by another (still inside the
// field's debounce, carried to the new block).
test.describe('Block editor: work in a block that mounts again', () => {
  test.setTimeout(120000)
  // Sortable's fallback drag finds its target with elementFromPoint: the
  // handle and the target row have to be on screen together.
  test.use({ viewport: { width: 1280, height: 2600 } })

  const rows = page => page.locator('[data-module-multi="true"]')
  const entries = row => row.locator('.block-children > [data-uid]')
  const nameField = entry => entry.locator('.block-vars').getByLabel('Name')
  // Read in one step: an entry can leave the row between two. The first
  // variable is the name; one drawn without its fields has none.
  const names = row => entries(row).evaluateAll(els =>
    els.map(el => el.querySelector('.block-vars input[name$="[value]"]')?.value ?? null)
  )

  const addRow = async (page, group, module) => {
    await page.getByRole('button', { name: 'Add block' }).last().click()
    await page.getByRole('button', { name: group }).click()
    await page.getByRole('button', { name: module }).click()
    await syncLV(page)
  }

  const addEntry = async (page, row, name) => {
    const count = await entries(row).count()
    await row.locator('.block-plus').last().click()
    await page.getByRole('button', { name: 'COPY PASTE TEST' }).click()
    await page.getByRole('button', { name: /^Team Member\b/ }).click()
    await syncLV(page)
    await expect(entries(row)).toHaveCount(count + 1)
    const input = nameField(entries(row).nth(count))
    await input.fill(name)
    await input.blur()
    await syncLV(page)
  }

  // A Team Section with Alice and Bob, and one with Carol
  const createPage = async (page, title) => {
    await page.goto('/admin/pages/create')
    await syncLV(page)
    await page.getByLabel('Title', { exact: true }).fill(title)
    await page.getByLabel('URI').fill(title.toLowerCase().replaceAll(' ', '-'))
    await addRow(page, 'COPY PASTE TEST', 'Team Section')
    await addEntry(page, rows(page).nth(0), 'Alice')
    await addEntry(page, rows(page).nth(0), 'Bob')
    await addRow(page, 'COPY PASTE TEST', 'Team Section')
    await addEntry(page, rows(page).nth(1), 'Carol')
    await awaitBlockShip(page)
  }

  const saveAndContinue = async page => {
    await page.getByTestId('split-dropdown-button').click()
    await page.getByRole('button', { name: /Save and continue editing/ }).click()
    await expect(page).toHaveURL(/\/update\//, { timeout: 30000 })
    await syncLV(page)
    await expect(entries(rows(page).nth(1))).toHaveCount(1, { timeout: 15000 })
  }

  // `entry` picked up by its handle and held below the last entry of `row`.
  // `settle` waits for what picking it up sent: the field it left.
  const pickUpAndHold = async (page, entry, row, { settle = false } = {}) => {
    const handle = await entry.locator('.sort-handle').first().boundingBox()
    await page.mouse.move(handle.x + handle.width / 2, handle.y + handle.height / 2)
    await page.mouse.down()
    if (settle) await syncLV(page)
    await page.mouse.move(handle.x + handle.width / 2, handle.y + handle.height / 2 + 10, { steps: 2 })
    const last = await entries(row).last().boundingBox()
    await page.mouse.move(last.x + last.width / 2, last.y + last.height - 8, { steps: 20 })
  }

  const reopen = async (page, title) => {
    await page.goto('/admin/pages')
    await syncLV(page)
    await page.getByRole('link', { name: title, exact: true }).click()
    await syncLV(page)
  }

  // Picking the entry up takes the focus from the field, which sends what
  // was typed before the move: the server has it, and the moved entry is
  // drawn with it. Nothing is left to carry to the new block (that is the
  // next test).
  test('text typed just before the editor drags the entry to another row is sent on pick-up and saved where it went', async ({ page }) => {
    const title = 'Remount typed own move'
    await createPage(page, title)
    const [first, second] = [rows(page).nth(0), rows(page).nth(1)]

    await nameField(entries(first).nth(1)).fill('Bobby')
    await pickUpAndHold(page, entries(first).nth(1), second)
    await page.mouse.up()
    await syncLV(page)

    await expect.poll(() => names(first)).toEqual(['Alice'])
    await expect.poll(() => names(second)).toEqual(['Carol', 'Bobby'])

    await awaitBlockShip(page)
    await page.getByTestId('submit').click()
    await expect(page).toHaveURL(/\/admin\/pages$/, { timeout: 30000 })
    await reopen(page, title)
    await expect.poll(() => names(rows(page).nth(1))).toEqual(['Carol', 'Bobby'])
  })

  test('a drag finishes when another editor deletes an unrelated row', async ({ page, secondUserPage }) => {
    await createPage(page, 'Move during delete')
    await addRow(page, 'COPY PASTE TEST', 'Team Section')
    await saveAndContinue(page)
    const third = rows(page).nth(2).locator('.block-children')
    const removed = await third.evaluateHandle(el => window.liveSocket.main.getHook(el).sortable)

    const other = secondUserPage
    await other.goto(page.url())
    await syncLV(other)
    await expect(rows(other)).toHaveCount(3)
    const menu = other.locator('.entry-block').nth(2).locator('.block-action-dropdown').first()
    await menu.getByRole('button', { name: 'More actions', exact: true }).click()

    const [first, second] = [rows(page).nth(0), rows(page).nth(1)]
    await pickUpAndHold(page, entries(first).nth(1), second)
    await expect(second.locator('.block-children > .is-sorting')).toHaveCount(1)
    await menu.getByRole('button', { name: 'Delete', exact: true }).click()
    await expect(rows(page)).toHaveCount(2)
    await page.mouse.up()
    await syncLV(page)

    await expect(page.locator('.sortable-fallback')).toHaveCount(0)
    await expect.poll(() => names(first)).toEqual(['Alice'])
    await expect.poll(() => names(second)).toEqual(['Carol', 'Bob'])
    await expect.poll(() => names(rows(other).nth(1))).toEqual(['Carol', 'Bob'])
    await expect.poll(() => removed.evaluate(sortable => sortable.el === null)).toBe(true)
  })

  test('text typed in an entry another editor moves to another row goes with it', async ({ page, secondUserPage }) => {
    const title = 'Remount typed other move'
    await createPage(page, title)
    await saveAndContinue(page)

    const other = secondUserPage
    await other.goto(page.url())
    await syncLV(other)
    await expect.poll(() => names(rows(other).nth(0))).toEqual(['Alice', 'Bob'])

    // The other editor holds Bob over Carol's row, this editor types in
    // Bob's name, and the other lets go inside the field's debounce
    const bob = nameField(entries(rows(page).nth(0)).nth(1))
    await bob.click()
    await pickUpAndHold(other, entries(rows(other).nth(0)).nth(1), rows(other).nth(1))
    await bob.fill('Bobby')
    await other.mouse.up()
    await syncLV(other)

    await expect.poll(() => names(rows(page).nth(1))).toEqual(['Carol', 'Bobby'])
    // and this editor is still in the field
    await expect(nameField(entries(rows(page).nth(1)).nth(1))).toBeFocused()
    await expect.poll(() => names(rows(page).nth(0))).toEqual(['Alice'])
    await expect.poll(() => names(rows(other).nth(1))).toEqual(['Carol', 'Bobby'])

    await awaitBlockShip(page)
    await page.getByTestId('submit').click()
    await expect(page).toHaveURL(/\/admin\/pages$/, { timeout: 30000 })
    await reopen(page, title)
    await expect.poll(() => names(rows(page).nth(1))).toEqual(['Carol', 'Bobby'])
  })

  // The browser takes the focus from the input as it goes, and what was typed is sent with that
  test("text typed in an entry that another editor has changed and moves isn't typed over theirs", async ({ page, secondUserPage: other }) => {
    const server = await replies(page)
    await createPage(page, 'Remount typed over other')
    await saveAndContinue(page)
    await other.goto(page.url())
    await syncLV(other)

    const bob = nameField(entries(rows(page).nth(0)).nth(1))
    await bob.click()
    // Nothing of it is sent before the entry has moved
    await bob.evaluate(input => input.setAttribute('phx-debounce', '600000'))
    await bob.fill('Bobby')
    const moved = entries(rows(other).nth(0)).nth(1)
    const told = server.received(message => message.includes('Robert'))
    await nameField(moved).fill('Robert')
    await told
    await pickUpAndHold(other, moved, rows(other).nth(1), { settle: true })
    await other.mouse.up()

    await expect(page.getByTestId('typed-over')).toContainText('changed this text while you were writing in it')
    const mine = nameField(entries(rows(page).nth(1)).nth(1))
    await expect(mine).toHaveValue('Robert')
    await expect.poll(() => names(rows(other).nth(1))).toEqual(['Carol', 'Robert'])
  })

  // The components in a moved entry (its variables) are the ones it had in its
  // first row. LiveView draws them again only once it has taken that row's off
  // the page, and it takes nothing off an element that is locked: one a push
  // went from, until the answer. So nothing is pushed from an element with
  // blocks in it (`PushSource`), and here the page has something on its way to
  // the server each time the move is drawn.
  const drawn = async (row, expected) => {
    await expect.poll(() => names(row)).toEqual(expected)
    // What LiveView thinks is on the page already, and isn't
    await expect(row.page().locator('[data-phx-skip]')).toHaveCount(0)
  }

  // The first of two rows picked up and held below the other
  const holdFirstRowLast = async page => {
    const blocks = page.locator('.entry-block')
    const handle = await blocks.nth(0).locator('.sort-handle').first().boundingBox()
    const target = await blocks.nth(1).boundingBox()
    await page.mouse.move(handle.x + handle.width / 2, handle.y + handle.height / 2)
    await page.mouse.down()
    await page.mouse.move(target.x + target.width / 2, target.y + target.height - 8, { steps: 20 })
    await expect(blocks.nth(1)).toHaveClass(/is-sorting/)
  }

  // The answer that draws entry `uid` in a row
  const drawing = uid => message => message.includes(`data-uid=\\"${uid}\\"`) && message.includes('data-parent_uid=')

  test('an entry keeps its fields when the editor goes on to another one while the drop is answered', async ({ page }) => {
    const server = await replies(page)
    await createPage(page, 'Remount on to another')
    const [first, second] = [rows(page).nth(0), rows(page).nth(1)]
    const uid = await entries(first).nth(1).getAttribute('data-uid')
    await pickUpAndHold(page, entries(first).nth(1), second, { settle: true })

    server.hold()
    const moved = server.received(drawing(uid))
    await page.mouse.up()
    await moved
    const told = server.sent(message => message.includes('"block_focused"'))
    await nameField(entries(first).nth(0)).click()
    await told
    server.release()

    await drawn(second, ['Carol', 'Bob'])
    await drawn(first, ['Alice'])
    await expect(nameField(entries(first).nth(0))).toBeFocused()
  })

  test('an entry keeps its fields when another editor moves it out of the row this one goes on in', async ({ page, secondUserPage }) => {
    const server = await replies(page)
    await createPage(page, 'Remount moved by another')
    await saveAndContinue(page)
    const other = secondUserPage
    await other.goto(page.url())
    await syncLV(other)
    const [first, second] = [rows(page).nth(0), rows(page).nth(1)]
    const uid = await entries(first).nth(1).getAttribute('data-uid')

    await pickUpAndHold(other, entries(rows(other).nth(0)).nth(1), rows(other).nth(1), { settle: true })
    server.hold()
    const moved = server.received(drawing(uid))
    await other.mouse.up()
    await moved
    const told = server.sent(message => message.includes('"block_focused"'))
    await nameField(entries(first).nth(0)).click()
    await told
    server.release()

    await drawn(second, ['Carol', 'Bob'])
    await drawn(first, ['Alice'])
  })

  // The answer draws the row it was taken from with it, as the server has it
  test('an entry held over another row stays there when the answer to a save comes', async ({ page }) => {
    const server = await replies(page)
    await createPage(page, 'Remount own save')
    await saveAndContinue(page)
    const [first, second] = [rows(page).nth(0), rows(page).nth(1)]
    await nameField(entries(first).nth(0)).fill('Alicia')
    await awaitBlockShip(page)

    const answered = entrySaved(page)
    await page.keyboard.press('ControlOrMeta+s')
    server.hold()
    await pickUpAndHold(page, entries(first).nth(1), second)
    await expect(second.locator('.block-children > .is-sorting')).toHaveCount(1)
    server.release()
    await answered
    await syncLV(page)
    await expect(second.locator('.block-children > .is-sorting')).toHaveCount(1)
    await page.mouse.up()
    await drawn(second, ['Carol', 'Bob'])
    await drawn(first, ['Alicia'])
  })

  test.describe('with shared text', () => {
    const flag = async (page, action) => expect((await page.request.post('/e2e/collaborative-text/' + action)).ok()).toBe(true)
    test.beforeEach(async ({ page }) => flag(page, 'on'))
    test.afterEach(async ({ page }) => flag(page, 'off'))

    test('an entry keeps its fields when another editor saves and moves it while this one types in the title', async ({ page, secondUserPage }) => {
      const server = await replies(page)
      await createPage(page, 'Remount and a title')
      await saveAndContinue(page)
      const other = secondUserPage
      await other.goto(page.url())
      await syncLV(other)
      const title = page.getByLabel('Title', { exact: true })
      await title.click()
      await expect.poll(() => title.evaluate(el => !!el.brandoText?.binding)).toBe(true)
      const uid = await entries(rows(page).nth(0)).nth(1).getAttribute('data-uid')

      // The save draws the form again, and then the entry is moved
      server.hold()
      await saveAndContinue(other)
      await pickUpAndHold(other, entries(rows(other).nth(0)).nth(1), rows(other).nth(1), { settle: true })
      const moved = server.received(drawing(uid))
      await other.mouse.up()
      await moved
      const typed = server.sent(message => message.includes('"shared_text"'))
      await page.keyboard.type('!')
      await typed
      server.release()

      await drawn(rows(page).nth(1), ['Carol', 'Bob'])
      await drawn(rows(page).nth(0), ['Alice'])
    })
  })

  test('an entry keeps its fields when one it left is dragged while its own move is answered', async ({ page }) => {
    const server = await replies(page)
    await createPage(page, 'Remount and a neighbour')
    const [first, second] = [rows(page).nth(0), rows(page).nth(1)]
    await addEntry(page, first, 'Dan')
    await awaitBlockShip(page)
    const uid = await entries(first).nth(1).getAttribute('data-uid')
    await pickUpAndHold(page, entries(first).nth(1), second, { settle: true })

    server.hold()
    const moved = server.received(drawing(uid))
    await page.mouse.up()
    await moved
    // Bob is still in the row on the page
    await pickUpAndHold(page, entries(first).nth(0), first)
    await expect(entries(first).nth(2)).toHaveClass(/is-sorting/)
    const answered = server.received(server.replyTo('reposition'))
    await page.mouse.up()
    await answered
    // What draws the entry where it went has its old row as it was before
    // this drop, which stands
    server.releaseThrough(drawing(uid))
    await drawn(second, ['Carol', 'Bob'])
    await drawn(first, ['Dan', 'Alice'])
    server.release()
    await syncLV(page)
    await drawn(second, ['Carol', 'Bob'])
    await drawn(first, ['Dan', 'Alice'])
  })

  // The cause of the above, for the pushes they don't make too. A collection's drawer
  // is in block-region-preview.spec.js, and the website's editor in frontend-edit.spec.js.
  test('nothing the page sends locks an element with blocks in it', async ({ page }) => {
    await createPage(page, 'Remount locks')
    await saveAndContinue(page)
    const locks = await blockLocks(page)

    const [first, second] = [rows(page).nth(0), rows(page).nth(1)]
    await nameField(entries(first).nth(1)).fill('Bobby')
    await nameField(entries(second).nth(0)).click()
    await awaitBlockShip(page)
    await pickUpAndHold(page, entries(first).nth(0), first, { settle: true })
    await page.mouse.up()
    await expect.poll(() => names(first)).toEqual(['Bobby', 'Alice'])
    await pickUpAndHold(page, entries(first).nth(1), second, { settle: true })
    await page.mouse.up()
    await drawn(second, ['Carol', 'Alice'])
    await holdFirstRowLast(page)
    await page.mouse.up()
    await drawn(rows(page).nth(0), ['Carol', 'Alice'])
    await page.evaluate(() => document.activeElement?.blur())
    await page.keyboard.press('ControlOrMeta+z')
    await drawn(rows(page).nth(0), ['Bobby'])
    await page.locator('.entry-block [data-block-note]').first().click()
    await expect(page.locator('.notes-panel .note-composer')).toBeVisible()

    const { sent, around } = await locks()
    expect(sent).toEqual(expect.arrayContaining(['block_focused', 'block_blurred', 'reposition', 'undo_structure', 'compose']))
    expect(around).toEqual([])
  })
})
