import { test, expect } from '../../test-support/setupAuth'
import { syncLV, awaitBlockShip } from '../../utils'

// Moving a saved block from one container to another in the block outline.
// What the move saves (below, at the same index, into an earlier container)
// is in `block_outline_move_test.exs`, and what each kind of content does in a
// moved block in `moved_block_content_test.exs`; this is where the drop lands,
// and that the hook sends it.
test.describe('Block outline: moving a block between containers', () => {
  test.setTimeout(90000)
  test.use({ viewport: { width: 1280, height: 2000 } })

  const containers = page => page.locator('[data-block-type="container"]')
  const children = container => container.locator('.block-children > [data-uid]')

  const addContainer = async page => {
    await page.getByRole('button', { name: 'Add block' }).last().click()
    await page.getByRole('button', { name: 'Container' }).click()
    await syncLV(page)
  }

  const addChild = async (page, container, group, module) => {
    await container.locator('.block-plus').first().click()
    await page.getByRole('navigation', { name: 'Module groups' }).getByRole('button', { name: group }).click()
    await page.locator('.module-picker').getByRole('button', { name: module }).click()
    await syncLV(page)
  }

  const saveAndReopen = async (page, title) => {
    await awaitBlockShip(page)
    await page.getByTestId('submit').click()
    await expect(page).toHaveURL(/\/admin\/pages$/, { timeout: 30000 })
    await syncLV(page)
    await expect(page.locator('.alert.error')).not.toBeVisible({ timeout: 5000 })
    await page.getByRole('link', { name: title, exact: true }).click()
    await syncLV(page)
  }

  // Drag a block's outline row above the first one in the container
  // `targetUid`, or to the end of its list
  const dragInOutline = async (page, movedUid, targetUid, position) => {
    // Open the outline from the block field's actions.
    await page.getByRole('button', { name: 'Config', exact: true }).first().click()
    await page.getByRole('button', { name: 'Block outline' }).click()
    await expect(page.locator(`#outline-${movedUid}`)).toBeVisible()

    // Drag the block's outline row into the other container's list.
    const source = page.locator(`#outline-${movedUid} > .outline-item-row`)
    // Coordinate-based mouse actions do not wait for the drawer's slide to
    // settle; use the same actionability check as a normal click first.
    await source.click({ trial: true })
    const targetList = page.locator(`#outline-children-${targetUid}`)
    const targetRow = targetList.locator('.outline-item-row').first()
    const sourceBox = await source.boundingBox()
    const targetBox = await targetRow.boundingBox()
    const targetY = position === 'above' ? targetBox.y + 4 : targetBox.y + targetBox.height - 4

    await page.mouse.move(sourceBox.x + sourceBox.width / 2, sourceBox.y + sourceBox.height / 2)
    await page.mouse.down()
    await page.waitForTimeout(100)
    await page.mouse.move(targetBox.x + targetBox.width / 2, targetY, { steps: 20 })
    await expect(targetList.locator(`#outline-${movedUid}`)).toHaveCount(1)
    if (position === 'end') {
      // on to the moved row itself, below the Heading, where the target
      // list ends now that it has taken the row
      const movedBox = await targetList.locator(`#outline-${movedUid} > .outline-item-row`).boundingBox()
      await page.mouse.move(movedBox.x + movedBox.width / 2, movedBox.y + movedBox.height / 2, { steps: 5 })
      await expect(targetList.locator(`#outline-${movedUid}`)).toHaveCount(1)
    }
    await page.mouse.up()
    await syncLV(page)
    await page.locator('[id^="block-field-"][id$="-outline"]').getByRole('button', { name: 'Close' }).click()
  }

  // The Single Asset sits in container `from` (0 or 1) and moves to the
  // other one: above the Heading there, or below it, at the list's end.
  const moveTest = async (page, title, uri, position, from) => {
    const to = 1 - from
    await page.goto('/admin/pages/create')
    await syncLV(page)
    await page.getByLabel('Title', { exact: true }).fill(title)
    await page.getByLabel('URI').fill(uri)

    // One container holds a Single Asset block with a var set, the other a
    // Heading, so the outline lists its children to drop into.
    for (const index of [0, 1]) {
      await addContainer(page)

      if (index === from) {
        await addChild(page, containers(page).nth(index), 'MEDIA', 'Single Asset')
        const varInput = children(containers(page).nth(index)).first().locator('.block-vars').getByLabel('String label')
        await varInput.fill('Kept across the move')
        await varInput.blur()
        await syncLV(page)
      } else {
        await addChild(page, containers(page).nth(index), 'HEADERS', 'Heading')
      }
    }

    await saveAndReopen(page, title)

    const movedUid = await children(containers(page).nth(from)).first().getAttribute('data-uid')
    const targetUid = await containers(page).nth(to).getAttribute('data-block-uid')
    const headingUid = await children(containers(page).nth(to)).first().getAttribute('data-uid')
    const expectedOrder = position === 'above' ? [movedUid, headingUid] : [headingUid, movedUid]
    const targetOrder = () =>
      children(containers(page).nth(to)).evaluateAll(blocks => blocks.map(block => block.dataset.uid))

    await dragInOutline(page, movedUid, targetUid, position)

    const moved = containers(page).nth(to).locator(`.block-children > [data-uid="${movedUid}"]`)
    await expect(moved).toHaveCount(1)
    await expect(children(containers(page).nth(from))).toHaveCount(0)
    await expect.poll(targetOrder).toEqual(expectedOrder)

    await saveAndReopen(page, title)

    await expect(children(containers(page).nth(from))).toHaveCount(0)
    await expect(children(containers(page).nth(to))).toHaveCount(2)
    await expect.poll(targetOrder).toEqual(expectedOrder)
    await expect(moved.locator('.block-vars').getByLabel('String label')).toHaveValue('Kept across the move')
  }

  // From index 0 of one container to index 0 of the other: the indexes
  // match, and the drop is still a move.
  test('a block dropped at the same index in another container moves there', async ({ page }) => {
    await moveTest(page, 'Outline Move Same Index', 'outline-move-same-index', 'above', 0)
  })

  // Released over the row it fills at the end of the upper container: the
  // row going back to its own list for the server's render shrinks that
  // container, and the release used to read as outside it.
  test('a block dropped at the end of an earlier container moves there', async ({ page }) => {
    await moveTest(page, 'Outline Move Up End', 'outline-move-up-end', 'end', 1)
  })

  // The block is new rows where it goes, and has its gallery to show and to
  // post there: typing in it once emptied the gallery it had been saved with.
  test('a moved block keeps its gallery while another field in it is typed in', async ({ page }) => {
    await page.request.post('/e2e/setup_fixtures/gallery-in-container')
    await page.goto('/admin/pages')
    await syncLV(page)
    await page.getByRole('link', { name: 'Contained gallery', exact: true }).click()
    await syncLV(page)

    const movedUid = await children(containers(page).first()).first().getAttribute('data-uid')
    const targetUid = await containers(page).nth(1).getAttribute('data-block-uid')
    const moved = containers(page).nth(1).locator(`.block-children > [data-uid="${movedUid}"]`)
    const images = moved.locator('.gallery-object .gallery-tile-square img')
    const title = moved.locator('.block-vars').getByLabel('Title', { exact: true })
    const sources = await children(containers(page).first())
      .locator('.gallery-object .gallery-tile-square img')
      .evaluateAll(shown => shown.map(img => img.src))
    expect(sources).toHaveLength(2)

    await dragInOutline(page, movedUid, targetUid, 'above')
    await expect(moved).toHaveCount(1)
    await expect(images).toHaveCount(2)

    await title.fill('Typed after the move')
    await title.blur()
    await syncLV(page)
    await expect(images).toHaveCount(2)

    await saveAndReopen(page, 'Contained gallery')
    await expect(title).toHaveValue('Typed after the move')
    await expect(images).toHaveCount(2)
    expect(await images.evaluateAll(shown => shown.map(img => img.src))).toEqual(sources)
  })
})
