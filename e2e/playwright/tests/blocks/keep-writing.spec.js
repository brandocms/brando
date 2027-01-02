import { test, expect } from '../../test-support/setupAuth'
import { caretTo, syncLV, withRealMotion, workStored } from '../../utils'
import { editorOf, quoteRows } from '../../test-support/richTextRows'

// One who writes keeps their place when a colleague changes the list around them: the
// caret is where it was, every letter goes in, and the text stays where it is on the
// screen. Every kind of change, with what morphdom then moves, is in
// test/javascript/tiptap/keep_places.spec.js; here are the editor's own lists and fields.
test.describe('While a colleague changes the list around it', () => {
  test.setTimeout(120000)

  const sentence = 'The harbour was quiet when the last boat came in at night. '
  const post = async (page, url, data = {}) => {
    const response = await page.request.post(url, { data })
    const body = await response.text()
    expect(response.ok(), body).toBe(true)
    return body && JSON.parse(body)
  }
  // Headings, and then a block of each of `modules`, open for both. Below what is
  // written there have to be blocks enough for the page to scroll by what comes in.
  const open = async (ann, bo, count, modules) => {
    const { id } = await post(ann, '/e2e/drafts/long-page', { count, modules })
    for (const page of [ann, bo]) {
      await page.goto('/admin/pages/update/' + id)
      await syncLV(page)
    }
    return '/admin/pages/update/' + id
  }
  const roots = page => page.locator('.entry-block')
  const place = input => input.evaluate(el => Math.round(el.getBoundingClientRect().top))

  // Ann types a sentence, and Bo's change comes in on the way
  const writeThrough = async (ann, input, change, arrived) => {
    const before = await place(input)
    await Promise.all([ann.keyboard.type(sentence.slice(0, 30), { delay: 25 }), change()])
    await arrived()
    await ann.keyboard.type(sentence.slice(30), { delay: 25 })
    await expect(input).toBeFocused()
    // The page scrolls by whole pixels
    expect(Math.abs(await place(input) - before)).toBeLessThanOrEqual(1)
  }

  // Picks a module for the place at `plus`, and returns the click that adds it
  const readyToAdd = async (bo, plus, name = 'Styled Header') => {
    await plus.click()
    await bo.getByRole('navigation', { name: 'Module groups' }).getByRole('button', { name: '05 LIVE PREVIEW TEST' }).click()
    const module = bo.locator('.module-picker').getByRole('button', { name, exact: true })
    await expect(module).toBeVisible()
    return () => module.click()
  }
  const fromMenu = async (block, name) => {
    const menu = block.locator('.block-action-dropdown').first()
    await menu.getByRole('button', { name: 'More actions', exact: true }).click()
    await menu.locator('.block-action-dropdown-content').getByRole('button', { name, exact: true }).click()
  }

  for (const shared of ['on', 'off']) {
    test(`a rich text is written to its end, with shared typing ${shared}`, async ({ page: ann, secondUserPage: bo }) => {
      await post(ann, `/e2e/collaborative-text/${shared}`)
      try {
        const url = await open(ann, bo, 4, ['Rich Text Article', 'Styled Header', 'Styled Header', 'Styled Header'])
        const block = ann.locator(`[id="${await roots(ann).nth(4).getAttribute('id')}"]`)
        const text = block.locator('[data-tiptap-type="block"]')
        await text.locator('.tiptap-activate').click()
        const input = text.locator('[contenteditable=true]')
        await expect(input).toBeFocused()
        await ann.keyboard.press(caretTo.end)
        const order = () => roots(ann).evaluateAll(all => all.map(el => el.id).join())
        const orderIs = at => () => expect.poll(async () => (await order()).split(',').indexOf(await block.getAttribute('id'))).toBe(at)

        const add = await readyToAdd(bo, roots(bo).first().locator('.block-plus').first())
        await writeThrough(ann, input, add, orderIs(5))
        const addAgain = await readyToAdd(bo, roots(bo).nth(5).locator('.block-plus').first())
        await writeThrough(ann, input, addAgain, orderIs(6))
        // The heading below goes above it, and it goes up itself
        await writeThrough(ann, input, () => fromMenu(roots(bo).nth(7), 'Move up'), orderIs(7))
        await writeThrough(ann, input, () => fromMenu(roots(bo).nth(7), 'Move up'), orderIs(6))
        await writeThrough(ann, input, async () => {
          await fromMenu(roots(bo).first(), 'Delete')
          await fromMenu(roots(bo).nth(1), 'Delete')
        }, orderIs(4))
        await writeThrough(ann, input, () => bo.getByTestId('block-bin').getByRole('button', { name: 'Undo' }).click(), orderIs(5))

        const written = ('Article content goes here' + sentence.repeat(6)).trim()
        await expect(input).toHaveText(written)
        await workStored(ann)
        await ann.goto(url)
        await syncLV(ann)
        await expect(block.locator('[data-tiptap-type="block"] [contenteditable]')).toHaveText(written)
      } finally {
        await post(ann, '/e2e/collaborative-text/off')
      }
    })
  }

  test('one who only reads has what they read where it was', async ({ page: ann, secondUserPage: bo }) => {
    await open(ann, bo, 20, [])
    const read = ann.locator(`[id="${await roots(ann).nth(12).getAttribute('id')}"]`)
    await read.scrollIntoViewIfNeeded()
    const before = await place(read)
    const stays = async count => {
      await expect(roots(ann)).toHaveCount(count)
      await expect.poll(async () => Math.abs(await place(read) - before)).toBeLessThanOrEqual(1)
    }
    const add = await readyToAdd(bo, roots(bo).first().locator('.block-plus').first())
    await add()
    await stays(21)
    await fromMenu(roots(bo).nth(1), 'Delete')
    await stays(20)
  })

  test('a text that is being composed goes on', async ({ page: ann, secondUserPage: bo }) => {
    await open(ann, bo, 1, ['Rich Text Article'])
    const text = roots(ann).nth(1).locator('[data-tiptap-type="block"]')
    await text.locator('.tiptap-activate').click()
    await ann.keyboard.press(caretTo.start)
    const add = await readyToAdd(bo, roots(bo).first().locator('.block-plus').first())
    const ime = await ann.context().newCDPSession(ann)
    await ime.send('Input.imeSetComposition', { text: 'ご', selectionStart: 1, selectionEnd: 1 })
    await add()
    await expect(roots(ann)).toHaveCount(3)
    await ime.send('Input.insertText', { text: '語' })
    await ann.keyboard.type('!')
    await expect(roots(ann).nth(2).locator('[data-tiptap-type="block"] [contenteditable=true]')).toHaveText('Article content goes here語!')
  })

  test('a heading, and a text in a section, are written to their end', async ({ page: ann, secondUserPage: bo }) => {
    await open(ann, bo, 2, [])
    const sections = page => page.locator('.block[data-block-type="container"]')
    for (const at of [0, 1]) {
      await bo.getByRole('button', { name: 'Add block', exact: true }).last().click()
      await bo.getByRole('button', { name: 'Container', exact: true }).click()
      await expect(sections(ann)).toHaveCount(at + 1)
      await (await readyToAdd(bo, sections(bo).nth(at).locator('.block-plus').first(), at ? 'HEEx Parity' : undefined))()
      await expect(sections(ann).nth(at).locator('.block-children > [data-uid]')).toHaveCount(1)
      await syncLV(bo)
    }

    const heading = ann.locator('.header-block textarea').nth(1)
    await heading.click()
    await heading.press(caretTo.end)
    const add = await readyToAdd(bo, roots(bo).first().locator('.block-plus').first())
    const written = ann.locator(`[id="${await heading.getAttribute('id')}"]`)
    await writeThrough(ann, written, add, () => expect(roots(ann)).toHaveCount(5))
    await expect(written).toHaveValue('Heading 2' + sentence)

    const headline = ann.getByLabel('Headline', { exact: true })
    await headline.fill('')
    for (const [section, count] of [[1, 2], [0, 2]]) {
      const addIn = await readyToAdd(bo, sections(bo).nth(section).locator('.block-plus').first())
      await writeThrough(ann, headline, addIn, () => expect(sections(ann).nth(section).locator('.block-children > [data-uid]')).toHaveCount(count))
    }
    await expect(headline).toHaveValue(sentence.repeat(2))
    await expect(bo.getByLabel('Headline', { exact: true })).toHaveValue(sentence.repeat(2))
  })

  const quotes = async (ann, bo) => {
    const { id } = await post(ann, '/__e2e/db/factory', {
      schema: 'E2eProject.SyncTest.Article', creator_id: 1, fields: ['id'],
      attributes: { title: 'Quotes', slug: 'quotes', language: 'en', status: 'published', quotes: [{ text: '<p>First</p>' }, { text: '<p></p>' }] },
    })
    for (const page of [ann, bo]) {
      await page.goto('/admin/sync_test/articles/update/' + id)
      await syncLV(page)
    }
    await editorOf(quoteRows(ann).nth(1)).click()
  }

  test('a row of the entry’s own is written to its end', async ({ page: ann, secondUserPage: bo }) => {
    await quotes(ann, bo)
    const quote = ann.locator(`[id="${await quoteRows(ann).nth(1).getAttribute('id')}"]`)
    await writeThrough(ann, editorOf(quote), () => quoteRows(bo).first().locator('.subform-insert').click(), () => expect(quoteRows(ann)).toHaveCount(3))
    for (const page of [ann, bo]) await expect(editorOf(quoteRows(page).nth(2))).toHaveText(sentence.trim())
  })

  test('a row’s text stays in its place while a colleague’s row opens above it', async ({ page: ann, secondUserPage: bo }) => {
    await ann.emulateMedia({ reducedMotion: 'no-preference' })
    await withRealMotion(ann)
    await open(ann, bo, 1, [])
    const rows = page => page.locator('.subform--vars .vars-row')
    for (const page of [ann, bo]) await page.locator('[data-form-tab="Advanced"]').click()
    for (const count of [1, 2]) {
      await bo.locator('.subform--vars .add-entry-button').click()
      await expect(rows(ann)).toHaveCount(count)
    }
    await rows(ann).nth(1).getByRole('button', { name: 'Label' }).click()
    await rows(ann).nth(1).locator('input[type=text]').filter({ visible: true }).first().click()
    // Where the text is each time the page has been painted
    await ann.evaluate(() => {
      const el = document.activeElement
      const painted = new MessageChannel()
      window.places = []
      painted.port1.onmessage = () => {
        window.places.push(Math.round(el.getBoundingClientRect().top))
        requestAnimationFrame(() => painted.port2.postMessage(0))
      }
      painted.port2.postMessage(0)
    })
    await rows(bo).first().locator('.subform-insert').click()
    await expect(rows(ann)).toHaveCount(3)
    await expect.poll(() => ann.evaluate(() => document.getAnimations().filter(({ effect }) => effect.target.matches('.vars-row')).length)).toBe(0)
    const places = await ann.evaluate(() => window.places)
    expect(Math.max(...places) - Math.min(...places)).toBeLessThanOrEqual(1)
  })

  // What is typed on has nowhere to go: "g" and "s" are the way to Search, and a space
  // scrolls
  const lastly = {
    'typing': () => {},
    'a shortcut': page => page.keyboard.press('ControlOrMeta+b'),
    'a click in it': page => editorOf(quoteRows(page).nth(1)).click(),
  }
  for (const [what, act] of Object.entries(lastly)) {
    test(`letters do nothing once the row they were for is taken out, after ${what}, until the editor puts the cursor somewhere`, async ({ page: ann, secondUserPage: bo }) => {
      await quotes(ann, bo)
      const url = ann.url()
      await ann.keyboard.type('and for do')
      await expect(editorOf(quoteRows(bo).nth(1))).toHaveText('and for do')
      await act(ann)
      await quoteRows(bo).nth(1).locator('.subform-delete').click()
      await expect(quoteRows(ann)).toHaveCount(1)
      const scrolled = await ann.evaluate(() => window.scrollY)
      await ann.keyboard.type('gs and such', { delay: 25 })
      await ann.keyboard.press('PageDown')
      await syncLV(ann)
      expect(ann.url()).toBe(url)
      expect(await ann.evaluate(() => window.scrollY)).toBe(scrolled)

      // The page asks before it goes with text that isn't stored yet
      await expect(ann.locator('.draft-pending')).toHaveCount(0)
      await ann.keyboard.press('Escape')
      await ann.keyboard.type('gs')
      await expect(ann).not.toHaveURL(url)
    })
  }
})
