import { test, expect } from '../../test-support/setupAuth'
import { caretTo, entrySaved, syncLV, routeLiveSocket, dropConnection, restoreConnection, workStored } from '../../utils'
import { editorOf, quoteRows } from '../../test-support/richTextRows'

// The server stops while somebody writes, as it does with each deploy: what they had
// written, and what they write until it is back, is what their page goes on showing.
test.describe('A page that is back from a server that stopped', () => {
  test.setTimeout(120000)

  const post = async (page, url, data) => {
    const response = await page.request.post(url, { data })
    expect(response.ok(), await response.text()).toBe(true)
    return response.json()
  }
  const openPage = async (...pages) => {
    const { id } = await post(pages[0], '/e2e/drafts/long-page', { count: 2, modules: ['Rich Text Article', 'HEEx Parity', 'Person List'] })
    return open({ schema: 'Brando.Pages.Page', id, url: `/admin/pages/update/${id}` }, pages)
  }
  const openArticle = async (...pages) => {
    const { id } = await post(pages[0], '/__e2e/db/factory', {
      schema: 'E2eProject.SyncTest.Article', creator_id: 1, fields: ['id'],
      attributes: { title: 'Harbour', slug: 'harbour', language: 'en', status: 'published', quotes: [{ text: '<p>First</p>' }, { text: '<p>Second</p>' }] },
    })
    return open({ schema: 'E2eProject.SyncTest.Article', id, url: `/admin/sync_test/articles/update/${id}` }, pages)
  }
  const open = async (entry, pages) => {
    for (const page of pages) {
      await routeLiveSocket(page)
      await page.clock.install()
      await page.goto(entry.url)
      await syncLV(page)
    }
    return entry
  }

  const headings = page => page.locator('.header-block textarea')
  const fields = {
    'a heading in a block': { open: openPage, of: page => headings(page).first() },
    'a rich text in a block': {
      open: openPage,
      of: page => page.locator('[data-tiptap-type="block"] [contenteditable]').first(),
      enter: async page => {
        await page.locator('[data-tiptap-type="block"] .tiptap-activate').first().click()
        await expect(page.locator('[data-tiptap-type="block"] [contenteditable=true]').first()).toBeFocused()
        // The editor puts the caret where it was clicked in the next frame
        await page.evaluate(() => new Promise(requestAnimationFrame))
      },
    },
    'a variable of a block': { open: openPage, of: page => page.getByLabel('Headline', { exact: true }) },
    'the title': { open: openPage, of: page => page.getByLabel('Title', { exact: true }) },
    'a rich text in a row': { open: openArticle, of: page => editorOf(quoteRows(page).nth(1)) },
  }
  // On the screen, and for a rich text in the input its editor writes to as well
  const textOf = field => field.evaluate(el => {
    const text = el.value ?? el.innerText.trim()
    const input = el.closest('[phx-hook="Brando.TipTap"]')?.querySelector('.tiptap-text')
    const held = input && new DOMParser().parseFromString(input.value, 'text/html').body.textContent.trim()
    return !input || held === text ? text : `${text} (in the input: ${held})`
  })
  const write = async (page, { of, enter = page => of(page).click() }, text) => {
    await enter(page)
    await page.keyboard.press(caretTo.end)
    await page.keyboard.type(text)
  }

  const stop = async (entry, ...pages) => {
    for (const page of pages) await dropConnection(page)
    await post(pages[0], '/e2e/drafts/stop-session', entry)
  }
  // Within the 30s after which LiveView loads a page anew for a push that had no answer
  const start = async (...pages) => {
    for (const page of pages) await page.clock.runFor(15000)
    for (const page of pages) await restoreConnection(page)
  }

  const cases = [...Object.keys(fields).map(name => [name, ' [in the gap]']), ['a rich text in a block', '']]
  for (const [name, gap] of cases) {
    test(`${name} shows all that was written${gap ? '' : ', with nothing in the gap'}`, async ({ page }) => {
      const field = fields[name]
      const entry = await field.open(page)
      const saved = await textOf(field.of(page))
      await write(page, field, ' [before]')
      await workStored(page)
      await stop(entry, page)
      await page.keyboard.type(gap)
      await start(page)
      await workStored(page)
      await expect.poll(() => textOf(field.of(page))).toBe(`${saved} [before]${gap}`)
      await page.keyboard.type(' [after]')
      await workStored(page)
      const all = `${saved} [before]${gap} [after]`
      await expect.poll(() => textOf(field.of(page))).toBe(all)
      const written = entrySaved(page)
      await page.keyboard.press('ControlOrMeta+s')
      await written
      await page.goto(entry.url)
      await syncLV(page)
      await expect.poll(() => textOf(field.of(page))).toBe(all)
    })
  }

  const save = async page => {
    const written = entrySaved(page)
    await page.keyboard.press('ControlOrMeta+s')
    await written
    await syncLV(page)
  }

  // None of them has the focus when the page is back
  test('every field that was written in and left shows what was written', async ({ page }) => {
    const entry = await openPage(page)
    const cell = page.locator('.table-rows .table-row').getByRole('textbox', { name: 'Name' })
    await page.getByTestId('add-table-row').click()
    await expect(cell).toHaveCount(1)
    await cell.fill('Ann')
    await save(page)
    const list = [fields['a heading in a block'], fields['a rich text in a block'], fields['a variable of a block'], { of: () => cell }, fields['the title']]
    const active = page.locator('.entry-block').nth(1).locator('input[type=checkbox][name$="[active]"]').first()
    const texts = () => Promise.all([...list.map(({ of }) => textOf(of(page))), active.isChecked()])
    const saved = await texts()
    for (const field of list) await write(page, field, ' [before]')
    await workStored(page)
    await stop(entry, page)
    for (const field of list) await write(page, { of: field.of }, ' [in the gap]')
    await active.evaluate(input => input.click())
    await page.getByLabel('URI', { exact: true }).click()
    const all = [...saved.slice(0, -1).map(text => `${text} [before] [in the gap]`), !saved.at(-1)]
    await start(page)
    await workStored(page)
    expect(await texts()).toEqual(all)
    await save(page)
    await page.goto(entry.url)
    await syncLV(page)
    await expect.poll(texts).toEqual(all)
  })

  for (const shared of ['off', 'on']) {
    test(`two who write see all of both, with shared typing ${shared}`, async ({ page: ann, secondUserPage: bo }) => {
      const flag = async is => expect((await ann.request.post(`/e2e/collaborative-text/${is}`)).ok()).toBe(true)
      await flag(shared)
      try {
        const entry = await openPage(ann, bo)
        const [text, heading] = [fields['a rich text in a block'], fields['a heading in a block']]
        // On both pages, and stored
        const shows = async (...both) => {
          for (const page of [ann, bo]) {
            await expect.poll(() => Promise.all([text, heading].map(({ of }) => textOf(of(page))))).toEqual(both)
            await expect(page.locator('.draft-pending')).toHaveCount(0)
          }
        }
        await write(ann, text, ' [Ann before]')
        await write(bo, heading, ' [Bo before]')
        await shows('Article content goes here [Ann before]', 'Heading 1 [Bo before]')
        await stop(entry, ann, bo)
        await ann.keyboard.type(' [Ann in the gap]')
        await bo.keyboard.type(' [Bo in the gap]')
        await start(ann, bo)
        await shows('Article content goes here [Ann before] [Ann in the gap]', 'Heading 1 [Bo before] [Bo in the gap]')
        await ann.keyboard.type('!')
        await bo.keyboard.type('!')
        await shows('Article content goes here [Ann before] [Ann in the gap]!', 'Heading 1 [Bo before] [Bo in the gap]!')
      } finally {
        await flag('off')
      }
    })
  }
})
