import { test, expect } from '../../test-support/setupAuth'
import { holdUploads, replies } from '../../test-support/latency'
import {
  clickPreviewContent, dropConnection, getPreviewFrame, restoreConnection, routeLiveSocket, syncLV, waitForPreviewReady, withRealMotion,
} from '../../utils'

// A long entry has its first blocks on the page when it opens, and the others as
// the editor gets near them (`BlockField.Window`, the BlockWindow hook). What
// the server draws for a request, and what is saved, is in block_window_test.exs.
const PLACEHOLDER = '[data-block-placeholder]'

// Blocks, and the drawer of a footnote in one
const drawn = page => page.locator('[phx-hook="Brando.Block"]:not(.ref_block), [data-block-slot]')
const placeholders = page => page.locator(PLACEHOLDER)
const roots = page => page.locator('#block-field-blocks > .entry-block')
// The place of a block, by the number in its description
const block = (page, n) => page.locator('.entry-block, [data-parent_uid]').filter({
  has: page.locator('.description').getByText(`Nr. ${n}`, { exact: true }),
}).last()
const heading = (page, n) => block(page, n).locator('.header-block textarea')
const uidOf = async (page, n) => block(page, n).getAttribute('data-uid')

const post = async (page, path) => expect((await page.request.post(path)).ok()).toBeTruthy()

// The blocks of a long entry are read after its fields are on the page.
const visit = async (page, path = '/admin/pages/update/1') => {
  await page.goto(path)
  await syncLV(page)
  await expect(page.locator('.blocks-loading')).toHaveCount(0)
  await syncLV(page)
}

const open = async (page, fixture = 'long-entry') => {
  await post(page, `/e2e/setup_fixtures/${fixture}`)
  await post(page, '/e2e/setup_fixtures/norwegian-admin-user')
  await visit(page)
}

// Everything within a screen of this one is there, or within the height of a
// drawer, which scrolls on its own.
const settled = (page, drawer) => page.waitForFunction(([placeholder, drawer]) => {
  const { top, bottom, height } = drawer
    ? document.querySelector(drawer).getBoundingClientRect()
    : { top: 0, bottom: window.innerHeight, height: window.innerHeight }
  return ![...document.querySelectorAll(placeholder)].some(el => {
    const [box] = el.getClientRects()
    return box && box.bottom > top - height * 0.9 && box.top < bottom + height * 0.9
  })
}, [PLACEHOLDER, drawer])

const save = async page => {
  await page.keyboard.press('ControlOrMeta+s')
  await expect(page.locator('.draft-save-state').first()).toHaveAttribute('data-state', 'clean')
}

const top = locator => locator.evaluate(el => Math.round(el.getBoundingClientRect().top))
const scrollTo = (locator, at = 'center') => locator.evaluate((el, at) => el.scrollIntoView({ block: at, behavior: 'instant' }), at)

// Goes up a step at a time. The block in the middle of the screen is where it was
// once the blocks above it have been drawn.
const scrollsUp = async (page, drawer) => {
  for (let step = 0; step < 12; step++) {
    const place = await page.evaluateHandle(drawer => {
      (drawer ? document.querySelector(drawer) : window).scrollBy(0, -400)
      return [...document.querySelectorAll(drawer ? `${drawer} [data-uid]` : '.entry-block')]
        .find(el => el.getBoundingClientRect().bottom > window.innerHeight / 2)
    }, drawer)
    const before = await top(place)
    await settled(page, drawer)
    await syncLV(page)
    expect(Math.abs(await top(place) - before)).toBeLessThanOrEqual(1)
  }
}

const openOutline = async page => {
  await page.getByRole('button', { name: 'Oppsett', exact: true }).first().click()
  await page.getByRole('button', { name: 'Blokkdisposisjon' }).click()
}
const inOutline = (page, n) => page.locator('.outline-item', { has: page.getByText(`Nr. ${n}`, { exact: true }) }).last()
  .locator('> .outline-item-row')

test.describe('A long entry', () => {
  test.setTimeout(120000)
  test.use({ viewport: { width: 1440, height: 800 } })

  test('opens with its first blocks, brings the others on the way down, and saves them all', async ({ page }) => {
    await open(page)
    await expect(roots(page)).toHaveCount(41)
    await expect(drawn(page)).toHaveCount(20)
    await expect(block(page, 27).getByRole('button')).toHaveText(/Modul \|\s+Stilisert overskrift\s+Nr\. 27/)

    await heading(page, 1).fill('Changed first')
    for (let n = 5; n < 40; n += 5) await scrollTo(block(page, n))
    await expect(heading(page, 35)).toHaveValue('Heading 35')
    await scrollTo(block(page, 40), 'end')
    await settled(page)
    await expect(heading(page, 1)).toHaveValue('Changed first')

    await scrollTo(block(page, 37))
    await heading(page, 37).fill('Changed late')
    await save(page)
    await visit(page)
    await expect(heading(page, 1)).toHaveValue('Changed first')
    await expect(heading(page, 3)).toHaveValue('Heading 3')
    await scrollTo(block(page, 37))
    await expect(heading(page, 37)).toHaveValue('Changed late')
    await expect(roots(page)).toHaveCount(41)
  })

  test('asks for what is near when it gets there, not for all it passed', async ({ page }) => {
    await open(page, 'long-container')
    await scrollTo(block(page, 60), 'end')
    await settled(page)
    await expect(heading(page, 60)).toHaveValue('Heading 60')
    await expect(block(page, 35).locator(PLACEHOLDER)).toBeAttached()
    await expect(heading(page, 35)).toHaveCount(0)
  })

  for (const [device, viewport] of [['a computer', { width: 1440, height: 800 }], ['a phone', { width: 390, height: 844 }]]) {
    test(`what is on the screen stays there while blocks are drawn above it, on ${device}`, async ({ page }) => {
      await page.setViewportSize(viewport)
      await open(page)
      await scrollTo(block(page, 40), 'end')
      await settled(page)
      await scrollsUp(page)
      await expect(placeholders(page)).not.toHaveCount(0)
    })
  }

  test('what is on the screen stays there in a tab that does not edit', async ({ page }) => {
    await open(page)
    const second = await page.context().newPage()
    await second.setViewportSize({ width: 1440, height: 800 })
    await visit(second)
    await expect(second.getByTestId('tab-notice')).toBeVisible()
    await scrollTo(block(second, 40), 'end')
    await settled(second)
    await scrollsUp(second)
    await second.close()
  })

  test('what is in a drawer stays where it is while blocks are drawn above it, and so does the page', async ({ page }) => {
    await open(page, 'long-footnote')
    // As in Safari, which holds on to nothing by itself
    await page.addStyleTag({ content: '* { overflow-anchor: none }' })
    await page.locator('.tiptap-footnote').click()
    const drawer = '.block-slot-drawer.visible .block-slot-content'
    await expect(page.locator(drawer)).toBeVisible()
    await scrollTo(block(page, 40), 'end')
    await settled(page, drawer)
    const still = await page.evaluate(() => window.scrollY)
    await scrollsUp(page, drawer)
    expect(await page.evaluate(() => window.scrollY)).toBe(still)
  })

  test('a visit goes all the way, past blocks that are not there yet', async ({ page }) => {
    await withRealMotion(page)
    await open(page, 'very-long-entry')
    await openOutline(page)
    for (const n of [81, 3, 81]) {
      await inOutline(page, n).click()
      await expect(heading(page, n)).toBeInViewport()
      await settled(page)
      await syncLV(page)
      await expect(heading(page, n)).toBeInViewport()
    }
    await expect(placeholders(page)).not.toHaveCount(0)
  })

  test('a text keeps its caret and its place while its neighbours are drawn', async ({ page }) => {
    const socket = await replies(page)
    await open(page)
    socket.hold()
    await scrollTo(block(page, 19))
    const field = heading(page, 19)
    await field.click()
    await field.evaluate(el => el.setSelectionRange(4, 4))
    await page.keyboard.type('new ')
    const before = await top(field)
    await expect(block(page, 21).locator(PLACEHOLDER)).toBeAttached()

    socket.release()
    await expect(heading(page, 21)).toHaveValue('Heading 21')
    await page.keyboard.type('and old ')
    await expect(field).toHaveValue('Headnew and old ing 19')
    await expect(field).toBeFocused()
    expect(Math.abs(await top(field) - before)).toBeLessThanOrEqual(1)
  })

  test('an upload goes on while the rest of the entry is drawn, and lands in its block', async ({ page }) => {
    const uploads = await holdUploads(page)
    await open(page)
    const field = block(page, 4).locator('.picture-block .media-field--block')
    await field.locator('input[type=file]').setInputFiles('./fixtures/image.jpg')
    await expect.poll(() => uploads.held.length).toBeGreaterThan(0)

    for (let n = 10; n <= 40; n += 5) {
      await scrollTo(block(page, n))
      await settled(page)
    }
    uploads.release()
    await expect(field).toHaveAttribute('data-asset-id', /^\d+$/, { timeout: 20000 })
    const image = await field.getAttribute('data-asset-id')
    await scrollTo(block(page, 4))
    await expect(field.locator('.media-field-preview img')).toBeVisible()
    await save(page)
    await visit(page)
    await expect(field).toHaveAttribute('data-asset-id', image)
  })

  test('a block is dragged past others that are not there yet', async ({ page }) => {
    await page.setViewportSize({ width: 1440, height: 1700 })
    const socket = await replies(page)
    await open(page)
    socket.hold()
    await scrollTo(block(page, 19), 'start')
    await expect(block(page, 21).locator(PLACEHOLDER)).toBeVisible()

    const handle = await block(page, 19).locator('.sort-handle').first().boundingBox()
    const target = await block(page, 21).boundingBox()
    await page.mouse.move(handle.x + handle.width / 2, handle.y + handle.height / 2)
    await page.mouse.down()
    await page.mouse.move(handle.x, handle.y + 60, { steps: 5 })
    await page.mouse.move(target.x + 300, target.y + target.height - 20, { steps: 15 })
    await expect(page.locator('.is-sorting + .entry-block').locator('.description')).toHaveText('Nr. 22')
    await page.mouse.up()
    socket.release()

    const order = () => roots(page).locator('.description').allInnerTexts()
    await expect.poll(async () => (await order()).slice(17, 22)).toEqual(['Nr. 18', 'Nr. 20', 'Nr. 21', 'Nr. 19', 'Nr. 22'].map(t => expect.stringMatching(new RegExp(t, 'i'))))
    await expect(heading(page, 21)).toHaveValue('Heading 21')
    await save(page)
    await visit(page)
    await expect.poll(async () => (await order()).slice(17, 22)).toEqual(['Nr. 18', 'Nr. 20', 'Nr. 21', 'Nr. 19', 'Nr. 22'].map(t => expect.stringMatching(new RegExp(t, 'i'))))
  })

  test('the last block asked for in the outline wins, though the first comes later', async ({ page }) => {
    const socket = await replies(page)
    await open(page)
    await openOutline(page)
    await expect(inOutline(page, 37)).toBeAttached()
    socket.hold()
    await inOutline(page, 27).click()
    await inOutline(page, 37).click()
    socket.release()
    await expect(heading(page, 37)).toBeInViewport()
    await expect(heading(page, 27)).toHaveValue('Heading 27')
    await expect(heading(page, 37)).toBeInViewport()

    // Scrolling away ends it.
    socket.hold()
    await inOutline(page, 31).click()
    await page.mouse.move(1000, 400)
    await page.mouse.wheel(0, 40)
    const still = await page.evaluate(() => window.scrollY)
    socket.release()
    await expect(heading(page, 31)).toHaveValue('Heading 31')
    expect(Math.abs(await page.evaluate(() => window.scrollY) - still)).toBeLessThan(200)
  })

  test('the last block clicked in the preview wins, though the first comes later', async ({ page }) => {
    const socket = await replies(page)
    await open(page)
    await page.locator('.live-preview-toggle').click()
    await page.locator('.preview-choice').first().click()
    await waitForPreviewReady(page)
    await page.getByRole('button', { name: '375px' }).click()
    await expect(page.locator('.live-preview')).toHaveCSS('width', '375px')
    const inPreview = n => getPreviewFrame(page).getByRole('heading', { name: `Heading ${n}`, exact: true })
    await expect(inPreview(37)).toBeAttached()
    socket.hold()
    await clickPreviewContent(inPreview(27))
    await clickPreviewContent(inPreview(37))
    socket.release()
    // The first field of the block
    const focused = block(page, 37).locator('.block-content :focus')
    await expect(focused).toBeInViewport()
    await expect(heading(page, 27)).toHaveValue('Heading 27')
    await expect(focused).toBeInViewport()
  })

  test('a link to a footnote opens its drawer in a collapsed container that was not there', async ({ page }) => {
    await open(page)
    const blocks = (await placeholders(page).filter({ hasText: 'Nr. 39' }).getAttribute('data-blocks')).split(' ')
    await page.goto(`/admin/pages/update/1?block=${blocks.at(-1)}`)
    const drawer = page.locator('.block-slot-drawer.visible')
    await expect(drawer).toBeVisible()
    await expect(drawer.locator(`#base-block-${blocks.at(-1)}`)).toHaveClass(/is-deep-linked/)
    await expect(drawer).toContainText('Note 39')
  })

  test('footnote numbers and anchors count blocks that are not there', async ({ page }) => {
    await open(page)
    const uid = await uidOf(page, 38)
    await page.goto(`/admin/pages/update/1?block=${uid}`)
    const text = block(page, 38).locator('[data-name="TipTap"]').first()
    await expect(text.locator('.tiptap-footnote')).toHaveText('2')
    await expect(block(page, 25).locator(PLACEHOLDER)).toHaveAttribute('data-anchors', '["here-25"]')

    await text.locator('.tiptap-activate').click()
    const editor = text.locator('[contenteditable="true"]')
    await expect(editor).toBeFocused()
    await page.keyboard.press('ControlOrMeta+a')
    await text.getByRole('button', { name: 'Sideanker' }).click()
    const dialog = text.getByRole('dialog', { name: 'Sideanker' })
    await dialog.getByRole('textbox').fill('here-25')
    await dialog.getByRole('button', { name: 'Bruk', exact: true }).click()
    await expect(dialog.getByRole('textbox')).toHaveAttribute('aria-invalid', 'true')

    // Drawn, it still has the first number.
    await scrollTo(block(page, 25))
    await expect(block(page, 25).locator('.tiptap-footnote')).toHaveText('1')
    await expect(text.locator('.tiptap-footnote')).toHaveText('2')
  })

  test('a colleague is followed to a block that was not there, and shows in it', async ({ page, secondUserPage }) => {
    await open(page)
    await visit(secondUserPage)
    await page.locator('.page-presences [data-follow-user]:not([data-current-user])').last().click()
    await expect(page.locator('.follow-chip')).toHaveClass(/is-following/)

    await scrollTo(block(secondUserPage, 35))
    await heading(secondUserPage, 35).click()
    await expect(heading(page, 35)).toBeInViewport()
    await expect(block(page, 35).locator('.block-presence').first()).toHaveAttribute('data-presence-label', /.+/)
  })

  test('the keyboard reaches a block that is not there, in both directions', async ({ page }) => {
    const socket = await replies(page)
    await open(page)
    socket.hold()
    const missing = block(page, 20).locator(PLACEHOLDER)
    await scrollTo(block(page, 19))
    await missing.evaluate(el => el.scrollIntoView({ block: 'end' }))
    // From the last control of the block before it
    await block(page, 19).evaluate(el => [...el.querySelectorAll('button, input, select, textarea')]
      .filter(control => control.tabIndex >= 0 && !control.disabled && control.getClientRects().length).at(-1).focus())
    await page.keyboard.press('Tab')
    await expect(missing).toBeFocused()
    socket.release()
    await expect(block(page, 20).locator('.block-plus').first()).toBeFocused()

    socket.hold()
    await scrollTo(block(page, 40), 'end')
    await page.locator('#block-field-blocks + .block-plus-wrapper .block-plus').focus()
    await page.keyboard.press('Shift+Tab')
    await expect(block(page, 40).locator(PLACEHOLDER)).toBeFocused()
    socket.release()
    await expect(block(page, 40).locator(':focus')).toBeVisible()
    await expect(block(page, 40).locator(PLACEHOLDER)).toHaveCount(0)
  })

  test('every block is there for the find of the browser, and one that is opened after they are collapsed', async ({ page }) => {
    await open(page)
    // The tests' browser says it is no Mac.
    await page.keyboard.press('Control+f')
    await expect(placeholders(page)).toHaveCount(0)
    await expect(heading(page, 29)).toHaveValue('Heading 29')
    expect(await page.evaluate(() => window.scrollY)).toBe(0)

    await visit(page)
    await page.getByRole('button', { name: 'Oppsett', exact: true }).first().click()
    await page.getByRole('button', { name: 'Kollaps rotblokker' }).click()
    await expect(block(page, 1).locator('.base-block').first()).toHaveClass(/collapsed/)
    await settled(page)
    await scrollTo(block(page, 39))
    const container = block(page, 39)
    await container.locator('label.toggler').first().click()
    await expect(container.getByLabel('Name', { exact: true }).first()).toHaveValue('John Doe')
  })

  test('comes back to the same place, with what was typed meanwhile in more blocks than it gets at once', async ({ page }) => {
    await routeLiveSocket(page)
    await open(page, 'very-long-entry')
    await page.keyboard.press('Control+f')
    await expect(placeholders(page)).toHaveCount(0)
    await scrollTo(block(page, 35))
    await syncLV(page)
    const field = heading(page, 35)
    const before = await top(field)
    await dropConnection(page)
    await field.fill('Typed offline')
    const others = await page.locator('.header-block textarea').evaluateAll(all => all
      .filter(input => input !== document.activeElement)
      .map((input, n) => {
        input.value = `Offline ${n}`
        input.dispatchEvent(new Event('input', { bubbles: true }))
      }).length)
    expect(others).toBeGreaterThan(40)
    await restoreConnection(page)

    await expect(placeholders(page)).not.toHaveCount(0)
    expect(Math.abs(await top(field) - before)).toBeLessThanOrEqual(1)
    await expect(field).toHaveValue('Typed offline')
    await expect(field).toBeFocused()
    await settled(page)
    expect(Math.abs(await top(field) - before)).toBeLessThanOrEqual(1)
    await save(page)
    await visit(page)
    await expect(roots(page)).toHaveCount(116)
    // The second heading on the page, and the last
    await expect(heading(page, 1)).toHaveValue('Offline 1')
    await scrollTo(block(page, 35))
    await expect(heading(page, 35)).toHaveValue('Typed offline')
    await scrollTo(block(page, 115))
    await expect(heading(page, 115)).toHaveValue(`Offline ${others - 1}`)
  })

  test('a tab that does not edit can be read to the end', async ({ page }) => {
    await open(page)
    const second = await page.context().newPage()
    await second.setViewportSize({ width: 1440, height: 800 })
    await visit(second)
    await expect(second.getByTestId('tab-notice')).toBeVisible()
    for (let n = 20; n <= 40; n += 4) {
      await scrollTo(block(second, n))
      await settled(second)
    }
    await expect(placeholders(second)).toHaveCount(0)
    await expect(heading(second, 37)).toHaveValue('Heading 37')
    await second.close()
  })

  test('a refused save goes to the block, which shows why', async ({ page, secondUserPage }) => {
    await open(page, 'long-container')
    await visit(secondUserPage)
    await scrollTo(block(secondUserPage, 50))
    // An option this page still shows can have gone from the module.
    await block(secondUserPage, 50).locator('.variable', { hasText: 'Alignment' })
      .locator('input[type="hidden"][name$="[value]"]').first().evaluate(input => {
        input.value = 'gone'
        input.dispatchEvent(new Event('input', { bubbles: true }))
      })
    await syncLV(secondUserPage)

    await expect(block(page, 50).locator(PLACEHOLDER)).toBeAttached()
    await page.getByTestId('submit').click()
    const alert = page.locator('dialog.admin-dialog')
    await expect(alert).toBeVisible()
    await alert.getByRole('button', { name: 'OK', exact: true }).click()
    await expect(block(page, 50).locator('.field-error')).toBeInViewport()
  })

  test('a refused save shows why in a block that is there, which a colleague changed', async ({ page, secondUserPage }) => {
    await open(page, 'long-container')
    await visit(secondUserPage)
    const size = block(secondUserPage, 5).locator('.variable', { hasText: 'Alignment' }).locator('input[type="hidden"][name$="[value]"]').first()
    await size.evaluate(input => {
      input.value = 'gone'
      input.dispatchEvent(new Event('input', { bubbles: true }))
    })
    await syncLV(secondUserPage)

    const changed = block(page, 5).locator('.variable', { hasText: 'Alignment' })
    await expect(changed.locator('input[type="hidden"][name$="[value]"]').first()).toHaveValue('gone')
    await expect(changed.locator('.field-error')).toHaveCount(0)
    await page.getByTestId('submit').click()
    const alert = page.locator('dialog.admin-dialog')
    await expect(alert).toBeVisible()
    await alert.getByRole('button', { name: 'OK', exact: true }).click()
    await expect(changed.locator('.field-error')).toBeInViewport()
  })
})
