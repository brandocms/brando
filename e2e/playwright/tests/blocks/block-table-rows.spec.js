import { test, expect } from '../../test-support/setupAuth'
import { replies } from '../../test-support/latency'
import { awaitBlockDebounce, syncLV } from '../../utils'

// Removing a row before adding one, and inserting a row between two, are in
// `block_table_rows_test.exs`; the drag and the Remove button's change event
// are here.
test.describe('Block Table Rows', () => {
  test('add, edit, reorder, delete table rows and verify persistence', async ({ page }) => {
    // Navigate to Pages
    await page.goto('/admin/pages/create')
    await syncLV(page)

    // Fill page basics
    await page.getByLabel('Title', { exact: true }).fill('Table Rows Test Page')
    await page.getByLabel('URI').fill('table-rows-test')

    // Add block with table template
    await page.getByRole('button', { name: 'Add block' }).click()
    await page.getByRole('button', { name: 'TABLES' }).click()
    await page.getByRole('button', { name: 'Person List' }).click()
    await syncLV(page)

    // Verify empty state message is shown
    await expect(page.locator('.block-instructions')).toBeVisible()

    // === TEST 1: Add first table row ===
    await page.getByTestId('add-table-row').evaluate(btn => btn.click())
    await syncLV(page)

    // Verify row was added
    const tableRows = page.locator('.table-rows .table-row')
    await expect(tableRows).toHaveCount(1)

    // Fill in first row data
    await tableRows.nth(0).getByRole('textbox', { name: 'Name' }).fill('Alice')
    await tableRows.nth(0).getByRole('textbox', { name: 'Role' }).fill('Developer')
    await syncLV(page)

    // === TEST 2: Add second table row ===
    await page.getByTestId('add-table-row').evaluate(btn => btn.click())
    await syncLV(page)

    await expect(tableRows).toHaveCount(2)

    // Fill in second row data
    await tableRows.nth(1).getByRole('textbox', { name: 'Name' }).fill('Bob')
    await tableRows.nth(1).getByRole('textbox', { name: 'Role' }).fill('Designer')
    await syncLV(page)

    // === TEST 3: Add third table row ===
    await page.getByTestId('add-table-row').evaluate(btn => btn.click())
    await syncLV(page)

    await expect(tableRows).toHaveCount(3)

    // Fill in third row data
    await tableRows.nth(2).getByRole('textbox', { name: 'Name' }).fill('Charlie')
    await tableRows.nth(2).getByRole('textbox', { name: 'Role' }).fill('Manager')
    await syncLV(page)

    // Verify all data is correct before saving
    await expect(tableRows.nth(0).getByRole('textbox', { name: 'Name' })).toHaveValue('Alice')
    await expect(tableRows.nth(0).getByRole('textbox', { name: 'Role' })).toHaveValue('Developer')
    await expect(tableRows.nth(1).getByRole('textbox', { name: 'Name' })).toHaveValue('Bob')
    await expect(tableRows.nth(1).getByRole('textbox', { name: 'Role' })).toHaveValue('Designer')
    await expect(tableRows.nth(2).getByRole('textbox', { name: 'Name' })).toHaveValue('Charlie')
    await expect(tableRows.nth(2).getByRole('textbox', { name: 'Role' })).toHaveValue('Manager')

    // === TEST 4: Save and verify persistence ===
    await page.getByTestId('submit').click()
    await expect(page).toHaveURL(/\/admin\/pages$/)
    await syncLV(page)

    // Re-open the page
    await page.getByRole('link', { name: 'Table Rows Test Page' }).click()
    await syncLV(page)

    // Verify rows persisted with correct data and order
    const persistedRows = page.locator('.table-rows .table-row')
    await expect(persistedRows).toHaveCount(3)
    await expect(persistedRows.nth(0).getByRole('textbox', { name: 'Name' })).toHaveValue('Alice')
    await expect(persistedRows.nth(0).getByRole('textbox', { name: 'Role' })).toHaveValue(
      'Developer'
    )
    await expect(persistedRows.nth(1).getByRole('textbox', { name: 'Name' })).toHaveValue('Bob')
    await expect(persistedRows.nth(1).getByRole('textbox', { name: 'Role' })).toHaveValue(
      'Designer'
    )
    await expect(persistedRows.nth(2).getByRole('textbox', { name: 'Name' })).toHaveValue(
      'Charlie'
    )
    await expect(persistedRows.nth(2).getByRole('textbox', { name: 'Role' })).toHaveValue(
      'Manager'
    )

    // === TEST 5: Reorder rows (drag Charlie to first position) ===
    const charlieRow = persistedRows.nth(2)
    const aliceRow = persistedRows.nth(0)

    // Scroll into view
    await charlieRow.scrollIntoViewIfNeeded()
    await aliceRow.scrollIntoViewIfNeeded()

    // Get bounding boxes
    const sourceBox = await charlieRow.locator('.sort-handle').boundingBox()
    const targetBox = await aliceRow.locator('.sort-handle').boundingBox()

    if (sourceBox && targetBox) {
      const sourceX = sourceBox.x + sourceBox.width / 2
      const sourceY = sourceBox.y + sourceBox.height / 2
      const targetX = targetBox.x + targetBox.width / 2
      const targetY = targetBox.y + targetBox.height / 2

      await page.mouse.move(sourceX, sourceY)
      await page.mouse.down()
      await page.waitForTimeout(100)
      await page.mouse.move(targetX, targetY, { steps: 20 })
      await page.waitForTimeout(100)
      await page.mouse.up()
    }

    await syncLV(page)

    // Verify new order: Charlie, Alice, Bob
    const reorderedRows = page.locator('.table-rows .table-row')
    await expect(reorderedRows.nth(0).getByRole('textbox', { name: 'Name' })).toHaveValue(
      'Charlie'
    )
    await expect(reorderedRows.nth(1).getByRole('textbox', { name: 'Name' })).toHaveValue('Alice')
    await expect(reorderedRows.nth(2).getByRole('textbox', { name: 'Name' })).toHaveValue('Bob')

    // Save and verify reorder persisted
    await page.getByTestId('submit').click()
    await syncLV(page)

    await page.getByRole('link', { name: 'Table Rows Test Page' }).click()
    await syncLV(page)

    const reorderedPersistedRows = page.locator('.table-rows .table-row')
    await expect(
      reorderedPersistedRows.nth(0).getByRole('textbox', { name: 'Name' })
    ).toHaveValue('Charlie')
    await expect(
      reorderedPersistedRows.nth(0).getByRole('textbox', { name: 'Role' })
    ).toHaveValue('Manager')
    await expect(
      reorderedPersistedRows.nth(1).getByRole('textbox', { name: 'Name' })
    ).toHaveValue('Alice')
    await expect(
      reorderedPersistedRows.nth(1).getByRole('textbox', { name: 'Role' })
    ).toHaveValue('Developer')
    await expect(
      reorderedPersistedRows.nth(2).getByRole('textbox', { name: 'Name' })
    ).toHaveValue('Bob')
    await expect(
      reorderedPersistedRows.nth(2).getByRole('textbox', { name: 'Role' })
    ).toHaveValue('Designer')

    // === TEST 6: Edit two rows ===
    await reorderedPersistedRows
      .nth(1)
      .getByRole('textbox', { name: 'Role' })
      .fill('Senior Developer')
    await awaitBlockDebounce(page)
    await reorderedPersistedRows
      .nth(2)
      .getByRole('textbox', { name: 'Role' })
      .fill('Senior Designer')
    await awaitBlockDebounce(page)

    // Save and verify edit persisted
    await page.getByTestId('submit').click()
    await syncLV(page)

    await page.getByRole('link', { name: 'Table Rows Test Page' }).click()
    await syncLV(page)

    await expect(
      page.locator('.table-rows .table-row').nth(1).getByRole('textbox', { name: 'Role' })
    ).toHaveValue('Senior Developer')
    await expect(
      page.locator('.table-rows .table-row').nth(2).getByRole('textbox', { name: 'Role' })
    ).toHaveValue('Senior Designer')

    // === TEST 7: Delete a row (delete Alice) ===
    // Delete button is hidden, use evaluate to trigger native click
    await page
      .locator('.table-rows .table-row')
      .nth(1)
      .getByRole('button', { name: 'Remove row' })
      .evaluate(btn => btn.click())
    await syncLV(page)

    // Verify only 2 rows remain
    await expect(page.locator('.table-rows .table-row')).toHaveCount(2)
    await expect(
      page.locator('.table-rows .table-row').nth(0).getByRole('textbox', { name: 'Name' })
    ).toHaveValue('Charlie')
    await expect(
      page.locator('.table-rows .table-row').nth(1).getByRole('textbox', { name: 'Name' })
    ).toHaveValue('Bob')

    // Save and verify deletion persisted
    await page.getByTestId('submit').click()
    await syncLV(page)

    await page.getByRole('link', { name: 'Table Rows Test Page' }).click()
    await syncLV(page)

    await expect(page.locator('.table-rows .table-row')).toHaveCount(2)
    await expect(
      page.locator('.table-rows .table-row').nth(0).getByRole('textbox', { name: 'Name' })
    ).toHaveValue('Charlie')
    await expect(
      page.locator('.table-rows .table-row').nth(0).getByRole('textbox', { name: 'Role' })
    ).toHaveValue('Manager')
    await expect(
      page.locator('.table-rows .table-row').nth(1).getByRole('textbox', { name: 'Name' })
    ).toHaveValue('Bob')
    await expect(
      page.locator('.table-rows .table-row').nth(1).getByRole('textbox', { name: 'Role' })
    ).toHaveValue('Senior Designer')
  })

  // With the connection the editing session goes too (no grace period here),
  // so what comes back is what LiveView replays of the form in the page
  test('rows removed and moved without saving stay so after a reconnect', async ({ page }) => {
    const rows = page.locator('.table-rows .table-row')
    const names = () =>
      rows.getByRole('textbox', { name: 'Name' }).evaluateAll(inputs => inputs.map(i => i.value))

    await page.goto('/admin/pages/create')
    await syncLV(page)
    await page.getByLabel('Title', { exact: true }).fill('Table Rows Reconnect')
    await page.getByLabel('URI').fill('table-rows-reconnect')
    await page.getByRole('button', { name: 'Add block' }).click()
    await page.getByRole('button', { name: 'TABLES' }).click()
    await page.getByRole('button', { name: 'Person List' }).click()

    for (const [index, name] of ['Alice', 'Bob', 'Charlie'].entries()) {
      await page.getByTestId('add-table-row').click()
      await expect(rows).toHaveCount(index + 1)
      await rows.nth(index).getByRole('textbox', { name: 'Name' }).fill(name)
      await syncLV(page)
    }

    await page.getByTestId('split-dropdown-button').click()
    await page.getByRole('button', { name: /Save and continue editing/ }).click()
    await expect(page).toHaveURL(/\/update\//)
    await syncLV(page)

    const drag = async (index, over, { connected = true } = {}) => {
      // While a dropped row glides to its place, SortableJS doesn't take hold of it
      await expect.poll(() => rows.evaluateAll(rows => rows.some(row => row.animated))).toBe(false)
      const from = await rows.nth(index).locator('.sort-handle').boundingBox()
      const to = await rows.nth(over).locator('.sort-handle').boundingBox()
      await page.mouse.move(from.x + from.width / 2, from.y + from.height / 2)
      await page.mouse.down()
      await page.mouse.move(to.x + to.width / 2, to.y + to.height / 2, { steps: 20 })
      await page.mouse.up()
      if (connected) await syncLV(page)
    }

    await rows.nth(0).getByRole('button', { name: 'Remove row' }).click()
    await expect(rows).toHaveCount(2)
    await syncLV(page)
    await drag(1, 0)
    await expect.poll(names).toEqual(['Charlie', 'Bob'])

    // One that is dragged meanwhile is moved once the connection is back
    await page.evaluate(() => window.liveSocket.disconnect())
    await expect(page.locator('.phx-connected').first()).toBeHidden()
    await drag(1, 0, { connected: false })
    await page.evaluate(() => window.liveSocket.connect())
    await syncLV(page)
    await expect.poll(names).toEqual(['Bob', 'Charlie'])
    await drag(1, 0)
    await expect.poll(names).toEqual(['Charlie', 'Bob'])

    // The page has shown this order before the row that is added. A drag back to it is
    // the editor's all the same.
    await page.getByTestId('add-table-row').click()
    await expect(rows).toHaveCount(3)
    await rows.nth(2).getByRole('button', { name: 'Remove row' }).click()
    await expect(rows).toHaveCount(2)
    await drag(1, 0)
    await expect.poll(names).toEqual(['Bob', 'Charlie'])
    await drag(1, 0)
    await expect.poll(names).toEqual(['Charlie', 'Bob'])

    await page.getByTestId('submit').click()
    await expect(page).toHaveURL(/\/admin\/pages$/)
    await page.getByRole('link', { name: 'Table Rows Reconnect' }).click()
    await syncLV(page)
    await expect.poll(names).toEqual(['Charlie', 'Bob'])
  })

  // The answer to what was typed in the cell before draws this one as it was. It is left,
  // and the next change sends the whole block, before this one has its own answer.
  test('a cell keeps what is typed in it while the one before is answered', async ({ page }) => {
    const server = await replies(page)
    const cell = name => page.locator('.table-rows .table-row').getByRole('textbox', { name })
    await page.goto('/admin/pages/create')
    await syncLV(page)
    await page.getByRole('button', { name: 'Add block' }).click()
    await page.getByRole('button', { name: 'TABLES' }).click()
    await page.getByRole('button', { name: 'Person List' }).click()
    await page.getByTestId('add-table-row').click()
    await cell('Name').click()
    await syncLV(page)

    server.hold()
    const answer = server.replyTo('validate_block')
    const answered = server.received(answer)
    await page.keyboard.type('Alice')
    await page.keyboard.press('Tab')
    await answered
    // Nothing of it is sent before the cell is left, however long this takes
    await cell('Role').evaluate(input => input.setAttribute('phx-debounce', 'blur'))
    await page.keyboard.type('Developer')
    server.releaseThrough(answer)
    await expect(cell('Name')).toHaveAttribute('value', 'Alice')

    const next = server.sent(message => message.includes('Alicia'))
    await cell('Name').fill('Alicia')
    await next
    server.release()
    await syncLV(page)
    await expect(cell('Name')).toHaveValue('Alicia')
    await expect(cell('Role')).toHaveValue('Developer')
  })

  // SortableJS takes hold of no row while it glides to its place, for 150 ms after a drop
  test('a row that is grabbed while it glides to its place leaves its block alone', async ({ page }) => {
    const rows = page.locator('.table-rows .table-row')
    const names = () => rows.getByRole('textbox', { name: 'Name' }).evaluateAll(inputs => inputs.map(i => i.value))
    const gliding = on => rows.evaluateAll((rows, on) => rows.forEach(row => { row.animated = on }), on)
    const grab = async () => {
      // The page scrolls under a row that is dragged near the bottom of the window
      await rows.nth(1).evaluate(row => row.scrollIntoView({ block: 'center' }))
      const handle = await rows.nth(1).locator('.sort-handle').boundingBox()
      const over = await rows.nth(0).locator('.sort-handle').boundingBox()
      await page.mouse.move(handle.x + handle.width / 2, handle.y + handle.height / 2)
      await page.mouse.down()
      await page.mouse.move(over.x + over.width / 2, over.y + over.height / 2, { steps: 20 })
    }

    await page.goto('/admin/pages/create')
    await syncLV(page)
    await page.getByRole('button', { name: 'Add block' }).click()
    await page.getByRole('button', { name: 'TABLES' }).click()
    await page.getByRole('button', { name: 'Person List' }).click()
    for (const [index, name] of ['Alice', 'Bob'].entries()) {
      await page.getByTestId('add-table-row').click()
      await expect(rows).toHaveCount(index + 1)
      await rows.nth(index).getByRole('textbox', { name: 'Name' }).fill(name)
      await syncLV(page)
    }

    await gliding(true)
    await grab()
    await expect(page.locator('.entry-block.is-sorting')).toHaveCount(0)
    await expect(page.locator('.sortable-fallback')).toHaveCount(0)
    await page.mouse.up()
    expect(await names()).toEqual(['Alice', 'Bob'])

    await gliding(false)
    await grab()
    await expect(page.locator('.sortable-fallback')).toBeVisible()
    await page.mouse.up()
    await syncLV(page)
    await expect.poll(names).toEqual(['Bob', 'Alice'])
  })
})
